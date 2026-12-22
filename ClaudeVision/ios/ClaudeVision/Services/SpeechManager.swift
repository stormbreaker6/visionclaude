import Foundation
import Speech
import AVFoundation

// MARK: - ElevenLabs Voice Directory

struct ElevenLabsVoice: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let description: String
    let gender: String

    var icon: String {
        gender == "female" ? "person.crop.circle.fill" : "person.crop.circle"
    }

    static let allVoices: [ElevenLabsVoice] = [
        ElevenLabsVoice(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", description: "Calm & warm", gender: "female"),
        ElevenLabsVoice(id: "29vD33N1CtxCmqQRPOHJ", name: "Drew", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "2EiwWnXFnvU5JabPnv8n", name: "Clyde", description: "Deep & strong", gender: "male"),
        ElevenLabsVoice(id: "5Q0t7uMcjvnagumLfvZi", name: "Paul", description: "Ground news", gender: "male"),
        ElevenLabsVoice(id: "AZnzlk1XvdvUeBnXmlld", name: "Domi", description: "Assertive", gender: "female"),
        ElevenLabsVoice(id: "CYw3kZ02Hs0563khs1Fj", name: "Dave", description: "British conversational", gender: "male"),
        ElevenLabsVoice(id: "D38z5RcWu1voky8WS1ja", name: "Fin", description: "Irish", gender: "male"),
        ElevenLabsVoice(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", description: "Soft & young", gender: "female"),
        ElevenLabsVoice(id: "ErXwobaYiN019PkySvjV", name: "Antoni", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "MF3mGyEYCl7XYWbV9V6O", name: "Elli", description: "Young & emotional", gender: "female"),
    ]

    static func voice(for id: String) -> ElevenLabsVoice {
        allVoices.first { $0.id == id } ?? allVoices[0]
    }
}

// MARK: - ElevenLabs REST TTS Client (no package dependency)

class ElevenLabsTTSClient {
    private let apiKey: String
    private let session = URLSession.shared

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    /// Synthesize with optimized latency settings
    func synthesize(text: String, voiceId: String) async throws -> Data {
        // Use streaming endpoint for lower time-to-first-byte
        let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)/stream")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "text": text,
            // Flash model — ~75% faster than multilingual_v2, still high quality
            "model_id": "eleven_flash_v2_5",
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75,
                "style": 0.0,
                "use_speaker_boost": true
            ],
            // Optimize for low latency
            "optimize_streaming_latency": 3
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            throw NSError(domain: "ElevenLabs", code: statusCode,
                         userInfo: [NSLocalizedDescriptionKey: "ElevenLabs API error \(statusCode): \(errorBody)"])
        }

        return data
    }
}

// MARK: - Audio Player for MP3 data

class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?
    /// Bumped by every play/stop, so a stopped answer can't start playing late.
    private var playToken = 0

    func play(data: Data, completion: @escaping () -> Void) {
        playToken += 1
        let token = playToken
        self.completion = completion
        Task { @MainActor in
            // STORMBREAKER: in glasses mode, wait for the glasses to leave call mode first.
            let route = await AudioSessionManager.shared.prepareForPlayback()
            guard token == self.playToken else { return }
            do {
                let newPlayer = try AVAudioPlayer(data: data)
                newPlayer.delegate = self
                self.player = newPlayer
                if newPlayer.play() {
                    VoiceLog.shared.add("Answer playing \(route)")
                } else {
                    VoiceLog.shared.add("Answer couldn't play (\(route))")
                    self.finish()
                }
            } catch {
                VoiceLog.shared.add("Answer couldn't play: \(error.localizedDescription)")
                self.finish()
            }
        }
    }

    private func finish() {
        let done = completion
        completion = nil
        done?()
    }

    func stop() {
        playToken += 1
        player?.stop()
        player = nil
        finish()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.finish()
        }
    }
}

// MARK: - Speech Manager

