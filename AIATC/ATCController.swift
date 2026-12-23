import Foundation

enum Facility: String, CaseIterable, Identifiable {
    case delivery = "Clearance Delivery"
    case ground = "Ground"
    case tower = "Tower"
    case departure = "Departure"
    case approach = "Approach"
    case center = "Center"
    case unicom = "Unicom"

    var id: String { rawValue }

    static func from(_ text: String) -> Facility? {
        let t = text.lowercased()
        if t.contains("deliver") || t.contains("clearance") { return .delivery }
        if t.contains("ground") { return .ground }
        if t.contains("tower") { return .tower }
        if t.contains("depart") { return .departure }
        if t.contains("approach") || t.contains("arrival") || t.contains("radar") { return .approach }
        if t.contains("center") || t.contains("centre") || t.contains("control") { return .center }
        if t.contains("unicom") || t.contains("ctaf") { return .unicom }
        return nil
    }
}

enum FlightPhase: String {
    case parked = "parked at the gate/stand"
    case taxi = "taxiing"
    case takeoffOrLandingRoll = "on the runway at speed (takeoff or landing roll)"
    case departure = "airborne, departing and climbing"
    case cruise = "in cruise"
    case arrival = "arriving, descending/approaching"
    case landed = "landed, rolling out/taxiing in"
}

struct RadioLine: Identifiable {
    enum Kind { case pilot, atc, system }
    let id = UUID()
    let kind: Kind
    let facility: Facility
    let text: String
}

struct FlightSnapshot {
    var callsign: String
    var aircraft: String
    var altitudeFt: Double
    var speedKts: Double
    var headingDeg: Double
    var verticalRaw: Double
    var latitude: Double
    var longitude: Double
    var onGround: Bool
    var depICAO: String
    var arrICAO: String
    var cruiseAltFt: Double
}

struct SessionWeather {
    let windDir: Int
    let windKts: Int
    let qnh: Int
    let atisLetter: String

    static func random() -> SessionWeather {
        let letters = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel", "India", "Kilo"]
        return SessionWeather(windDir: Int.random(in: 1...36) * 10,
                              windKts: Int.random(in: 3...16),
                              qnh: Int.random(in: 1004...1026),
                              atisLetter: letters.randomElement()!)
    }

    func text(for icao: String) -> String {
        let inHg = Double(qnh) * 0.02953
        let usStyle = icao.uppercased().hasPrefix("K") || icao.uppercased().hasPrefix("P")
        let pressure = usStyle ? String(format: "altimeter %.2f", inHg) : "QNH \(qnh)"
        return String(format: "wind %03d at %d knots, %@, ATIS information %@", windDir, windKts, pressure, atisLetter)
    }
}

@MainActor
final class ATCController: ObservableObject {
    @Published var log: [RadioLine] = []
    @Published var facility: Facility = .ground
    @Published var manualFacility: Facility? = nil
    @Published var frequency = ""
    @Published var busy = false
    @Published var errorText: String?
    @Published private(set) var frequencyPlan: [String: Facility] = [:]
    @Published private(set) var phase: FlightPhase = .parked
    @Published private(set) var weather = SessionWeather.random()

    private var history: [(role: String, content: String)] = []
    private var maxAltitude: Double = 0
    private var wasAirborne = false
    private var lastATC = ""

    var activeFacility: Facility { manualFacility ?? facility }

    func newSession() {
        log = []
        history = []
        frequencyPlan = [:]
        maxAltitude = 0
        wasAirborne = false
        phase = .parked
        weather = SessionWeather.random()
        lastATC = ""
        addSystem("New session. Weather: \(weather.text(for: ""))")
    }

    // MARK: Phase of flight

    func updatePhase(_ s: FlightSnapshot) {
        maxAltitude = max(maxAltitude, s.altitudeFt)
        let cruise = s.cruiseAltFt > 1000 ? s.cruiseAltFt : 18000
        let descending = s.verticalRaw < -1.5

        if s.onGround {
            if s.speedKts > 40 { phase = .takeoffOrLandingRoll }
            else if wasAirborne { phase = .landed }
            else if s.speedKts < 2 { phase = phase == .taxi ? .taxi : .parked }
            else { phase = .taxi }
        } else {
            wasAirborne = true
            if maxAltitude < cruise * 0.9 && !(descending && maxAltitude > 8000) {
                phase = .departure
            } else if descending || s.altitudeFt < cruise * 0.85 {
                phase = .arrival
            } else {
                phase = .cruise
            }
        }
    }

