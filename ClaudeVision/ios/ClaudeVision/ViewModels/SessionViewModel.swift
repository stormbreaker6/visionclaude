import Foundation
import Combine
import UIKit

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
}

@MainActor
class SessionViewModel: ObservableObject {
    /// STORMBREAKER: one shared instance, created at app launch, so "Hey Meta" works even
    /// when iOS starts the app in the background with no screen.
    static let shared = SessionViewModel()

    @Published var state: SessionState = .disconnected {
        didSet { if oldValue != state { voiceStateChanged(state) } }
    }
    @Published var transcript: [TranscriptMessage] = []
    @Published var currentTranscription: String = ""
    @Published var isConnected: Bool = false
    @Published var errorMessage: String?
    @Published var isProcessing: Bool = false
    @Published var connectionMode: ClaudeBridge.ConnectionMode = .channel

    @Published var config: ClaudeConfig {
        didSet {
            bridge.updateConfig(config)
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.setPauseThreshold(config.speechPauseThreshold)
            config.save()
        }
    }

    // Frame sources
    // STORMBREAKER: remembered between launches, so you don't pick it every time.
    @Published var activeFrameSource: FrameSourceType =
        FrameSourceType(rawValue: UserDefaults.standard.string(forKey: "activeFrameSource") ?? "") ?? .iPhone {
        didSet {
            UserDefaults.standard.set(activeFrameSource.rawValue, forKey: "activeFrameSource")
            if oldValue != activeFrameSource { switchFrameSource() }
        }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var rayBanFrame: UIImage?
    /// STORMBREAKER: true only while the phone camera is actually running, so the
    /// screen goes back to black (instead of a frozen last photo) when it stops.
    @Published var iPhoneCameraLive: Bool = false
    /// True from the moment you tap the mic until that one question is sent.
    private var awaitingVoiceQuestion = false

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    let voiceLaunch = VoiceLaunchListener()
    private var cancellables = Set<AnyCancellable>()

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        DiagLog.shared.add("App started (build \(build), source: \(activeFrameSource.rawValue))")
        rayBanManager.startMonitoringRegistration()
        AudioSessionManager.shared.useGlassesAudio = (activeFrameSource == .rayBan)
        // STORMBREAKER: "Hey Meta, open the Stormbreaker app" starts one question, hands-free.
        voiceLaunch.onLaunch = { [weak self] in
            Task { @MainActor in await self?.handleVoiceLaunch() }
        }
        voiceLaunch.start()
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        cameraManager.$isRunning
            .receive(on: RunLoop.main)
            .assign(to: &$iPhoneCameraLive)

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Forward bridge connection state
        bridge.$isConnected
            .receive(on: RunLoop.main)
            .assign(to: &$isConnected)

        bridge.$mode
            .receive(on: RunLoop.main)
            .assign(to: &$connectionMode)

        // STORMBREAKER: QR Scanner mode needs the camera running; other modes don't.
        modeManager.$activeMode
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                guard let self, self.isConnected, !self.isProcessing else { return }
                if mode.id == "qr_scanner" {
                    self.startActiveFrameSource()
                } else {
                    self.stopActiveFrameSource()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Bridge Callbacks

    private func setupBridgeCallbacks() {
        // When Claude replies via the channel
        bridge.onReply = { [weak self] text, audioUrl in
            Task { @MainActor [weak self] in
                guard let self else { return }

                self.transcript.append(TranscriptMessage(role: .assistant, text: text))
                self.isProcessing = false

                if let audioUrl, let url = URL(string: audioUrl) {
                    // Play TTS audio from channel server
                    self.state = .speaking
                    self.speechManager.playRemoteAudio(url: url) { [weak self] in
                        Task { @MainActor in
                            // STORMBREAKER: mic stays off until you ask again
                            guard let self, self.state == .speaking else { return }
                            self.state = self.isConnected ? .idle : .disconnected
                        }
                    }
                } else {
                    // Fallback to local TTS
                    self.state = .speaking
                    self.speechManager.speak(text)
                    self.observeSpeechCompletion()
                }
            }
        }

        bridge.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if status == "connected" {
                    self.state = .idle
                    self.errorMessage = nil
                    try? AudioSessionManager.shared.configureForVoiceChat()
                    // STORMBREAKER: the camera only runs while answering a question
                    // (or all the time in QR Scanner mode, which needs it to scan).
                    if self.keepCameraOn { self.startActiveFrameSource() }
                }
            }
        }

        bridge.onDisconnect = { [weak self] in
            Task { @MainActor in
                self?.state = .disconnected
            }
        }
    }

