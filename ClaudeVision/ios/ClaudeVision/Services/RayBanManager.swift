import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera
import MWDATSpeech

/// STORMBREAKER: every glasses step goes to the console and to the Hands-free Log in Settings.
@MainActor func rbLog(_ message: String) {
    print("[RayBan] \(message)")
    DiagLog.shared.add("Glasses: \(message)")
}

// Ported to Meta Wearables Device Access Toolkit 1.2 (DeviceSession + Camera).
// Public surface is unchanged, so the rest of VisionClaude needs no edits.
@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var deviceSelector: AutoDeviceSelector?
    private var sessionStateToken: AnyListenerToken?
    private var sessionErrorToken: AnyListenerToken?
    private var streamStateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var streamErrorToken: AnyListenerToken?
    private var deviceMonitorTask: Task<Void, Never>?
    private var deviceListTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?

    // STORMBREAKER: glasses speech recognition (runs on the glasses, works with the screen off)
    private var cameraWanted = true
    private var speechWanted = false
    private var sessionStarted = false
    private var speech: MWDATSpeech.Speech?
    private var speechTranscriptToken: (any AnyListenerToken)?
    private var speechStateToken: (any AnyListenerToken)?
    private var speechErrorToken: (any AnyListenerToken)?
    /// (text, isFinal) from the glasses' own speech recognition.
    var onTranscription: ((String, Bool) -> Void)?
    /// Glasses speech couldn't start; the reason is passed along.
    var onSpeechFailed: ((String) -> Void)?
    /// True while the glasses are (or are about to be) listening.
    var isSpeechActive: Bool { speechWanted }

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                self.applyRegistration(state)
            }
        }
        applyRegistration(wearables.registrationState)
    }

    private func applyRegistration(_ state: RegistrationState) {
        switch state {
        case .registered:
            registrationState = "registered"
            isRegistered = true
            // Registration finished: don't leave the status stuck on "Connecting..."
            if case .connecting = connectionStatus, deviceSelector == nil {
                connectionStatus = .disconnected
            }
        case .registering:
            registrationState = "registering"
        default:
            registrationState = "unregistered"
            isRegistered = false
        }
        rbLog("Registration: \(registrationState)")
    }

    /// force: register again even if already registered, so Meta AI picks up the app's
    /// current name (SDK 1.2 allows re-registering a registered app).
    func register(force: Bool = false) async {
        guard force || !isRegistered else { return }
        do {
            rbLog("Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            rbLog("Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        rbLog("Camera requested (registered: \(isRegistered))")
        cameraWanted = true
        if deviceSelector != nil {
            // A session is already up (for example for glasses speech): add the camera to it.
            if sessionStarted, camera == nil { Task { await self.attachCamera() } }
            return
        }
        try beginSession()
    }

    /// Start a glasses session for speech recognition only (no camera).
    func startForSpeech() throws {
        speechWanted = true
        if deviceSelector != nil {
            if sessionStarted, speech == nil { attachSpeech() }
            return
        }
        cameraWanted = false
        try beginSession()
    }

    func stopSpeech() {
        speechWanted = false
        speech?.stop()
    }

    /// Ask Meta AI for the glasses microphone (opens the Meta AI app). Do this with the screen on.
    func requestMicrophonePermission() async -> Bool {
        do {
            if try await Wearables.shared.checkPermissionStatus(.microphone) == .granted { return true }
            return try await Wearables.shared.requestPermission(.microphone) == .granted
        } catch {
            DiagLog.shared.add("Glasses mic permission error: \(error)")
            return false
        }
    }

    private func beginSession() throws {
        applyRegistration(Wearables.shared.registrationState)
        guard isRegistered else {
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector
        glassesName = "Waiting for glasses..."

        // Diagnostic: show what the SDK knows about the glasses (paired, link, compatibility),
        // so "waiting" is never a mystery.
        deviceListTask = Task { @MainActor in
            for await ids in wearables.devicesStream() {
                guard !self.hasActiveDevice else { continue }
                if ids.isEmpty {
                    self.glassesName = "Waiting: no glasses seen (on + unfolded?)"
                } else if let d = wearables.deviceForIdentifier(ids[0]) {
                    self.glassesName = "Seen \(d.nameOrId()): link \(String(describing: d.linkState)), \(String(describing: d.compatibility()))"
                }
                rbLog("Devices: \(ids) -> \(self.glassesName)")
            }
        }

        // Like Meta's CameraAccess sample: only create the session once the glasses are
        // actually available. Starting earlier fails with "no eligible device".
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                self.glassesName = device != nil ? "Ray-Ban Meta" : "Waiting for glasses..."
                rbLog("Active device: \(String(describing: device))")
                if device != nil, self.deviceSession == nil {
                    self.createAndStartSession()
                }
            }
        }
    }

    private func createAndStartSession() {
        guard deviceSession == nil, let selector = deviceSelector else { return }
        let wearables = Wearables.shared
        let session: DeviceSession
        do {
            session = try wearables.createSession(deviceSelector: selector)
        } catch {
            rbLog("createSession failed: \(error)")
            connectionStatus = .error(error.localizedDescription)
            return
        }
        deviceSession = session

        // Subscribe before start() so no transition is missed.
        sessionStateToken = session.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in self?.handleSessionState(state) }
        }
        sessionErrorToken = session.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                rbLog("Session error: \(error)")
                self?.connectionStatus = .error(error.localizedDescription)
            }
        }

        do {
            try session.start()
            rbLog("Device session starting...")
        } catch {
            rbLog("session.start failed: \(error)")
            connectionStatus = .error(error.localizedDescription)
            dropSession()
        }
    }

    /// Forget the current session but keep watching for the glasses, so the next
    /// time they become available a fresh session starts by itself.
    private func dropSession() {
        clearSpeech()
        sessionStateToken = nil
        sessionErrorToken = nil
        streamStateToken = nil
        frameToken = nil
        streamErrorToken = nil
        camera = nil
        deviceSession = nil
        isRunning = false
    }

    private func handleSessionState(_ state: DeviceSessionState) {
        rbLog("Session state: \(state)")
        switch state {
        case .started:
            sessionStarted = true
            DiagLog.shared.add("Glasses session started")
            if cameraWanted, camera == nil { Task { await self.attachCamera() } }
            if speechWanted, speech == nil { attachSpeech() }
        case .stopped:
            // Glasses folded, disconnected or session ended: start again when they come back.
            sessionStarted = false
            dropSession()
            if case .error = connectionStatus {} else { connectionStatus = .connecting }
            if hasActiveDevice {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if self.deviceSession == nil, self.deviceSelector != nil, self.hasActiveDevice {
                        self.createAndStartSession()
                    }
                }
            }
        default:
            if !isRunning { connectionStatus = .connecting }
        }
    }

    private func attachCamera() async {
        guard let session = deviceSession, camera == nil else { return }
        let wearables = Wearables.shared
        do {
            if try await wearables.checkPermissionStatus(.camera) != .granted {
                rbLog("Requesting camera permission (opens Meta AI)...")
                guard try await wearables.requestPermission(.camera) == .granted else {
                    connectionStatus = .error("Camera permission denied. Grant it in the Meta AI app.")
                    return
                }
            }
        } catch {
            rbLog("Permission error: \(error)")
        }

        let config = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)
        do {
            guard let newCamera = try session.addCamera(config: config) else {
                connectionStatus = .error("Couldn't open the glasses camera. Try again.")
                return
            }
            camera = newCamera
            let stream = newCamera.stream

            streamStateToken = stream.statePublisher.listen { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    rbLog("Stream state: \(state)")
                    switch state {
                    case .streaming:
                        if !self.isRunning { rbLog("Camera streaming") }
                        self.isRunning = true
                        self.connectionStatus = .connected
                    case .stopped:
                        self.isRunning = false
                        self.camera = nil
                    default:
                        self.connectionStatus = .connecting
                    }
                }
            }

            frameToken = stream.videoFramePublisher.listen { [weak self] (videoFrame: VideoFrame) in
                guard let uiImage = videoFrame.makeUIImage() else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.latestImage = uiImage
                    self.frameCount += 1
                    let now = Date()
                    if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                        self.lastCaptureTime = now
                        if let jpeg = uiImage.jpegData(compressionQuality: self.jpegQuality) {
                            self.latestFrame = jpeg
                        }
                    }
                }
            }

            streamErrorToken = stream.errorPublisher.listen { [weak self] error in
                Task { @MainActor [weak self] in
                    rbLog("Stream error: \(error)")
                    self?.connectionStatus = .error(error.localizedDescription)
                }
            }

            stream.start()
        } catch {
            connectionStatus = .error(error.localizedDescription)
        }
    }

    private func teardown() {
        clearSpeech()
        speechWanted = false
        cameraWanted = true
        sessionStarted = false
        sessionStateToken = nil
        sessionErrorToken = nil
        streamStateToken = nil
        frameToken = nil
        streamErrorToken = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        deviceListTask?.cancel()
        deviceListTask = nil
        camera = nil
        deviceSession = nil
        deviceSelector = nil
        isRunning = false
        if case .error = connectionStatus {} else { connectionStatus = .disconnected }
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func stop() {
        speech?.stop()
        camera?.stop()
        deviceSession?.stop()
        teardown()
        connectionStatus = .disconnected
    }

    // MARK: - Glasses speech

    private func clearSpeech() {
        speechTranscriptToken = nil
        speechStateToken = nil
        speechErrorToken = nil
        speech = nil
    }

    /// Attach the glasses' own speech recognizer to the running session and start it.
    /// The glasses may not be ready the instant the session starts, so it retries twice.
    private func attachSpeech(attempt: Int = 1) {
        guard let session = deviceSession, speech == nil, speechWanted else { return }
        Task { @MainActor in
            do {
                if try await Wearables.shared.checkPermissionStatus(.microphone) != .granted {
                    let msg = "Glasses microphone not allowed yet. In Stormbreaker Settings, tap Allow Glasses Microphone."
                    DiagLog.shared.add(msg)
                    self.onSpeechFailed?(msg)
                    return
                }
            } catch {
                DiagLog.shared.add("Glasses mic permission check failed: \(error)")
            }
            do {
                guard let newSpeech = try session.addSpeech() else {
                    let msg = "These glasses report no on-device speech recognition."
                    DiagLog.shared.add(msg)
                    self.onSpeechFailed?(msg)
                    return
                }
                self.speech = newSpeech
                self.speechTranscriptToken = newSpeech.transcriptionPublisher.listen { [weak self] result in
                    let text = result.text
                    let isFinal = result.isFinal
                    Task { @MainActor [weak self] in self?.onTranscription?(text, isFinal) }
                }
                self.speechStateToken = newSpeech.statePublisher.listen { state in
                    let desc = String(describing: state)
                    Task { @MainActor in DiagLog.shared.add("Glasses speech: \(desc)") }
                }
                self.speechErrorToken = newSpeech.errorPublisher.listen { [weak self] error in
                    let desc = String(describing: error)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        DiagLog.shared.add("Glasses speech error: \(desc)")
                        self.retryOrFailSpeech(attempt: attempt, reason: desc)
                    }
                }
                newSpeech.start()
                DiagLog.shared.add("Glasses speech starting (try \(attempt))")
            } catch {
                DiagLog.shared.add("Glasses speech would not attach: \(error)")
                self.retryOrFailSpeech(attempt: attempt, reason: String(describing: error))
            }
        }
    }

    private func retryOrFailSpeech(attempt: Int, reason: String) {
        guard speechWanted else { return }
        clearSpeech()
        try? deviceSession?.removeSpeech()
        if attempt < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.attachSpeech(attempt: attempt + 1)
            }
        } else {
            onSpeechFailed?(reason)
        }
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }
}
