import Foundation
import AVFoundation

/// Which microphone is live while you ask a question.
enum MicSource: String {
    case glasses = "glasses mic"
    case iPhone = "iPhone mic"
}

/// A plain copy of an audio port, so the choice of mic can be unit tested without hardware.
struct AudioPortInfo: Equatable {
    let type: AVAudioSession.Port
    let name: String

    init(type: AVAudioSession.Port, name: String) {
        self.type = type
        self.name = name
    }

    init(_ port: AVAudioSessionPortDescription) {
        self.init(type: port.portType, name: port.portName)
    }
}

/// STORMBREAKER: how the glasses' mic is picked.
///
/// The glasses' mic is their Bluetooth hands-free (HFP, "call mode") input. Their music
/// profile (A2DP) has no mic at all, so it is never picked as an input. When more than one
/// hands-free device is connected, the one named like the glasses wins.
enum MicRouting {
    static func glassesInputIndex(in inputs: [AudioPortInfo]) -> Int? {
        let handsFree = inputs.indices.filter { inputs[$0].type == .bluetoothHFP }
        if let named = handsFree.first(where: { looksLikeGlasses(inputs[$0].name) }) {
            return named
        }
        return handsFree.first
    }

    static func looksLikeGlasses(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("ray-ban") || n.contains("rayban") || n.contains("ray ban")
            || n.contains("meta") || n.hasPrefix("rb ")
    }

    /// True when iOS is actually recording from a hands-free Bluetooth mic right now.
    static func routeUsesGlassesMic(_ routeInputs: [AudioPortInfo]) -> Bool {
        routeInputs.contains { $0.type == .bluetoothHFP }
    }

    /// One line for the screen when the glasses' mic could not be used.
    static func describe(available: [AudioPortInfo], inUse: [AudioPortInfo], outputs: [AudioPortInfo]) -> String {
        func names(_ ports: [AudioPortInfo]) -> String {
            ports.isEmpty ? "none" : ports.map(\.name).joined(separator: ", ")
        }
        return "Mics iOS offered: \(names(available)). In use: \(names(inUse)). Sound to: \(names(outputs))."
    }
}

class AudioSessionManager {
    static let shared = AudioSessionManager()

    private init() {
        setupNotifications()
    }

    /// STORMBREAKER: true only while the Ray-Ban glasses are the chosen source.
    /// In iPhone mode the phone's own mic is used, even if the glasses are switched on nearby.
    var useGlassesAudio = false

    /// How long to wait for iOS to switch the glasses into call mode.
    var glassesMicTimeout: TimeInterval = 4.0
    /// If the glasses' hands-free mic hasn't even been offered by now, they aren't connected.
    var glassesPortTimeout: TimeInterval = 1.5

    /// Why the last question fell back to the iPhone mic in glasses mode (nil if it didn't).
    private(set) var lastFallbackReason: String?

    // MARK: - Listening

    /// Get a mic ready for one question and say which one is live.
    ///
    /// Glasses mode works like Meta's own CameraAccess sample: record with Bluetooth
    /// hands-free only (no A2DP option, because the glasses can't use their mic and their
    /// music profile at the same time), pick the glasses' hands-free input, and wait until
    /// iOS confirms it is the live input. Only then may recording start, otherwise the
    /// recorder stays on the phone mic. If the glasses' mic never comes up, the iPhone mic
    /// is used so the question still works, and the reason is kept for the screen.
    @MainActor
    func prepareMicForListening() async -> MicSource {
        guard useGlassesAudio else {
            lastFallbackReason = nil
            configureForPhoneMic()
            return .iPhone
        }
        if await switchToGlassesMic() {
            lastFallbackReason = nil
            return .glasses
        }
        let session = AVAudioSession.sharedInstance()
        lastFallbackReason = MicRouting.describe(
            available: (session.availableInputs ?? []).map { AudioPortInfo($0) },
            inUse: session.currentRoute.inputs.map { AudioPortInfo($0) },
            outputs: session.currentRoute.outputs.map { AudioPortInfo($0) }
        )
        print("[Audio] Glasses mic not available. \(lastFallbackReason ?? "")")
        if Task.isCancelled { return .iPhone }
        configureForPhoneMic()
        return .iPhone
    }

    /// Exactly the session Meta's CameraAccess sample uses to record the glasses mic.
    ///
    /// Mode .videoRecording, not .voiceChat: in voice-call mode iOS hands the glasses'
    /// call audio to its voice-processing unit, and a normal recorder tap only ever sees
    /// silence (what you hit: "Listening: glasses mic" but nothing heard).
    static let glassesMicMode: AVAudioSession.Mode = .videoRecording
    /// .allowBluetooth is the hands-free (HFP) option; iOS 26 renamed it .allowBluetoothHFP.
    static let glassesMicOptions: AVAudioSession.CategoryOptions = [.allowBluetooth, .mixWithOthers]

