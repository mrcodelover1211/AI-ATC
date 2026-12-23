import Foundation
import Network

// MARK: - Little-endian helpers (Connect API v2 is little-endian)

extension Data {
    mutating func appendLE(_ v: Int32) {
        var x = v.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }

    func u32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(self[startIndex + offset + i]) << (8 * UInt32(i)) }
        return v
    }

    func u64(at offset: Int) -> UInt64? {
        guard offset >= 0, offset + 8 <= count else { return nil }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(self[startIndex + offset + i]) << (8 * UInt64(i)) }
        return v
    }
}

/// Talks to Infinite Flight over the Connect API v2 (TCP port 10112).
@MainActor
final class IFConnect: ObservableObject {
    // Live aircraft data
    @Published var status = "Not connected"
    @Published var isConnected = false
    @Published var callsign = ""
    @Published var frequencyMHz = ""
    @Published var rawFrequency = ""
    @Published var altitudeFt: Double = 0
    @Published var speedKts: Double = 0
    @Published var headingDeg: Double = 0
    @Published var verticalRaw: Double = 0
    @Published var latitude: Double = 0
    @Published var longitude: Double = 0
    @Published var onGround = true
    @Published var aircraftName = ""

    // Manifest info, so you can pick the right states in Settings
    @Published var radioCandidates: [String] = []
    @Published var stateCount = 0

    @Published var callsignStateName: String = UserDefaults.standard.string(forKey: "callsignState") ?? "" {
        didSet { UserDefaults.standard.set(callsignStateName, forKey: "callsignState"); rebuildPollList() }
    }
    @Published var frequencyStateName: String = UserDefaults.standard.string(forKey: "frequencyState") ?? "" {
        didSet { UserDefaults.standard.set(frequencyStateName, forKey: "frequencyState"); rebuildPollList() }
    }

    private var connection: NWConnection?
    private var buffer = Data()
    private var byName: [String: (id: Int32, type: Int32)] = [:]
    private var byID: [Int32: (name: String, type: Int32)] = [:]
    private var pollIDs: [Int32] = []
    private var pollTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var lastHost = ""

    private let fixedStates = [
        "aircraft/0/altitude_msl",
        "aircraft/0/indicated_airspeed",
        "aircraft/0/heading_magnetic",
        "aircraft/0/vertical_speed",
        "aircraft/0/latitude",
        "aircraft/0/longitude",
        "aircraft/0/is_on_ground",
        "aircraft/0/name"
    ]

    // MARK: Connection