@MainActor
class SpeechManager: NSObject, ObservableObject {
    // STT state
    @Published var transcribedText: String = ""
    @Published var isListening: Bool = false
    @Published var isSpeaking: Bool = false
    /// STORMBREAKER: true from the tap until the chosen mic is live (glasses call mode takes ~1 s).
    @Published private(set) var isPreparingMic: Bool = false
    /// Which mic is live while listening (nil when not listening).
    @Published private(set) var micSource: MicSource?
    /// 0...1 sound level while listening, for the bar on screen.
    @Published private(set) var inputLevel: Double = 0
    /// Set when the glasses mic gave no sound and the iPhone mic took over for this question.
    @Published private(set) var micNote: String?

    // STT
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    // A fresh recorder for every question, created only after the mic is live, so it
    // can't stay attached to the previous mic (a known AVAudioEngine behaviour).
    private var audioEngine: AVAudioEngine?
    private var engineConfigObserver: NSObjectProtocol?
    /// True while this manager holds the mic setup, so it is undone exactly once.
    private var micSessionOpen = false
    /// How the mic is made ready before each question (tests swap in a stand-in).
    var prepareMic: @MainActor () async -> MicSource = {
        await AudioSessionManager.shared.prepareMicForListening()
    }

    // TTS — ElevenLabs (direct REST, no package)
    private var elevenLabsClient: ElevenLabsTTSClient?
    private var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel default

    // Fallback TTS — Apple (if no ElevenLabs key)
    private let appleSynthesizer = AVSpeechSynthesizer()

    // Pause detection
    private var silenceTimer: Timer?
    // STORMBREAKER: each tap gets its own id, so late callbacks from an old
    // recognition can never send a question you didn't ask.
    private var listenGeneration = 0
    private var maxListenTimer: Timer?
    /// Longest a single question may run.
    private let maxListenTime: TimeInterval = 30
    /// Stop if nothing at all is said within this time (after a tap).
    private let noSpeechTime: TimeInterval = 20
    /// Follow-up window after an answer: stop if nothing is said within this time.
    let followUpTime: TimeInterval = 8
    private var noSpeechTimer: Timer?
    private var levelTimer: Timer?
    private let levelMeter = LevelMeter()
    private var listenStartedAt = Date()
    private var soundChecked = false
    private var heardWords = false
    private var engineRebuilds = 0
    private var isRebuildingEngine = false
    private var pauseThreshold: TimeInterval = 1.5
    var onSpeechPause: ((String) -> Void)?
    var onSpeechFinished: (() -> Void)?
    var onListeningTimedOut: (() -> Void)?

    override init() {
        super.init()
        appleSynthesizer.delegate = self
    }

    // MARK: - Configuration

    func configureElevenLabs(apiKey: String, voiceId: String? = nil) {
        if !apiKey.isEmpty {
            elevenLabsClient = ElevenLabsTTSClient(apiKey: apiKey)
            if let voiceId { elevenLabsVoiceId = voiceId }
            let voice = ElevenLabsVoice.voice(for: elevenLabsVoiceId)
            print("[Speech] ElevenLabs TTS configured (voice: \(voice.name))")
        } else {
            elevenLabsClient = nil
            print("[Speech] No ElevenLabs key — using Apple TTS fallback")
        }
    }

    func setVoice(_ voiceId: String) {
        elevenLabsVoiceId = voiceId
        let voice = ElevenLabsVoice.voice(for: voiceId)
        print("[Speech] Voice changed to: \(voice.name)")
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        return status == .authorized
    }

    // MARK: - STT (Apple Speech — on-device)

