import Foundation
import AVFoundation
import Speech

/// Microphone -> text (your transmissions) and text -> voice (ATC).
/// Hands-free mode keeps the mic open, which also keeps the app alive in the
/// background while Infinite Flight is full screen.
@MainActor
final class RadioAudio: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var transcript = ""
    @Published var isListening = false      // push-to-talk is open
    @Published var handsFreeActive = false  // hands-free mic is running
    @Published var isSpeaking = false
    @Published var permissionProblem: String?

    /// Called with each finished sentence in hands-free mode.
    var onUtterance: ((String) -> Void)?
    /// Words that help the recognizer (your callsign etc.)
    var extraWords: [String] = []

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let synth = AVSpeechSynthesizer()
    private let feed = BufferFeed()
    private var silenceTimer: Task<Void, Never>?
    private var wantsHandsFree = false
    private var pttFinishing = false
    private var onDeviceFailed = false
    private var errorStreak = 0
    private var retryTask: Task<Void, Never>?

    private let aviationWords = [
        "alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliett",
        "kilo", "lima", "mike", "november", "oscar", "papa", "quebec", "romeo", "sierra", "tango",
        "uniform", "victor", "whiskey", "x-ray", "yankee", "zulu", "niner",
        "ready for departure", "request taxi", "request pushback", "IFR clearance", "VFR",
        "flight level", "runway", "holding short", "line up and wait", "cleared for takeoff",
        "cleared to land", "squawk", "wilco", "roger", "with you", "climbing", "descending",
        "ILS", "established", "inbound", "information", "heavy", "decimal"
    ]

    override init() {
        super.init()
        synth.delegate = self
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.restartEngineIfNeeded() }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in
                if raw == AVAudioSession.InterruptionType.ended.rawValue { self?.restartEngineIfNeeded() }
            }
        }
    }

    // MARK: Setup

    func setup() async {
        let speechOK = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let micOK = await AVAudioApplication.requestRecordPermission()
        if !speechOK || !micOK {
            permissionProblem = "Allow Microphone and Speech Recognition in Settings › AI ATC."
        }
        let session = AVAudioSession.sharedInstance()
        do {
            // mixWithOthers = Infinite Flight's sound keeps playing
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try session.setActive(true)
        } catch {
            permissionProblem = "Audio setup failed: \(error.localizedDescription)"
        }
    }

    // MARK: Engine (always one tap, buffers go wherever `feed` points)

    private func startEngine() -> Bool {
        if engine.isRunning { return true }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            permissionProblem = "No microphone input available."
            return false
        }
        input.removeTap(onBus: 0)
        let feed = self.feed
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            feed.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
            return true
        } catch {
            permissionProblem = "Mic failed to start: \(error.localizedDescription)"
            input.removeTap(onBus: 0)
            return false
        }
    }

    private func stopEngine() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }

    private func restartEngineIfNeeded() {
        guard wantsHandsFree || isListening else { return }
        stopEngine()
        _ = startEngine()
        if wantsHandsFree && !isSpeaking { beginRecognition() }
    }

    private func beginRecognition() {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            permissionProblem = "Allow Speech Recognition in Settings › AI ATC."
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            scheduleRetry()
            return
        }
        retryTask?.cancel()
        task?.cancel()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.contextualStrings = aviationWords + extraWords
        if recognizer.supportsOnDeviceRecognition && !onDeviceFailed { req.requiresOnDeviceRecognition = true }
        request = req
        feed.target = req
        transcript = ""

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            Task { @MainActor in
                guard let self else { return }
                guard self.request === req || self.pttFinishing else { return }
                if let text {
                    self.errorStreak = 0
                    self.transcript = text
                    self.textChanged()
                }
                guard self.wantsHandsFree, !self.isSpeaking, !self.pttFinishing, !self.isListening, self.request === req else { return }
                if error != nil && self.transcript.isEmpty {
                    // Failed with nothing heard: back off instead of restarting in a tight loop
                    if req.requiresOnDeviceRecognition { self.onDeviceFailed = true }
                    self.endRecognition()
                    self.scheduleRetry()
                } else if final || error != nil {
                    // Recognizer stopped by itself (time limit etc.): deliver and restart
                    self.deliverHandsFree()
                }
            }
        }
    }

    private func scheduleRetry() {
        errorStreak += 1
        if errorStreak >= 8 {
            permissionProblem = "Speech recognition keeps failing. Check your internet, then turn hands-free off and on."
            errorStreak = 0
            return
        }
        retryTask?.cancel()
        let delay = UInt64(min(errorStreak, 5)) * 1_000_000_000
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            if self.wantsHandsFree && !self.isSpeaking && !self.isListening && self.request == nil {
                self.beginRecognition()
            }
        }
    }

    private func endRecognition() {
        feed.target = nil
        request?.endAudio()
        task?.finish()
        task = nil
        request = nil
    }

    // MARK: Push to talk

    func startListening() {
        guard !isListening else { return }
        synth.stopSpeaking(at: .immediate)
        guard startEngine() else { return }
        beginRecognition()
        isListening = true
    }

    /// Stops push-to-talk and returns what you said.
    func stopListening() async -> String {
        guard isListening else { return transcript }
        pttFinishing = true
        defer { pttFinishing = false }
        feed.target = nil
        request?.endAudio()
        request = nil
        isListening = false
        try? await Task.sleep(nanoseconds: 700_000_000) // let final words arrive
        let said = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        task?.finish()
        task = nil
        if wantsHandsFree { beginRecognition() } else { stopEngine() }
        return said
    }

    // MARK: Hands-free

    func setHandsFree(_ on: Bool) {
        wantsHandsFree = on
        if on {
            guard startEngine() else { return }
            handsFreeActive = true
            if !isSpeaking && !isListening { beginRecognition() }
        } else {
            handsFreeActive = false
            silenceTimer?.cancel()
            retryTask?.cancel()
            endRecognition()
            if !isListening { stopEngine() }
        }
    }

    /// Each time the words change, wait for a pause; a pause ends the transmission.
    private func textChanged() {
        guard wantsHandsFree, !isListening, !pttFinishing else { return }
        silenceTimer?.cancel()
        silenceTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            self?.deliverHandsFree()
        }
    }

    private func deliverHandsFree() {
        silenceTimer?.cancel()
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        endRecognition()
        transcript = ""
        // Ignore tiny noises ("uh", one word)
        if text.split(separator: " ").count >= 2 {
            onUtterance?(text)
        }
        if wantsHandsFree && !isSpeaking { beginRecognition() }
    }

    // MARK: ATC voice

    func speak(_ text: String) {
        silenceTimer?.cancel()
        endRecognition() // don't let ATC hear itself
        let u = AVSpeechUtterance(string: text)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        u.voice = voices.first(where: { $0.quality == .premium })
            ?? voices.first(where: { $0.quality == .enhanced })
            ?? AVSpeechSynthesisVoice(language: "en-US")
        u.rate = 0.56
        u.pitchMultiplier = 0.95
        isSpeaking = true
        synth.speak(u)
    }

    func stopSpeaking() {
        synth.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finishedSpeaking() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finishedSpeaking() }
    }

    private func finishedSpeaking() {
        guard !synth.isSpeaking else { return }
        isSpeaking = false
        if wantsHandsFree && !isListening {
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000) // short gap, like a real radio
                if self.wantsHandsFree && !self.isSpeaking && !self.isListening { self.beginRecognition() }
            }
        }
    }
}

/// Passes mic buffers from the audio thread to the current recognition request.
final class BufferFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var _target: SFSpeechAudioBufferRecognitionRequest?

    var target: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.lock(); defer { lock.unlock() }; return _target }
        set { lock.lock(); _target = newValue; lock.unlock() }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        target?.append(buffer)
    }
}