    @MainActor
    private func switchToGlassesMic() async -> Bool {
        let session = AVAudioSession.sharedInstance()
        // Let go of the previous answer's playback first, so the glasses' call audio is
        // attached to this new recording setup and not left on the old playback one.
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        do {
            try session.setCategory(.playAndRecord, mode: Self.glassesMicMode, options: Self.glassesMicOptions)
            try session.setActive(true)
        } catch {
            print("[Audio] Couldn't set up glasses call mode: \(error)")
            return false
        }

        let start = Date()
        var requestedUID: String?
        while !Task.isCancelled {
            let elapsed = Date().timeIntervalSince(start)
            if MicRouting.routeUsesGlassesMic(session.currentRoute.inputs.map { AudioPortInfo($0) }) {
                print("[Audio] ✅ Glasses mic live after \(String(format: "%.1f", elapsed)) s")
                return true
            }
            let inputs = session.availableInputs ?? []
            if let index = MicRouting.glassesInputIndex(in: inputs.map { AudioPortInfo($0) }) {
                let port = inputs[index]
                if requestedUID != port.uid {
                    do {
                        try session.setPreferredInput(port)
                        requestedUID = port.uid
                        print("[Audio] Asked iOS for glasses mic: \(port.portName)")
                    } catch {
                        print("[Audio] setPreferredInput(\(port.portName)) failed: \(error)")
                    }
                }
            } else if elapsed >= glassesPortTimeout {
                return false
            }
            if elapsed >= glassesMicTimeout { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// The phone's own mic and speaker (iPhone mode, and the fallback in glasses mode).
    func configureForPhoneMic() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
            try session.setActive(true)
        } catch {
            print("[Audio] Couldn't set up iPhone mic: \(error)")
        }
        routeToBuiltInMic()
    }

    /// Prefer the iPhone's own microphone.
    func routeToBuiltInMic() {
        let session = AVAudioSession.sharedInstance()
        guard let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
        do {
            try session.setPreferredInput(builtIn)
            print("[Audio] Using iPhone mic")
        } catch {
            print("[Audio] Failed to select iPhone mic: \(error)")
        }
    }

    /// After a question in glasses mode: take the glasses out of call mode so the answer
    /// plays through them in full quality (Meta: deactivate, then go back to .playback).
    func listeningEnded() {
        guard useGlassesAudio else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            print("[Audio] Deactivate after listening failed: \(error)")
        }
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    }

    /// Before an answer is played (server or ElevenLabs audio).
    ///
    /// Glasses mode: wait until the glasses have left call mode (that takes a moment after
    /// a question; a quick answer used to arrive first and fail to play), then set up
    /// full-quality playback, retrying a few times. Returns a note for the voice log.
    @MainActor
    func prepareForPlayback() async -> String {
        let session = AVAudioSession.sharedInstance()
        if useGlassesAudio {
            let start = Date()
            while session.currentRoute.outputs.contains(where: { $0.portType == .bluetoothHFP }),
                  Date().timeIntervalSince(start) < 2 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        var lastError: Error?
        for attempt in 1...3 {
            do {
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                try session.setActive(true)
                let outputs = session.currentRoute.outputs.map(\.portName).joined(separator: ", ")
                return "to \(outputs.isEmpty ? "?" : outputs)" + (attempt > 1 ? " (try \(attempt))" : "")
            } catch {
                lastError = error
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        return "sound setup failed: \(lastError?.localizedDescription ?? "unknown")"
    }

    /// Before the phone's own voice speaks an answer in glasses mode.
    func prepareForSpeaking() {
        guard useGlassesAudio else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
    }

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Notifications

    private func setupNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    @objc private func handleRouteChange(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }
        // STORMBREAKER: only logged. The mic is chosen fresh each time you tap, so a device
        // connecting no longer flips the glasses into call mode while nobody is asking anything.
        let inputs = AVAudioSession.sharedInstance().currentRoute.inputs.map(\.portName)
        print("[Audio] Route change (\(reason.rawValue)); inputs now: \(inputs)")
    }

    @objc private func handleInterruption(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        switch type {
        case .began:
            NotificationCenter.default.post(name: .audioInterruptionBegan, object: nil)
        case .ended:
            // Tap-to-talk: nothing to resume. The next tap sets the mic up again.
            NotificationCenter.default.post(name: .audioInterruptionEnded, object: nil)
        @unknown default:
            break
        }
    }
}

extension Notification.Name {
    static let audioInterruptionBegan = Notification.Name("audioInterruptionBegan")
    static let audioInterruptionEnded = Notification.Name("audioInterruptionEnded")
}