    /// Listen for one question. In glasses mode this first puts the glasses in call mode
    /// and waits until iOS confirms their mic is live (see AudioSessionManager).
    /// `followUp`: listening again right after an answer; stops quietly after
    /// `followUpTime` if nothing is said.
    /// Throws CancellationError if you tapped stop while the mic was getting ready.
    @discardableResult
    func startListening(followUp: Bool = false) async throws -> MicSource {
        if isSpeaking {
            let before = listenGeneration
            stopSpeaking()
            // Give the audio session a moment after stopping playback
            try? await Task.sleep(nanoseconds: 150_000_000)
            // Stopped (or asked again) during that moment
            guard before == listenGeneration else { throw CancellationError() }
        }
        stopListening()

        listenGeneration += 1
        let generation = listenGeneration
        isPreparingMic = true
        micSessionOpen = true
        micNote = nil
        let askedAt = Date()

        let source = await prepareMic()

        guard generation == listenGeneration else {
            // Stopped while the mic was getting ready: undo whatever the setup did since,
            // unless a newer question already owns the mic.
            if !micSessionOpen { AudioSessionManager.shared.listeningEnded() }
            throw CancellationError()
        }
        let took = String(format: "%.1f", Date().timeIntervalSince(askedAt))
        var line = "\(followUp ? "Follow-up" : "Tap"): mic ready: \(source.rawValue) (\(took) s)"
        if AudioSessionManager.shared.useGlassesAudio, source == .iPhone,
           let reason = AudioSessionManager.shared.lastFallbackReason {
            line += ". Glasses mic not offered. \(reason)"
        }
        VoiceLog.shared.add(line)

        do {
            try await startRecognition(source: source, generation: generation,
                                       noSpeechTimeout: followUp ? followUpTime : noSpeechTime)
        } catch is CancellationError {
            if !micSessionOpen { AudioSessionManager.shared.listeningEnded() }
            throw CancellationError()
        } catch {
            VoiceLog.shared.add("Recorder failed: \(error.localizedDescription)")
            stopListening()
            throw error
        }
        isPreparingMic = false
        micSource = source
        return source
    }