    /// Best guess of who you're talking to when the frequency isn't in the plan yet.
    func guessFacility(_ s: FlightSnapshot) -> Facility {
        switch phase {
        case .parked, .taxi, .landed: return .ground
        case .takeoffOrLandingRoll: return .tower
        case .departure: return s.altitudeFt < 2500 ? .tower : (s.altitudeFt > 18000 ? .center : .departure)
        case .cruise: return .center
        case .arrival: return s.altitudeFt > 12000 ? .center : (s.altitudeFt > 2500 ? .approach : .tower)
        }
    }

    // MARK: Frequency changes from Infinite Flight

    func frequencyChanged(to newFreq: String, snapshot: FlightSnapshot) {
        guard !newFreq.isEmpty, newFreq != frequency else { return }
        frequency = newFreq
        updatePhase(snapshot)
        if let known = frequencyPlan[newFreq] {
            facility = known
        } else if newFreq == "122.800" || newFreq == "122.900" {
            facility = .unicom
        } else {
            facility = guessFacility(snapshot)
            frequencyPlan[newFreq] = facility
        }
        manualFacility = nil
        addSystem("Tuned \(newFreq): \(airportName(for: facility, snapshot)) \(facility.rawValue)")
    }

    // MARK: Talking

    /// Sends what you said to Groq and returns what ATC says back (already cleaned for speech).
    func transmit(_ pilotText: String, snapshot: FlightSnapshot, apiKey: String, model: String) async -> String? {
        let text = pilotText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard !busy else {
            addSystem("Still waiting for ATC, wait for the reply before calling again.")
            return nil
        }
        guard !apiKey.isEmpty else {
            errorText = "Add your Groq API key in Settings."
            return nil
        }
        updatePhase(snapshot)
        let fac = activeFacility
        log.append(RadioLine(kind: .pilot, facility: fac, text: text))
        history.append(("user", "[on \(fac.rawValue) \(frequency.isEmpty ? "" : frequency)] PILOT: \(text)"))

        busy = true
        errorText = nil
        defer { busy = false }

        var messages: [[String: String]] = [["role": "system", "content": systemPrompt(snapshot, facility: fac)]]
        for h in history.suffix(24) { messages.append(["role": h.role, "content": h.content]) }

        do {
            let raw = try await GroqClient(apiKey: apiKey, model: model).chat(messages)
            history.append(("assistant", raw))
            let spoken = processTags(raw, snapshot: snapshot)
            guard !spoken.isEmpty else { return nil }
            lastATC = spoken
            log.append(RadioLine(kind: .atc, facility: fac, text: spoken))
            return spoken
        } catch {
            errorText = error.localizedDescription
            return nil
        }
    }

    var lastTransmission: String { lastATC }