    func connect(host: String, port: UInt16 = 10112) {
        disconnect()
        let cleanHost = host.trimmingCharacters(in: .whitespaces)
        lastHost = cleanHost
        guard !cleanHost.isEmpty, let p = NWEndpoint.Port(rawValue: port) else { return }
        status = "Connecting to \(cleanHost)…"
        let c = NWConnection(host: NWEndpoint.Host(cleanHost), port: p, using: .tcp)
        connection = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            Task { @MainActor in
                // Ignore events from an old connection we already replaced
                guard let self, let c, self.connection === c else { return }
                self.handle(state)
            }
        }
        c.start(queue: .main)
    }

    func disconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        pollTask?.cancel()
        pollTask = nil
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        isConnected = false
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            isConnected = true
            status = "Connected, loading manifest…"
            receive()
            requestManifest()
        case .waiting(let error):
            isConnected = false
            status = "Waiting for Infinite Flight (\(error.localizedDescription)). Is Connect on and are you in a flight? Retrying…"
            scheduleReconnect()
        case .failed(let error):
            isConnected = false
            status = "Failed: \(error.localizedDescription). Retrying…"
            scheduleReconnect()
        case .cancelled:
            isConnected = false
            status = "Disconnected"
        default:
            break
        }
    }

    private func receive() {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak conn] data, _, isComplete, error in
            Task { @MainActor in
                guard let self, let conn, self.connection === conn else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.parseFrames()
                }
                if isComplete || error != nil {
                    self.isConnected = false
                    self.status = "Disconnected from Infinite Flight. Retrying…"
                    self.pollTask?.cancel()
                    self.scheduleReconnect()
                    return
                }
                self.receive()
            }
        }
    }

    /// Tries again every 5 s (e.g. Infinite Flight not in a flight yet, or the flight ended).
    private func scheduleReconnect() {
        guard !lastHost.isEmpty, reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            if !self.isConnected { self.connect(host: self.lastHost) }
        }
    }

    // MARK: Sending

    private func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func requestManifest() {
        var d = Data()
        d.appendLE(-1)
        d.append(0)
        send(d)
    }

    private func requestState(_ id: Int32) {
        var d = Data()
        d.appendLE(id)
        d.append(0) // 0 = get
        send(d)
    }

    // MARK: Parsing

    private func parseFrames() {
        while buffer.count >= 8 {
            guard let idRaw = buffer.u32(at: 0), let lenRaw = buffer.u32(at: 4) else { return }
            let id = Int32(bitPattern: idRaw)
            let len = Int(Int32(bitPattern: lenRaw))
            if len < 0 || len > 5_000_000 { buffer.removeAll(); return }
            guard buffer.count >= 8 + len else { return }
            let start = buffer.startIndex
            let payload = Data(buffer[(start + 8)..<(start + 8 + len)])
            buffer = Data(buffer[(start + 8 + len)...])
            handleFrame(id: id, payload: payload)
        }
    }

    private func handleFrame(id: Int32, payload: Data) {
        if id == -1 {
            parseManifest(payload)
            return
        }
        guard let info = byID[id], let value = decode(type: info.type, data: payload) else { return }
        apply(name: info.name, value: value)
    }

    private func parseManifest(_ payload: Data) {
        var text = ""
        if let len = payload.u32(at: 0), Int(len) + 4 <= payload.count {
            text = String(decoding: payload[(payload.startIndex + 4)..<(payload.startIndex + 4 + Int(len))], as: UTF8.self)
        } else {
            text = String(decoding: payload, as: UTF8.self)
        }

        byName.removeAll()
        byID.removeAll()
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ",", maxSplits: 2).map(String.init)
            guard parts.count == 3, let id = Int32(parts[0].trimmingCharacters(in: .whitespaces)),
                  let type = Int32(parts[1].trimmingCharacters(in: .whitespaces)) else { continue }
            let name = parts[2].trimmingCharacters(in: .whitespaces)
            byName[name] = (id, type)
            byID[id] = (name, type)
        }
        stateCount = byName.count

        let keywords = ["callsign", "frequenc", "freq", "comm", "com1", "com_", "radio", "atc"]
        radioCandidates = byName
            .filter { entry in
                let lower = entry.key.lowercased()
                return entry.value.type >= 0 && keywords.contains { lower.contains($0) }
            }
            .map(\.key)
            .sorted()

        // Auto-pick if nothing chosen yet (or the old choice no longer exists)
        if callsignStateName.isEmpty || byName[callsignStateName] == nil {
            callsignStateName = radioCandidates.first {
                $0.lowercased().contains("callsign") && byName[$0]?.type == 4
            } ?? ""
        }
        if frequencyStateName.isEmpty || byName[frequencyStateName] == nil {
            let freqs = radioCandidates.filter { $0.lowercased().contains("frequenc") }
            frequencyStateName = freqs.first {
                let n = $0.lowercased()
                return (n.contains("com") || n.contains("comm")) && !n.contains("standby")
            } ?? freqs.first ?? ""
        }

        rebuildPollList()
        status = "Connected (\(stateCount) states)"
        startPolling()
    }

    private func rebuildPollList() {
        var names = fixedStates
        if !callsignStateName.isEmpty { names.append(callsignStateName) }
        if !frequencyStateName.isEmpty { names.append(frequencyStateName) }
        pollIDs = names.compactMap { byName[$0]?.id }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isConnected else { return }
                for id in self.pollIDs { self.requestState(id) }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// Types: 0 bool, 1 int32, 2 float, 3 double, 4 string, 5 int64
    private func decode(type: Int32, data: Data) -> Any? {
        switch type {
        case 0: return data.first.map { $0 != 0 }
        case 1: return data.u32(at: 0).map { Int32(bitPattern: $0) }
        case 2: return data.u32(at: 0).map { Float(bitPattern: $0) }
        case 3: return data.u64(at: 0).map { Double(bitPattern: $0) }
        case 4:
            if let len = data.u32(at: 0), Int(len) + 4 <= data.count {
                return String(decoding: data[(data.startIndex + 4)..<(data.startIndex + 4 + Int(len))], as: UTF8.self)
            }
            return String(decoding: data, as: UTF8.self)
        case 5: return data.u64(at: 0).map { Int64(bitPattern: $0) }
        default: return nil
        }
    }

    private func number(_ v: Any) -> Double? {
        switch v {
        case let x as Double: return x
        case let x as Float: return Double(x)
        case let x as Int32: return Double(x)
        case let x as Int64: return Double(x)
        case let x as Bool: return x ? 1 : 0
        case let x as String: return Double(x.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    private func apply(name: String, value: Any) {
        if name == callsignStateName {
            callsign = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "\(value)"
            return
        }
        if name == frequencyStateName {
            rawFrequency = "\(value)"
            // Only accept real airband frequencies (ignore 0 / not tuned)
            if let n = number(value), n.isFinite {
                let f = Self.normalizeFrequency(n)
                if let mhz = Double(f), (108.0...137.0).contains(mhz) { frequencyMHz = f }
            }
            return
        }
        switch name {
        case "aircraft/0/altitude_msl":
            if let v = number(value), v.isFinite { altitudeFt = v }
        case "aircraft/0/indicated_airspeed":
            if let ms = number(value), ms.isFinite { speedKts = max(0, ms * 1.943844) } // m/s -> knots
        case "aircraft/0/heading_magnetic":
            if let rad = number(value), rad.isFinite {
                var deg = rad * 180 / .pi
                deg = deg.truncatingRemainder(dividingBy: 360)
                if deg <= 0 { deg += 360 }
                headingDeg = deg
            }
        case "aircraft/0/vertical_speed":
            if let v = number(value), v.isFinite { verticalRaw = v }
        case "aircraft/0/latitude":
            if let v = number(value), v.isFinite { latitude = v }
        case "aircraft/0/longitude":
            if let v = number(value), v.isFinite { longitude = v }
        case "aircraft/0/is_on_ground":
            onGround = (value as? Bool) ?? onGround
        case "aircraft/0/name":
            aircraftName = (value as? String) ?? aircraftName
        default:
            break
        }
    }

    /// Turns Hz / kHz / MHz into "124.350"
    static func normalizeFrequency(_ n: Double) -> String {
        var f = n
        if f > 1_000_000 { f /= 1_000_000 } else if f > 1_000 { f /= 1_000 }
        return String(format: "%.3f", f)
    }
}
