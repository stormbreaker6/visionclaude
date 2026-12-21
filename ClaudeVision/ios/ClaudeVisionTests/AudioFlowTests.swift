@testable import ClaudeVision
import AVFoundation
import XCTest

/// The tap-to-talk mic flow. The simulator has no Bluetooth, so these check the logic
/// around the glasses mic (timeouts, fallback, stop, leaving call mode), not the radio.
@MainActor
final class AudioFlowTests: XCTestCase {

    override func tearDown() async throws {
        AudioSessionManager.shared.useGlassesAudio = false
        try await super.tearDown()
    }

    func testIPhoneModeUsesPhoneMicRightAway() async {
        AudioSessionManager.shared.useGlassesAudio = false
        let start = Date()
        let source = await AudioSessionManager.shared.prepareMicForListening()
        XCTAssertEqual(source, .iPhone)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord)
        XCTAssertNil(AudioSessionManager.shared.lastFallbackReason)
    }

    /// No glasses (simulator): don't hang for long, fall back to the phone mic and say why.
    func testGlassesModeFallsBackQuicklyWhenGlassesMicIsNotOffered() async {
        AudioSessionManager.shared.useGlassesAudio = true
        let start = Date()
        let source = await AudioSessionManager.shared.prepareMicForListening()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(source, .iPhone)
        XCTAssertLessThan(elapsed, 2.5, "Took \(elapsed) s to give up on a glasses mic that isn't there")
        let reason = AudioSessionManager.shared.lastFallbackReason ?? ""
        XCTAssertTrue(reason.hasPrefix("Mics iOS offered:"), reason)
    }

    /// After a question the glasses go back from call mode to full-quality sound.
    func testGlassesLeaveCallModeAfterQuestion() {
        AudioSessionManager.shared.useGlassesAudio = true
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        AudioSessionManager.shared.listeningEnded()
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
    }

    /// iPhone mode keeps its old behaviour after a question (no switching).
    func testIPhoneModeUntouchedAfterQuestion() {
        AudioSessionManager.shared.useGlassesAudio = false
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
        AudioSessionManager.shared.listeningEnded()
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord)
    }

    /// Tap the mic, then tap stop while the glasses mic is still getting ready:
    /// it must not start listening afterwards, and the glasses leave call mode.
    func testStopWhileGlassesMicIsGettingReady() async throws {
        AudioSessionManager.shared.useGlassesAudio = true
        let speech = SpeechManager()
        speech.prepareMic = {
            try? await Task.sleep(nanoseconds: 1_000_000_000) // glasses switching to call mode
            return .glasses
        }
        let task = Task { @MainActor in try await speech.startListening() }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(speech.isPreparingMic)
        XCTAssertFalse(speech.isListening)

        speech.stopListening()
        do {
            _ = try await task.value
            XCTFail("It started listening after stop was tapped")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(speech.isListening)
        XCTAssertFalse(speech.isPreparingMic)
        XCTAssertNil(speech.micSource)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
    }
}