    /// Reads [HANDOFF:Facility:123.450] tags, learns the frequency, removes tags from the spoken text.
    private func processTags(_ raw: String, snapshot: FlightSnapshot) -> String {
        var text = raw
        let pattern = #"\[\s*HANDOFF\s*:\s*([^:\]]+?)\s*:\s*([0-9]{3}[.,][0-9]{1,3})\s*\]"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: m.range(at: 1))
                let freqText = ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ",", with: ".")
                if let fac = Facility.from(name), let f = Double(freqText) {
                    let key = IFConnect.normalizeFrequency(f)
                    frequencyPlan[key] = fac
                    addSystem("Next: \(fac.rawValue) on \(key). Tune it in Infinite Flight.")
                }
            }
            text = regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        }
        // Remove anything else the model put in brackets, plus stray markdown
        text = text.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "*", with: "")
        if text.uppercased().hasPrefix("ATC:") { text = String(text.dropFirst(4)) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func addSystem(_ text: String) {
        log.append(RadioLine(kind: .system, facility: activeFacility, text: text))
    }

    private func airportName(for fac: Facility, _ s: FlightSnapshot) -> String {
        switch fac {
        case .delivery, .ground, .tower:
            let useArrival = phase == .arrival || phase == .landed || (phase == .takeoffOrLandingRoll && wasAirborne)
            return (useArrival ? s.arrICAO : s.depICAO).uppercased()
        case .departure: return s.depICAO.uppercased()
        case .approach: return s.arrICAO.uppercased()
        case .center, .unicom: return ""
        }
    }

    // MARK: The controller's brain

    private func systemPrompt(_ s: FlightSnapshot, facility fac: Facility) -> String {
        let airport = airportName(for: fac, s)
        let callsign = s.callsign.isEmpty ? "unknown (use the callsign the pilot says)" : s.callsign
        let vs = s.verticalRaw > 1.5 ? "climbing" : (s.verticalRaw < -1.5 ? "descending" : "level")
        let knownFreqs = frequencyPlan.map { "\($0.value.rawValue) \($0.key)" }.sorted().joined(separator: ", ")
        let wxAirport = (phase == .arrival || phase == .landed) ? s.arrICAO : s.depICAO

        return """
        You are a professional, real-world air traffic controller working \(airport.isEmpty ? "" : airport + " ")\(fac.rawValue)\(frequency.isEmpty ? "" : " on " + frequency). You are talking on the radio to a pilot flying in a simulator, and it must feel exactly like real ATC.

        LIVE AIRCRAFT DATA (truth, from the simulator; never contradict it):
        - Callsign: \(callsign)
        - Aircraft: \(s.aircraft.isEmpty ? "unknown" : s.aircraft)
        - Phase: \(phase.rawValue)
        - On ground: \(s.onGround ? "yes" : "no")
        - Altitude: \(Int(s.altitudeFt.rounded())) ft MSL, \(vs)
        - Indicated airspeed: \(Int(s.speedKts.rounded())) kt
        - Magnetic heading: \(String(format: "%03d", Int(s.headingDeg.rounded()) % 360))
        - Position: \(String(format: "%.4f, %.4f", s.latitude, s.longitude))
        - Flight plan: \(s.depICAO.isEmpty ? "unknown" : s.depICAO.uppercased()) to \(s.arrICAO.isEmpty ? "unknown" : s.arrICAO.uppercased()), cruise \(Int(s.cruiseAltFt)) ft
        - Weather at \(wxAirport.isEmpty ? "the field" : wxAirport.uppercased()): \(weather.text(for: wxAirport)). Keep this weather consistent.
        - Frequencies already assigned this flight: \(knownFreqs.isEmpty ? "none yet" : knownFreqs)

        HOW YOU TALK:
        - Reply with ONE radio transmission only. No explanations, no narration, no markdown, no quotes, no "ATC:" prefix.
        - Use standard ICAO phraseology (FAA phraseology if the airport starts with K). Be short and crisp like a busy controller.
        - Start with the pilot's callsign. Airline callsigns use the telephony name ("Speedbird 12", "Delta 451"). Registrations use phonetic letters.
        - Write numbers the way they are SPOKEN, because your text is read aloud: headings and runways digit by digit ("heading two seven zero", "runway two four left"), frequencies with "decimal" ("one two four decimal three five"), squawk codes digit by digit, altitudes as "five thousand", "one one thousand", "flight level three five zero", "niner" for 9.
        - Use a realistic runway for the wind and the airport, and plausible real taxiway names for that airport if you know them. Never change the runway mid-flight without a reason.

        WHAT YOU DO:
        - Only act within \(fac.rawValue)'s job. Clearance Delivery: IFR clearance (cleared to, via SID or radar vectors, initial altitude, departure frequency, squawk). Ground: pushback, taxi to the runway, taxi to the gate after landing. Tower: line up, takeoff, landing clearances, go-arounds. Departure: radar contact, climbs, vectors, handoff to Center. Center: en-route climbs and descents. Approach: descents, vectors, approach clearance (ILS/RNAV), handoff to Tower. Unicom: there is no controller; reply with a short realistic traffic advisory or say "no reply" naturally.
        - If the pilot calls the wrong facility for the request, tell them who to contact and the frequency.
        - Check every readback. If something is read back wrong, correct it ("negative, ..."). If a readback is correct, you may stay brief or say nothing more than needed.
        - If you didn't understand, say "\(s.callsign.isEmpty ? "station calling" : s.callsign), say again".
        - Never give a clearance that doesn't fit the live data (for example no takeoff clearance when already airborne, no taxi when flying).
        - When the pilot must change frequency, say it in the transmission ("contact Departure one two four decimal three five, good day") AND add this tag at the very end, written with digits: [HANDOFF:Departure:124.350]. Reuse frequencies already assigned. Choose realistic frequencies for that airport/region (118.000–136.975).
        """
    }
}

// MARK: - Groq

struct GroqClient {
    let apiKey: String
    let model: String

    struct APIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func chat(_ messages: [[String: String]]) async throws -> String {
        var req = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": 0.4,
            "max_tokens": 220
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw APIError(message: "Groq error \(code): \(msg.prefix(300))")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw APIError(message: "Groq sent an unexpected reply.")
        }
        return content
    }
}
