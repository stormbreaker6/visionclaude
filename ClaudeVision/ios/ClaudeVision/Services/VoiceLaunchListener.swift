import Foundation
import MWDATCore

/// STORMBREAKER: answers "Hey Meta, open the Stormbreaker app".
///
/// Meta AI launches (or brings forward) the app and sends it a LaunchApp invocation over
/// the glasses link. Every invocation must be answered exactly once, or Meta AI keeps
/// waiting and tells the wearer the app isn't responding. Based on Meta's BirdSpotter
/// sample (DatGlassesVoiceRepository), simplified to one listener.
@MainActor
final class VoiceLaunchListener: ObservableObject {
    /// Called on the main actor after Meta AI has been answered.
    var onLaunch: (() -> Void)?

    /// Shown in Settings so a test can tell whether Meta ever reached the app.
    @Published private(set) var status: String = "Not started"
    @Published private(set) var lastLaunch: Date?

    private var stream: VoiceInvocationsStream?
    private var listeningOn: DeviceIdentifier?
    private var invocationToken: (any AnyListenerToken)?
    private var errorToken: (any AnyListenerToken)?
    private var deviceTokens: [any AnyListenerToken] = []
    private var loopTask: Task<Void, Never>?
    private var needsReopen = false

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { @MainActor [weak self] in
            var delay: UInt64 = 500_000_000
            while !Task.isCancelled {
                guard let self else { return }
                await Self.awaitRegistered()
                self.openChannel()
                // Follow the glasses list; reopen if the channel reports an error.
                for await _ in Wearables.shared.devicesStream() {
                    if Task.isCancelled { return }
                    self.watchLinks()
                    self.ensureListening()
                    if self.needsReopen { break }
                }
                self.closeChannel()
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, 30_000_000_000)
            }
        }
    }

    private static func awaitRegistered() async {
        if case .registered = Wearables.shared.registrationState { return }
        for await state in Wearables.shared.registrationStateStream() {
            if case .registered = state { return }
        }
    }

    private func openChannel() {
        needsReopen = false
        do {
            let newStream = try VoiceInvocationsStream(wearables: Wearables.shared)
            stream = newStream
            invocationToken = newStream.invocationsPublisher.listen { [weak self] invocation in
                Task { @MainActor [weak self] in await self?.answer(invocation) }
            }
            errorToken = newStream.errorPublisher.listen { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    print("[VoiceLaunch] error: \(String(reflecting: error))")
                    self.status = "Error: \(String(describing: error))"
                    self.needsReopen = true
                    self.listeningOn = nil
                    self.ensureListening()
                }
            }
            status = "Waiting for glasses"
            ensureListening()
        } catch {
            print("[VoiceLaunch] could not open: \(error)")
            status = "Could not open: \(error)"
            needsReopen = true
        }
    }

    private func closeChannel() {
        if listeningOn != nil { stream?.stop() }
        stream = nil
        listeningOn = nil
        invocationToken = nil
        errorToken = nil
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
        guard let stream, let id = Wearables.shared.devices.first, id != listeningOn else { return }
        if listeningOn != nil { stream.stop() }
        listeningOn = nil
        do {
            try stream.start(deviceIdentifier: id)
            listeningOn = id
            status = "Listening for \"Hey Meta, open the Stormbreaker app\""
            print("[VoiceLaunch] listening on \(id)")
        } catch {
            // Retried on the next glasses/link change.
            status = "Waiting for glasses link (\(error))"
            print("[VoiceLaunch] start failed: \(error)")
        }
    }

    private func answer(_ invocation: any VoiceInvocation) async {
        guard let launch = invocation as? LaunchApp else {
            print("[VoiceLaunch] ignored \(String(describing: invocation))")
            return
        }
        // Answer Meta AI first: it is waiting on this, not on what the app does next.
        let delivered = await launch.responseHandle.sendSuccess(actionOutput: nil)
        print("[VoiceLaunch] launch received, answer delivered: \(delivered)")
        lastLaunch = Date()
        status = "Started by Hey Meta"
        onLaunch?()
    }
}
