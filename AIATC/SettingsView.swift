import SwiftUI

struct SettingsView: View {
    @ObservedObject var ifc: IFConnect
    @ObservedObject var atc: ATCController
    @Binding var apiKey: String

    @AppStorage("host") private var host = "127.0.0.1"
    @AppStorage("groqModel") private var model = "llama-3.3-70b-versatile"
    @AppStorage("callsignOverride") private var callsignOverride = ""
    @AppStorage("depICAO") private var depICAO = ""
    @AppStorage("arrICAO") private var arrICAO = ""
    @AppStorage("cruiseAlt") private var cruiseAlt = 35000
    @AppStorage("autoSpeak") private var autoSpeak = true

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Groq API key (gsk_…)", text: $apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: apiKey) { _, newValue in Keychain.save(newValue, for: "groqKey") }
                    TextField("Model", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("Speak ATC replies", isOn: $autoSpeak)
                } header: {
                    Text("Groq")
                } footer: {
                    Text("The key is kept in the iPad's Keychain. If Groq says the model is gone, put another model name from your Groq console here.")
                }

                Section {
                    TextField("IP address", text: $host)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                    Button(ifc.isConnected ? "Reconnect" : "Connect") { ifc.connect(host: host) }
                    Text(ifc.status).font(.caption).foregroundStyle(.secondary)

                    Picker("Callsign state", selection: $ifc.callsignStateName) {
                        Text("None").tag("")
                        ForEach(ifc.radioCandidates, id: \.self) { Text($0).tag($0) }
                    }
                    Picker("Frequency state", selection: $ifc.frequencyStateName) {
                        Text("None").tag("")
                        ForEach(ifc.radioCandidates, id: \.self) { Text($0).tag($0) }
                    }
                    LabeledContent("Callsign seen", value: ifc.callsign.isEmpty ? "–" : ifc.callsign)
                    LabeledContent("Frequency seen", value: ifc.rawFrequency.isEmpty ? "–" : "\(ifc.rawFrequency) → \(ifc.frequencyMHz)")
                } header: {
                    Text("Infinite Flight")
                } footer: {
                    Text("Same iPad: 127.0.0.1. If that fails, use this iPad's Wi-Fi IP (Settings › Wi-Fi › ⓘ). Turn on Settings › General › Infinite Flight Connect in the game, and be in a flight. Change frequency in the game and watch \"Frequency seen\" to check the right state is picked.")
                }

                Section {
                    TextField("Callsign override (empty = from game)", text: $callsignOverride)
                    TextField("Departure ICAO (e.g. KLAX)", text: $depICAO)
                        .textInputAutocapitalization(.characters)
                    TextField("Arrival ICAO (e.g. KSFO)", text: $arrICAO)
                        .textInputAutocapitalization(.characters)
                    Stepper("Cruise: \(cruiseAlt) ft", value: $cruiseAlt, in: 1000...45000, step: 1000)
                } header: {
                    Text("Your flight")
                }

                Section("Session") {
                    LabeledContent("Phase", value: atc.phase.rawValue)
                    ForEach(atc.frequencyPlan.keys.sorted(), id: \.self) { freq in
                        LabeledContent(atc.frequencyPlan[freq]?.rawValue ?? "?", value: freq)
                    }
                    Button("New flight (clear radio history)", role: .destructive) { atc.newSession() }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
