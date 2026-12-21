import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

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

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast
    /// STORMBREAKER: bumped every time the camera stops. Frames and stream updates already
    /// on their way from the glasses carry the old number and are dropped, so a late frame
    /// can't put a picture back on screen after the camera is off.
    private(set) var streamGeneration = 0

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
        print("[RayBan] Registration: \(registrationState)")
    }

    func register() async {
        guard !isRegistered else { return }
        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning, deviceSelector == nil else { return }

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
                print("[RayBan] Devices: \(ids) -> \(self.glassesName)")
            }
        }

        // Like Meta's CameraAccess sample: only create the session once the glasses are
        // actually available. Starting earlier fails with "no eligible device".
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                self.glassesName = device != nil ? "Ray-Ban Meta" : "Waiting for glasses..."
                print("[RayBan] Active device: \(String(describing: device))")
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
            print("[RayBan] createSession failed: \(error)")
            connectionStatus = .error(error.localizedDescription)
            return
        }
        deviceSession = session
        let generation = streamGeneration

        // Subscribe before start() so no transition is missed. Updates that arrive after
        // the glasses were turned off (older generation) are ignored.
        sessionStateToken = session.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, generation == self.streamGeneration else { return }
                self.handleSessionState(state)
            }
        }
        sessionErrorToken = session.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                print("[RayBan] Session error: \(error)")
                guard let self, generation == self.streamGeneration else { return }
                self.connectionStatus = .error(error.localizedDescription)
            }
        }

        do {
            try session.start()
            print("[RayBan] Device session starting...")
        } catch {
            print("[RayBan] session.start failed: \(error)")
            connectionStatus = .error(error.localizedDescription)
            dropSession()
        }
    }

    /// Forget the current session but keep watching for the glasses, so the next
    /// time they become available a fresh session starts by itself.
    private func dropSession() {
        streamGeneration += 1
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
        print("[RayBan] Session state: \(state)")
        switch state {
        case .started:
            if camera == nil { Task { await self.attachCamera() } }
        case .stopped:
            // Glasses folded, disconnected or session ended: start again when they come back.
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
        let generation = streamGeneration
        let wearables = Wearables.shared
        do {
            if try await wearables.checkPermissionStatus(.camera) != .granted {
                print("[RayBan] Requesting camera permission (opens Meta AI)...")
                guard try await wearables.requestPermission(.camera) == .granted else {
                    connectionStatus = .error("Camera permission denied. Grant it in the Meta AI app.")
                    return
                }
            }
        } catch {
            print("[RayBan] Permission error: \(error)")
        }

        // The camera may have been turned off while waiting for permission.
        guard generation == streamGeneration, deviceSession != nil, camera == nil else { return }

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
                    guard let self, generation == self.streamGeneration else { return }
                    print("[RayBan] Stream state: \(state)")
                    switch state {
                    case .streaming:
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
                    self?.deliverFrame(uiImage, generation: generation)
                }
            }

            streamErrorToken = stream.errorPublisher.listen { [weak self] error in
                Task { @MainActor [weak self] in
                    print("[RayBan] Stream error: \(error)")
                    guard let self, generation == self.streamGeneration else { return }
                    self.connectionStatus = .error(error.localizedDescription)
                }
            }

            stream.start()
        } catch {
            connectionStatus = .error(error.localizedDescription)
        }
    }

    private func teardown() {
        streamGeneration += 1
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
        camera?.stop()
        deviceSession?.stop()
        teardown()
        connectionStatus = .disconnected
    }

    /// A frame from the glasses. Dropped if the camera was turned off after it was sent.
    func deliverFrame(_ uiImage: UIImage, generation: Int) {
        guard generation == streamGeneration else { return }
        latestImage = uiImage
        frameCount += 1
        let now = Date()
        if now.timeIntervalSince(lastCaptureTime) >= frameInterval {
            lastCaptureTime = now
            if let jpeg = uiImage.jpegData(compressionQuality: jpegQuality) {
                latestFrame = jpeg
            }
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
