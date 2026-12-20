import Foundation
import MWDATCore

/// STORMBREAKER: answers "Hey Meta, open the Stormbreaker app".
///
/// Meta AI launches (or brings forward) the app and sends it a LaunchApp invocation over
/// the glasses link. Every invocation must be answered exactly once, or Meta AI keeps
/// waiting and tells the wearer the app isn't responding. Based on Meta's BirdSpotter
/// sample (DatGlassesVoiceRepository).
///
/// A channel that errors is closed and retried with a growing wait (0.5 s up to 60 s), like
/// Meta's sample, and gives up after 8 failures in a row, so it can never hammer the glasses
/// link. It can be switched off in Settings.
@MainActor
final class VoiceLaunchListener: ObservableObject {
    /// Called on the main actor after Meta AI has been answered.
    var onLaunch: (() -> Void)?

    /// Shown in Settings so a test can tell whether Meta ever reached the app.
    @Published private(set) var status: String = "Not started"
    @Published private(set) var lastLaunch: Date?
    @Published var isEnabled: Bool = UserDefaults.standard.object(forKey: "heyMetaEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "heyMetaEnabled")
            if isEnabled { start() } else { shutDown() }
        }
    }

    private var stream: VoiceInvocationsStream?
    private var listeningOn: DeviceIdentifier?
    private var invocationToken: (any AnyListenerToken)?
    private var errorToken: (any AnyListenerToken)?
    private var deviceTokens: [any AnyListenerToken] = []
    private var deviceTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var failures = 0
    private let maxFailures = 8

    func start() {
        guard isEnabled, deviceTask == nil else { return }
        DiagLog.shared.add("Hey Meta: listener starting")
        deviceTask = Task { @MainActor [weak self] in
            await Self.awaitRegistered()
            guard let self, !Task.isCancelled, self.isEnabled else { return }
            self.openChannel()
            for await _ in Wearables.shared.devicesStream() {
                guard !Task.isCancelled else { return }
                self.watchLinks()
                self.ensureListening()
            }
        }
    }

    private func shutDown() {
        deviceTask?.cancel()
        deviceTask = nil
        retryTask?.cancel()
        retryTask = nil
        closeChannel()
        deviceTokens.removeAll()
        failures = 0
        status = "Off"
        DiagLog.shared.add("Hey Meta: listener switched off")
    }

    private static func awaitRegistered() async {
        if case .registered = Wearables.shared.registrationState { return }
        for await state in Wearables.shared.registrationStateStream() {
            if case .registered = state { return }
        }
    }

    private func openChannel() {
        guard stream == nil else { return }
        do {
            let newStream = try VoiceInvocationsStream(wearables: Wearables.shared)
            stream = newStream
            invocationToken = newStream.invocationsPublisher.listen { [weak self] invocation in
                Task { @MainActor [weak self] in await self?.answer(invocation) }
            }
            errorToken = newStream.errorPublisher.listen { [weak self] error in
                let desc = String(describing: error)
                Task { @MainActor [weak self] in self?.channelFailed(desc) }
            }
            status = "Waiting for glasses"
            ensureListening()
        } catch {
            channelFailed("could not open: \(error)")
        }
    }

    private func closeChannel() {
        if listeningOn != nil { stream?.stop() }
        stream = nil
        listeningOn = nil
        invocationToken = nil
        errorToken = nil
    }

    /// Close the channel and try again later, waiting longer after each failure.
    private func channelFailed(_ reason: String) {
        guard isEnabled else { return }
        closeChannel()
        failures += 1
        DiagLog.shared.add("Hey Meta: channel error (\(failures)/\(maxFailures)): \(reason)")
        guard failures < maxFailures else {
            status = "Stopped after repeated errors: \(reason)"
            DiagLog.shared.add("Hey Meta: giving up until the app is reopened")
            return
        }
        status = "Retrying after error: \(reason)"
        let delay = min(0.5 * pow(2.0, Double(failures - 1)), 60)
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isEnabled else { return }
            self.openChannel()
        }
    }

    /// Re-check the channel whenever a pair of glasses connects or disconnects.
    private func watchLinks() {
        deviceTokens.removeAll()
        for id in Wearables.shared.devices {
            guard let device = Wearables.shared.deviceForIdentifier(id) else { continue }
            deviceTokens.append(device.addLinkStateListener { [weak self] _ in
                Task { @MainActor [weak self] in self?.ensureListening() }
            })
        }
    }

    private func ensureListening() {
        guard isEnabled, let stream, let id = Wearables.shared.devices.first, id != listeningOn else { return }
        if listeningOn != nil { stream.stop() }
        listeningOn = nil
        do {
            try stream.start(deviceIdentifier: id)
            listeningOn = id
            status = "Listening for \"Hey Meta, open the Stormbreaker app\""
            DiagLog.shared.add("Hey Meta: listening on the glasses")
        } catch {
            // Not an error worth retrying on a clock: the next glasses/link change asks again.
            status = "Waiting for glasses link (\(error))"
            DiagLog.shared.add("Hey Meta: waiting for glasses link (\(error))")
        }
    }

    private func answer(_ invocation: any VoiceInvocation) async {
        guard let launch = invocation as? LaunchApp else {
            DiagLog.shared.add("Hey Meta: ignored \(String(describing: invocation))")
            return
        }
        // Answer Meta AI first: it is waiting on this, not on what the app does next.
        let delivered = await launch.responseHandle.sendSuccess(actionOutput: nil)
        DiagLog.shared.add("Hey Meta: launch received (answer delivered: \(delivered))")
        failures = 0
        lastLaunch = Date()
        status = "Started by Hey Meta"
        onLaunch?()
    }
}
