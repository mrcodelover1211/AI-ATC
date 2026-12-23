import SwiftUI

struct ContentView: View {
    @StateObject private var ifc = IFConnect()
    @StateObject private var atc = ATCController()
    @StateObject private var radio = RadioAudio()

    @AppStorage("host") private var host = "127.0.0.1"
    @AppStorage("groqModel") private var model = "llama-3.3-70b-versatile"
    @AppStorage("callsignOverride") private var callsignOverride = ""
    @AppStorage("depICAO") private var depICAO = ""
    @AppStorage("arrICAO") private var arrICAO = ""
    @AppStorage("cruiseAlt") private var cruiseAlt = 35000
    @AppStorage("autoSpeak") private var autoSpeak = true
    @AppStorage("handsFree") private var handsFree = true

    @State private var apiKey = Keychain.load("groqKey") ?? ""
    @State private var showSettings = false
    @State private var typed = ""

    private var snapshot: FlightSnapshot {
        FlightSnapshot(
            callsign: callsignOverride.isEmpty ? ifc.callsign : callsignOverride,
            aircraft: ifc.aircraftName,
            altitudeFt: ifc.altitudeFt,
            speedKts: ifc.speedKts,
            headingDeg: ifc.headingDeg,
            verticalRaw: ifc.verticalRaw,
            latitude: ifc.latitude,
            longitude: ifc.longitude,
            onGround: ifc.onGround,
            depICAO: depICAO,
            arrICAO: arrICAO,
            cruiseAltFt: Double(cruiseAlt)
        )
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                statusCard
                transcriptView
                if let err = atc.errorText ?? radio.permissionProblem {
                    Text(err).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                }
                Toggle(isOn: $handsFree) {
                    Label(handsFree ? "Hands-free: just talk, pause to send" : "Hands-free off: use the button",
                          systemImage: handsFree ? "ear.badge.waveform" : "hand.tap")
                        .font(.subheadline)
                }
                typeBar
                talkButton
            }
            .padding()
            .navigationTitle("AI ATC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { replay() } label: { Image(systemName: "arrow.counterclockwise") }
                        .disabled(atc.lastTransmission.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(ifc: ifc, atc: atc, apiKey: $apiKey)
            }
        }
        .task {
            await radio.setup()
            radio.onUtterance = { text in Task { await send(text) } }
            radio.setHandsFree(handsFree)
            if apiKey.isEmpty { showSettings = true }
            ifc.connect(host: host)
        }
        .onChange(of: ifc.frequencyMHz) { _, newValue in
            atc.frequencyChanged(to: newValue, snapshot: snapshot)
        }
        .onChange(of: handsFree) { _, on in
            radio.setHandsFree(on)
        }
        .onChange(of: ifc.callsign) { _, newValue in
            radio.extraWords = newValue.split(separator: " ").map(String.init)
        }
    }

    // MARK: Pieces

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(ifc.isConnected ? Color.green : Color.red).frame(width: 10, height: 10)
                Text(ifc.isConnected ? "Infinite Flight" : ifc.status).font(.caption).lineLimit(2)
                Spacer()
                if !ifc.isConnected {
                    Button("Connect") { ifc.connect(host: host) }.font(.caption).buttonStyle(.bordered)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(snapshot.callsign.isEmpty ? "NO CALLSIGN" : snapshot.callsign.uppercased())
                    .font(.headline.monospaced())
                Spacer()
                Text(atc.frequency.isEmpty ? "---.---" : atc.frequency)
                    .font(.title3.monospaced().bold())
                    .foregroundStyle(.orange)
            }
            HStack {
                Menu {
                    Button("Auto (follow frequency)") { atc.manualFacility = nil }
                    ForEach(Facility.allCases) { f in
                        Button(f.rawValue) { atc.manualFacility = f }
                    }
                } label: {
                    Label(atc.activeFacility.rawValue + (atc.manualFacility == nil ? "" : " (manual)"),
                          systemImage: "antenna.radiowaves.left.and.right")
                        .font(.subheadline.bold())
                }
                Spacer()
                Text(String(format: "%.0f ft · %.0f kt · %03.0f°", ifc.altitudeFt, ifc.speedKts, ifc.headingDeg))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var transcriptView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(atc.log) { line in
                        lineView(line).id(line.id)
                    }
                    if !radio.transcript.isEmpty && !radio.isSpeaking {
                        Text(radio.transcript).italic().foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: atc.log.count) { _, _ in
                if let last = atc.log.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
    }

    @ViewBuilder
    private func lineView(_ line: RadioLine) -> some View {
        switch line.kind {
        case .system:
            Text(line.text).font(.caption).foregroundStyle(.secondary)
        case .pilot:
            VStack(alignment: .trailing, spacing: 2) {
                Text("YOU").font(.caption2.bold()).foregroundStyle(.blue)
                Text(line.text)
                    .padding(8)
                    .background(Color.blue.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .atc:
            VStack(alignment: .leading, spacing: 2) {
                Text(line.facility.rawValue.uppercased()).font(.caption2.bold()).foregroundStyle(.orange)
                Text(line.text)
                    .padding(8)
                    .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var typeBar: some View {
        HStack {
            TextField("Or type your call…", text: $typed)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.send)
                .onSubmit { sendTyped() }
            Button { sendTyped() } label: { Image(systemName: "paperplane.fill") }
                .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty || atc.busy)
        }
    }

    private var talkButton: some View {
        Button {
            if radio.isListening { finishTalking() } else { radio.startListening() }
        } label: {
            HStack {
                if atc.busy {
                    ProgressView().tint(.white)
                    Text("ATC IS REPLYING…")
                } else {
                    Image(systemName: radio.isListening ? "waveform" : "mic.fill")
                    Text(radio.isListening ? "TAP TO SEND" : "TAP TO TALK")
                }
            }
            .font(.title3.bold())
            .frame(maxWidth: .infinity, minHeight: 64)
            .foregroundStyle(.white)
            .background(radio.isListening ? Color.red : Color.orange, in: RoundedRectangle(cornerRadius: 16))
        }
        .disabled(atc.busy)
    }

    // MARK: Actions

    private func finishTalking() {
        Task {
            let said = await radio.stopListening()
            await send(said)
        }
    }

    private func sendTyped() {
        let t = typed
        typed = ""
        Task { await send(t) }
    }

    private func send(_ text: String) async {
        guard let reply = await atc.transmit(text, snapshot: snapshot, apiKey: apiKey, model: model) else { return }
        if autoSpeak { radio.speak(reply) }
    }

    private func replay() {
        radio.speak(atc.lastTransmission)
    }
}