    private func startRecognition(source: MicSource, generation: Int, noSpeechTimeout: TimeInterval) async throws {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        // The glasses' call-mode audio is narrowband (8–16 kHz); Apple's on-device recognizer
        // often returns nothing for it, so glasses questions use Apple's normal (online) recognizer.
        if source == .iPhone, speechRecognizer?.supportsOnDeviceRecognition == true {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        levelMeter.reset()
        heardWords = false
        soundChecked = false
        engineRebuilds = 0

        let engine = try await makeRunningEngine(request: request, generation: generation)
        audioEngine = engine
        observeConfigurationChanges(of: engine, generation: generation)

        recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.isListening, generation == self.listenGeneration else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if !text.isEmpty, !self.heardWords {
                        self.heardWords = true
                        self.noSpeechTimer?.invalidate()
                        self.noSpeechTimer = nil
                    }
                    self.transcribedText = text
                    self.resetSilenceTimer()
                    if result.isFinal { self.handleFinalResult() }
                }
                if let error {
                    let hasText = !self.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if hasText {
                        self.handleSpeechPause()
                    } else {
                        VoiceLog.shared.add("Recognizer stopped: \(error.localizedDescription)")
                        self.stopListening()
                        self.onListeningTimedOut?()
                    }
                }
            }
        }

        isListening = true
        transcribedText = ""
        listenStartedAt = Date()

        // Sound level for the screen, and one check after 2.5 s that sound is arriving at all.
        levelTimer?.invalidate()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.levelTick(generation: generation) }
        }

        // Nothing said at all: stop (after a tap: 20 s; follow-up: 8 s).
        noSpeechTimer?.invalidate()
        noSpeechTimer = Timer.scheduledTimer(withTimeInterval: noSpeechTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening, generation == self.listenGeneration, !self.heardWords else { return }
                VoiceLog.shared.add("Nothing said for \(Int(noSpeechTimeout)) s — mic off")
                self.stopListening()
                self.onListeningTimedOut?()
            }
        }

        // Never leave the mic on: hard stop after maxListenTime.
        maxListenTimer?.invalidate()
        maxListenTimer = Timer.scheduledTimer(withTimeInterval: maxListenTime, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening, generation == self.listenGeneration else { return }
                if self.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.stopListening()
                    self.onListeningTimedOut?()
                } else {
                    self.handleSpeechPause()
                }
            }
        }
    }

    /// Builds and starts a recorder once the mic has finished switching.
    ///
    /// The recorder's input format must match the live hardware rate, otherwise iOS's
    /// audio engine throws an exception and the app crashes. Right after the glasses
    /// switch into call mode the rate is still changing (48 kHz → 16 kHz), so wait until
    /// the input format and the session agree, using a brand-new engine each try.
    private func makeRunningEngine(request: SFSpeechAudioBufferRecognitionRequest, generation: Int) async throws -> AVAudioEngine {
        let session = AVAudioSession.sharedInstance()
        let attempts = 6
        var lastProblem = "no usable mic input"
        for attempt in 1...attempts {
            guard generation == listenGeneration else { throw CancellationError() }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.inputFormat(forBus: 0)
            let valid = format.sampleRate > 0 && format.channelCount > 0
            let settled = abs(format.sampleRate - session.sampleRate) < 1
            // On the last try accept any valid format (what Meta's sample does).
            if valid && (settled || attempt == attempts) {
                let meter = levelMeter
                input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
                    request.append(buffer)
                    meter.record(peak: LevelMeter.peak(of: buffer))
                }
                engine.prepare()
                do {
                    try engine.start()
                    VoiceLog.shared.add("Recorder on: \(Int(format.sampleRate)) Hz, \(format.channelCount) ch, input \(session.currentRoute.inputs.first?.portName ?? "?")")
                    return engine
                } catch {
                    input.removeTap(onBus: 0)
                    lastProblem = error.localizedDescription
                }
            } else {
                lastProblem = valid
                    ? "mic still switching (\(Int(format.sampleRate)) vs \(Int(session.sampleRate)) Hz)"
                    : "no usable mic input"
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        throw NSError(domain: "SpeechManager", code: -1,
                      userInfo: [NSLocalizedDescriptionKey: "Audio input not ready — try again (\(lastProblem))"])
    }

    // If the route changes mid-question (e.g. the glasses settle on another sample rate),
    // iOS stops the engine. Build a fresh one for the new route (at most 3 times per question).
    private func observeConfigurationChanges(of engine: AVAudioEngine, generation: Int) {
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.rebuildEngine(generation: generation, reason: "audio route changed")
            }
        }
    }

    private func rebuildEngine(generation: Int, reason: String) async {
        guard isListening, generation == listenGeneration, !isRebuildingEngine,
              let request = recognitionRequest else { return }
        guard engineRebuilds < 3 else {
            VoiceLog.shared.add("Recorder: route kept changing — stopped")
            stopListening()
            onListeningTimedOut?()
            return
        }
        engineRebuilds += 1
        isRebuildingEngine = true
        defer { isRebuildingEngine = false }
        VoiceLog.shared.add("Recorder restart: \(reason)")
        tearDownEngine()
        do {
            let engine = try await makeRunningEngine(request: request, generation: generation)
            guard isListening, generation == listenGeneration else {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
                return
            }
            audioEngine = engine
            observeConfigurationChanges(of: engine, generation: generation)
        } catch {
            guard generation == listenGeneration else { return }
            VoiceLog.shared.add("Recorder restart failed: \(error.localizedDescription)")
            stopListening()
            onListeningTimedOut?()
        }
    }

    private func tearDownEngine() {
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
            engineConfigObserver = nil
        }
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
    }

    private func levelTick(generation: Int) {
        guard isListening, generation == listenGeneration else { return }
        let reading = levelMeter.read()
        inputLevel = LevelMeter.barLevel(peak: reading.lastPeak)
        guard !soundChecked, Date().timeIntervalSince(listenStartedAt) >= 2.5 else { return }
        soundChecked = true
        VoiceLog.shared.add("Sound check (\(micSource?.rawValue ?? "?")): \(reading.buffers) buffers, loudest \(String(format: "%.4f", reading.maxPeak))")
        if micSource == .glasses, !heardWords, LevelMeter.isDeadInput(reading) {
            Task { await self.switchToPhoneMic(generation: generation) }
        }
    }

    /// The glasses mic delivered no sound at all: keep the question going on the iPhone mic.
    private func switchToPhoneMic(generation: Int) async {
        guard isListening, generation == listenGeneration, let request = recognitionRequest else { return }
        VoiceLog.shared.add("Glasses mic gave no sound — switching to iPhone mic")
        isRebuildingEngine = true
        defer { isRebuildingEngine = false }
        tearDownEngine()
        AudioSessionManager.shared.configureForPhoneMic()
        do {
            let engine = try await makeRunningEngine(request: request, generation: generation)
            guard isListening, generation == listenGeneration else {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
                return
            }
            audioEngine = engine
            observeConfigurationChanges(of: engine, generation: generation)
            micSource = .iPhone
            micNote = "Glasses mic gave no sound, using the iPhone mic."
            levelMeter.reset()
        } catch {
            guard generation == listenGeneration else { return }
            VoiceLog.shared.add("iPhone mic failed too: \(error.localizedDescription)")
            stopListening()
            onListeningTimedOut?()
        }
    }

    func stopListening() {
        listenGeneration += 1
        silenceTimer?.invalidate()
        silenceTimer = nil
        maxListenTimer?.invalidate()
        maxListenTimer = nil
        noSpeechTimer?.invalidate()
        noSpeechTimer = nil
        levelTimer?.invalidate()
        levelTimer = nil
        tearDownEngine()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isListening = false
        isPreparingMic = false
        micSource = nil
        inputLevel = 0
        transcribedText = ""
        if micSessionOpen {
            micSessionOpen = false
            AudioSessionManager.shared.listeningEnded()
        }
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        let generation = listenGeneration
        silenceTimer = Timer.scheduledTimer(withTimeInterval: pauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening, generation == self.listenGeneration else { return }
                self.handleSpeechPause()
            }
        }
    }

    private func handleSpeechPause() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    private func handleFinalResult() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    // MARK: - TTS

    func speak(_ text: String) {
        isSpeaking = true

        if let client = elevenLabsClient {
            speakWithElevenLabs(client, text: text)
        } else {
            speakWithApple(text)
        }
    }

    func stopSpeaking() {
        AudioDataPlayer.shared.stop()
        appleSynthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
    }

    /// Play TTS audio from a remote URL (used in channel mode where server generates TTS)
    func playRemoteAudio(url: URL, completion: @escaping () -> Void) {
        isSpeaking = true
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    print("[Speech] Remote audio fetch failed")
                    await MainActor.run { self.isSpeaking = false }
                    completion()
                    return
                }
                print("[Speech] Playing remote audio: \(data.count) bytes from \(url.lastPathComponent)")
                AudioDataPlayer.shared.play(data: data) { [weak self] in
                    Task { @MainActor in
                        self?.isSpeaking = false
                        print("[Speech] Remote audio playback finished")
                    }
                    completion()
                }
            } catch {
                print("[Speech] Remote audio error: \(error)")
                await MainActor.run { self.isSpeaking = false }
                completion()
            }
        }
    }

    private func speakWithElevenLabs(_ client: ElevenLabsTTSClient, text: String) {
        Task {
            do {
                let voiceName = ElevenLabsVoice.voice(for: elevenLabsVoiceId).name
                print("[Speech] ElevenLabs: synthesizing (voice: \(voiceName))...")
                let audioData = try await client.synthesize(text: text, voiceId: elevenLabsVoiceId)
                print("[Speech] ElevenLabs: received \(audioData.count) bytes, playing...")

                AudioDataPlayer.shared.play(data: audioData) { [weak self] in
                    Task { @MainActor in
                        self?.isSpeaking = false
                        self?.onSpeechFinished?()
                        print("[Speech] ElevenLabs playback finished")
                    }
                }
            } catch {
                print("[Speech] ElevenLabs error: \(error.localizedDescription)")
                print("[Speech] Falling back to Apple TTS...")
                speakWithApple(text)
            }
        }
    }

    private func speakWithApple(_ text: String) {
        // Glasses mode: speak through the glasses in full quality, not call mode.
        AudioSessionManager.shared.prepareForSpeaking()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate

        if let premiumVoice = AVSpeechSynthesisVoice.speechVoices().first(where: {
            $0.language == "en-US" && $0.quality == .enhanced
        }) {
            utterance.voice = premiumVoice
        }

        appleSynthesizer.speak(utterance)
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }
}

// MARK: - AVSpeechSynthesizerDelegate (Apple TTS fallback)

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
            self.onSpeechFinished?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }
}