    // MARK: - QR/Barcode Detection

    private func setupCodeDetection() {
        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] code in
                guard let self else { return }
                self.handleDetectedCode(code)
            }
            .store(in: &cancellables)
    }

    private func handleDetectedCode(_ code: DetectedCode) {
        if modeManager.activeMode.id == "qr_scanner" {
            // In QR Scanner mode: automatically send to Claude
            let message = "I scanned a \(code.type) code: \(code.value). What is this?"
            Task { await self.sendText(message) }
        } else {
            // In other modes: show a toast notification
            codeToastDetectedCode = code
            codeToastMessage = "\(code.type): \(code.value)"
            // Auto-dismiss toast after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                if self?.codeToastDetectedCode?.timestamp == code.timestamp {
                    self?.codeToastMessage = nil
                    self?.codeToastDetectedCode = nil
                }
            }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToastMessage = nil
        codeToastDetectedCode = nil
        let message = "I scanned a \(code.type) code: \(code.value). What is this?"
        Task { await self.sendText(message) }
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToastMessage = "Copied!"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.codeToastMessage = nil
            self?.codeToastDetectedCode = nil
        }
    }

    // MARK: - Connection

    func connect() async {
        errorMessage = nil

        // Try channel mode first (WebSocket -> Claude Code session)
        bridge.mode = .channel
        bridge.connectWebSocket()

        // Also check health endpoint for status
        do {
            let health = try await bridge.checkHealth()
            if health.status == "ok" {
                print("[Session] Channel server health OK")
            }
        } catch {
            print("[Session] Health check failed (channel may still connect via WS): \(error.localizedDescription)")
        }
    }

    func disconnect() {
        speechManager.stopListening()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        bridge.disconnect()
        frameSourceStatus = .disconnected
        state = .disconnected
    }

    func connectGlasses() async {
        await rayBanManager.register()
    }

    func reregisterGlasses() async {
        await rayBanManager.register(force: true)
    }

    func allowGlassesMicrophone() async {
        let granted = await rayBanManager.requestMicrophonePermission()
        DiagLog.shared.add("Glasses microphone permission: \(granted ? "allowed" : "not allowed")")
    }

    // MARK: - Frame Source

    /// STORMBREAKER: only QR Scanner mode keeps the camera running continuously.
    var keepCameraOn: Bool { modeManager.activeMode.id == "qr_scanner" }

    private func stopActiveFrameSource() {
        cameraManager.stop()
        rayBanManager.stop()
        if activeFrameSource == .iPhone { frameSourceStatus = .disconnected }
    }

    /// Turn the chosen camera on, wait for one fresh photo, then turn it off again.
    private func captureFrameOnDemand() async -> Data? {
        let wasRunning = activeFrameSource == .iPhone ? cameraManager.isRunning : rayBanManager.isRunning
        if !wasRunning {
            cameraManager.latestFrame = nil
            rayBanManager.latestFrame = nil
            startActiveFrameSource()
        }
        // The glasses need a few seconds to connect; the phone camera needs a moment
        // for exposure, so the first frame is skipped.
        let timeout: TimeInterval = activeFrameSource == .iPhone ? 4 : 25
        if !wasRunning && activeFrameSource == .iPhone {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            cameraManager.latestFrame = nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        var frame: Data?
        while Date() < deadline {
            frame = activeFrameSource == .iPhone ? cameraManager.consumeFrame() : rayBanManager.consumeFrame()
            if frame != nil { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if !wasRunning && !keepCameraOn {
            stopActiveFrameSource()
            cameraManager.latestImage = nil
            rayBanManager.latestImage = nil
        }
        DiagLog.shared.add(frame != nil ? "Photo taken (\(activeFrameSource.rawValue))" : "No photo within \(Int(timeout)) s (\(activeFrameSource.rawValue))")
        if frame == nil && activeFrameSource == .rayBan {
            errorMessage = "Couldn't get a photo from the glasses (\(rayBanManager.glassesName)). Sent your question without it."
        }
        return frame
    }

    private func switchFrameSource() {
        cameraManager.stop()
        rayBanManager.stop()
        frameSourceStatus = .disconnected
        AudioSessionManager.shared.useGlassesAudio = (activeFrameSource == .rayBan)
        try? AudioSessionManager.shared.configureForVoiceChat()

        if activeFrameSource == .rayBan {
            // Reconfigure audio session for Bluetooth, then route mic
            try? AudioSessionManager.shared.configureForVoiceChat()
            // Retry mic routing after DAT SDK has had time to set up streaming
            // The SDK may reset the audio route when it starts
            for delay in [0.5, 1.5, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    AudioSessionManager.shared.routeToBluetoothMicIfAvailable()
                }
            }
        }
        if keepCameraOn { startActiveFrameSource() }
    }

    private func startActiveFrameSource() {
        do {
            switch activeFrameSource {
            case .iPhone:
                cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try cameraManager.start()
                frameSourceStatus = .connected
            case .rayBan:
                rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try rayBanManager.start()
            }
            errorMessage = nil
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Hey Meta launch (hands-free)

    private enum VoiceStage { case none, starting, listening, answering }
    private var voiceStage: VoiceStage = .none
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var voiceTimeoutTask: Task<Void, Never>?
    private var glassesSpeechText = ""
    private var glassesSpeechPauseTask: Task<Void, Never>?
    private let prompter = PromptSpeaker()

    /// Meta AI opened the app by voice ("Hey Meta, open the Stormbreaker app").
    /// One question, all on the glasses: listen, photo only if needed, answer, then everything off.
    func handleVoiceLaunch() async {
        guard voiceStage == .none, !isProcessing else {
            DiagLog.shared.add("Hey Meta launch ignored: already busy")
            return
        }
        voiceStage = .starting
        beginBackgroundTime()
        let screenOn = UIApplication.shared.applicationState == .active
        DiagLog.shared.add("Hey Meta launch received")
        if activeFrameSource != .rayBan { activeFrameSource = .rayBan }

        if !isConnected {
            await connect()
            for _ in 0..<50 where !isConnected {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        guard isConnected else {
            DiagLog.shared.add("Could not reach the VM")
            errorMessage = "Started by Hey Meta, but couldn't reach your VM. Check Tailscale."
            await finishVoiceSession(say: "I can't reach your server. Check that Tailscale is on.")
            return
        }
        DiagLog.shared.add("Connected to the VM")

        try? AudioSessionManager.shared.configureForVoiceChat()
        await prompter.say("Go ahead.")
        voiceStage = .listening
        startVoiceTimeout(seconds: 25, stage: .listening)

        if screenOn {
            // Screen on: the phone's speech recognition hears you through the glasses mic.
            do {
                try speechManager.startListening()
                awaitingVoiceQuestion = true
                state = .listening
                DiagLog.shared.add("Listening (phone speech recognition, glasses mic)")
                return
            } catch {
                DiagLog.shared.add("Phone mic unavailable: \(error.localizedDescription). Trying glasses speech.")
            }
        }
        // Screen off or phone mic refused: iOS won't let an app start the phone mic from the
        // background, so the glasses recognize your speech themselves and send the words.
        startGlassesSpeech()
    }

    private func startGlassesSpeech() {
        glassesSpeechText = ""
        rayBanManager.onTranscription = { [weak self] text, isFinal in
            guard let self, self.voiceStage == .listening else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.glassesSpeechText = trimmed
            self.currentTranscription = trimmed
            self.glassesSpeechPauseTask?.cancel()
            if isFinal {
                self.sendGlassesQuestion()
            } else {
                // No final result yet: treat a 1.5 s pause as the end of the question.
                self.glassesSpeechPauseTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled else { return }
                    self?.sendGlassesQuestion()
                }
            }
        }
        rayBanManager.onSpeechFailed = { [weak self] reason in
            guard let self, self.voiceStage == .listening else { return }
            DiagLog.shared.add("Glasses speech failed: \(reason)")
            Task { await self.finishVoiceSession(say: "I couldn't use the glasses microphone. Unlock your phone and try again.") }
        }
        do {
            try rayBanManager.startForSpeech()
            state = .listening
            DiagLog.shared.add("Listening (glasses speech recognition)")
        } catch {
            DiagLog.shared.add("Glasses session would not start: \(error.localizedDescription)")
            Task { await finishVoiceSession(say: "I couldn't connect to the glasses.") }
        }
    }

    private func sendGlassesQuestion() {
        guard voiceStage == .listening else { return }
        let text = glassesSpeechText
        guard !text.isEmpty else { return }
        glassesSpeechPauseTask?.cancel()
        rayBanManager.stopSpeech()
        DiagLog.shared.add("Heard: \(text)")
        Task { await handleUserSpeech(text) }
    }

    /// Called whenever the session state changes; ends the hands-free session at the right time.
    private func voiceStateChanged(_ newState: SessionState) {
        guard voiceStage != .none else { return }
        switch newState {
        case .thinking:
            if voiceStage != .answering {
                voiceStage = .answering
                DiagLog.shared.add("Asking Claude")
                startVoiceTimeout(seconds: 120, stage: .answering)
            }
        case .idle, .disconnected:
            if voiceStage == .answering {
                DiagLog.shared.add("Answer finished")
                Task { await finishVoiceSession(say: nil) }
            } else if voiceStage == .listening, !speechManager.isListening, !rayBanManager.isSpeechActive {
                DiagLog.shared.add("No question heard")
                Task { await finishVoiceSession(say: "I didn't hear a question.") }
            }
        default:
            break
        }
    }

    private func startVoiceTimeout(seconds: UInt64, stage: VoiceStage) {
        voiceTimeoutTask?.cancel()
        voiceTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.voiceStage == stage else { return }
            DiagLog.shared.add("Timed out while \(stage == .listening ? "listening" : "waiting for Claude")")
            let message = stage == .listening ? "I didn't hear a question." : "Claude didn't answer in time."
            await self.finishVoiceSession(say: message)
        }
    }

    /// Turn everything off: mic, glasses session, camera, background time.
    private func finishVoiceSession(say message: String?) async {
        guard voiceStage != .none else { return }
        voiceStage = .none
        voiceTimeoutTask?.cancel()
        glassesSpeechPauseTask?.cancel()
        awaitingVoiceQuestion = false
        speechManager.stopListening()
        rayBanManager.onTranscription = nil
        rayBanManager.onSpeechFailed = nil
        rayBanManager.stop()
        cameraManager.stop()
        if state == .listening { state = isConnected ? .idle : .disconnected }
        if let message { await prompter.say(message) }
        DiagLog.shared.add("Hands-free session ended; mic and camera off")
        endBackgroundTime()
    }

    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "HeyMetaQuestion") { [weak self] in
            Task { @MainActor in
                DiagLog.shared.add("iOS ended background time")
                self?.endBackgroundTime()
            }
        }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Interrupt

    func interruptSpeaking() {
        speechManager.stopSpeaking()
        print("[Session] Speaking interrupted by user — resuming listening")
        // Brief delay for audio session to settle after stopping playback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.startListening()
        }
    }

    // MARK: - Voice

    func toggleListening() {
        if speechManager.isListening {
            awaitingVoiceQuestion = false
            speechManager.stopListening()
            state = .idle
        } else {
            startListening()
        }
    }

    func startListening() {
        if speechManager.isSpeaking {
            speechManager.stopSpeaking()
        }
        do {
            try speechManager.startListening()
            awaitingVoiceQuestion = true
            state = .listening
            errorMessage = nil
        } catch {
            errorMessage = "Mic: \(error.localizedDescription)"
        }
    }

    private func setupBindings() {
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .assign(to: &$currentTranscription)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in
                // STORMBREAKER: only a question you tapped the mic for is sent.
                guard let self, self.awaitingVoiceQuestion else { return }
                self.awaitingVoiceQuestion = false
                await self.handleUserSpeech(text)
            }
        }

        speechManager.onListeningTimedOut = { [weak self] in
            Task { @MainActor in
                guard let self, self.state == .listening else { return }
                self.awaitingVoiceQuestion = false
                self.state = self.isConnected ? .idle : .disconnected
            }
        }

        speechManager.setPauseThreshold(config.speechPauseThreshold)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.awaitingVoiceQuestion = false
                self?.speechManager.stopListening()
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)
    }

    // MARK: - Send Message

    func sendText(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await handleUserSpeech(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func handleUserSpeech(_ text: String) async {
        guard !isProcessing else { return }
        isProcessing = true

        // STORMBREAKER: one question per tap — the mic turns off once you've asked.
        speechManager.stopListening()
        transcript.append(TranscriptMessage(role: .user, text: text))
        currentTranscription = ""
        state = .thinking
        errorMessage = nil

        // Prepend mode system prompt as context
        let modeContext = modeManager.activeMode.systemPrompt
        let fullText = "[Mode: \(modeManager.activeMode.name)] \(modeContext)\n\nUser: \(text)"

        // STORMBREAKER: take one photo only if the question needs to see something
        // (QR Scanner mode always does). Otherwise the camera stays off.
        let wantsPhoto = keepCameraOn || Self.questionNeedsPhoto(text)
        let image: Data? = wantsPhoto ? await captureFrameOnDemand() : nil
        let source: String = activeFrameSource == .iPhone ? "iphone" : "rayban"

        if bridge.mode == .channel {
            // Channel mode: send via WebSocket or HTTP upload
            if let imageData = image, imageData.count > 100_000 {
                // Large images: use HTTP multipart (avoids base64 bloat)
                do {
                    try await bridge.uploadImage(text: fullText, image: imageData, source: source)
                } catch {
                    print("[Session] Upload error, falling back to WS: \(error)")
                    bridge.sendMessage(text: fullText, image: imageData, source: source)
                }
            } else {
                // Small images or text-only: send via WebSocket
                bridge.sendMessage(text: fullText, image: image, source: source)
            }
            print("[Session] Sent to channel: \"\(text)\" with \(image != nil ? "image" : "no image") [mode: \(modeManager.activeMode.name)]")
            // Reply comes back via onReply callback — don't set isProcessing = false here

        } else {
            // Gateway mode: REST fallback
            do {
                let response = try await bridge.chatREST(text: fullText, images: image.map { [$0] } ?? [])
                transcript.append(TranscriptMessage(
                    role: .assistant,
                    text: response.text,
                    toolCalls: response.tool_calls
                ))
                state = .speaking
                speechManager.speak(response.text)
                observeSpeechCompletion()
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
            isProcessing = false
        }
    }

    /// Simple word check: does this question ask about something in front of you?
    static func questionNeedsPhoto(_ text: String) -> Bool {
        let t = " " + text.lowercased()
            .replacingOccurrences(of: "[^a-z0-9' ]", with: " ", options: .regularExpression) + " "
        let phrases = [
            " look", " see ", " seeing", " saw ", " watch", " this ", " this?", " these ", " those ",
            " here ", " in front", " holding", " hold ", " read ", " reading", " scan", " identify",
            " recognize", " recognise", " picture", " photo", " image", " camera", " screen",
            " display", " monitor", " label", " sign ", " error", " message on", " show ",
            " what is it", " what's it", " what's that", " what is that", " who is that",
            " which one", " color", " colour", " wrong with", " broken", " damaged", " fix it",
            " fix this", " plugged", " cable", " port ", " led", " light ", " blinking",
            " translate", " model number", " serial", " barcode", " qr ", " code on",
        ]
        return phrases.contains { t.contains($0) }
    }

    private func observeSpeechCompletion() {
        speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.state == .speaking else { return }
                self.state = self.isConnected ? .idle : .disconnected
            }
            .store(in: &cancellables)
    }

    func resetConversation() async {
        transcript.removeAll()
        bridge.resetConversation()
        errorMessage = nil
    }
}
