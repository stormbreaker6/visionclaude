@testable import ClaudeVision
import AVFoundation
import XCTest

/// Follow-up conversation (like Meta AI), the glasses mic setup, sound-level checks
/// and answer playback. No real Bluetooth in the simulator, so the mic is stubbed where needed.
@MainActor
final class ConversationTests: XCTestCase {

    override func tearDown() async throws {
        AudioSessionManager.shared.useGlassesAudio = false
        try await super.tearDown()
    }

    // MARK: Glasses mic setup

    /// Locks in Meta's CameraAccess setup. Voice-call mode (.voiceChat) is what gave
    /// "Listening: glasses mic" with nothing heard.
    func testGlassesMicUsesMetasRecordingSetup() {
        XCTAssertEqual(AudioSessionManager.glassesMicMode, .videoRecording)
        XCTAssertTrue(AudioSessionManager.glassesMicOptions.contains(.allowBluetooth))
        XCTAssertFalse(AudioSessionManager.glassesMicOptions.contains(.allowBluetoothA2DP))
        XCTAssertFalse(AudioSessionManager.glassesMicOptions.contains(.defaultToSpeaker))
    }

    // MARK: Sound checks

    func testDeadInputMeansNoBuffersOrPureZeros() {
        XCTAssertTrue(LevelMeter.isDeadInput(.init(buffers: 0, maxPeak: 0, lastPeak: 0)))
        XCTAssertTrue(LevelMeter.isDeadInput(.init(buffers: 12, maxPeak: 0, lastPeak: 0)))
        XCTAssertFalse(LevelMeter.isDeadInput(.init(buffers: 12, maxPeak: 0.0001, lastPeak: 0)))
        XCTAssertFalse(LevelMeter.isDeadInput(.init(buffers: 12, maxPeak: 0.3, lastPeak: 0.2)))
    }

    func testLevelMeterCollectsPeaks() {
        let meter = LevelMeter()
        meter.record(peak: 0.1)
        meter.record(peak: 0.4)
        meter.record(peak: 0.2)
        XCTAssertEqual(meter.read(), .init(buffers: 3, maxPeak: 0.4, lastPeak: 0.2))
        meter.reset()
        XCTAssertEqual(meter.read(), .init(buffers: 0, maxPeak: 0, lastPeak: 0))
    }

    func testPeakOfBuffer() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<160 { samples[i] = 0 }
        XCTAssertEqual(LevelMeter.peak(of: buffer), 0)
        samples[42] = -0.5
        samples[7] = 0.25
        XCTAssertEqual(LevelMeter.peak(of: buffer), 0.5, accuracy: 0.0001)
    }

    func testLevelBarRange() {
        XCTAssertEqual(LevelMeter.barLevel(peak: 0), 0)
        XCTAssertEqual(LevelMeter.barLevel(peak: 1), 1, accuracy: 0.001)
        XCTAssertEqual(LevelMeter.barLevel(peak: 0.00001), 0)
        let speech = LevelMeter.barLevel(peak: 0.1)
        XCTAssertGreaterThan(speech, 0.4)
        XCTAssertLessThan(speech, 0.9)
    }

    // MARK: Answer playback

    /// Glasses mode: playback setup waits for call mode to end and ends up in full-quality playback.
    func testPlaybackSetupInGlassesMode() async {
        AudioSessionManager.shared.useGlassesAudio = true
        let note = await AudioSessionManager.shared.prepareForPlayback()
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        XCTAssertFalse(note.isEmpty)
    }

    /// Stopping an answer before it starts calls back once and never plays it late.
    func testStoppedAnswerCompletesOnce() async throws {
        var finished = 0
        AudioDataPlayer.shared.play(data: Data([0, 1, 2, 3])) { finished += 1 }
        AudioDataPlayer.shared.stop()
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(finished, 1)
    }

    // MARK: Follow-up conversation

    func testFollowUpAfterAnswerThenStopsWhenQuiet() async throws {
        let viewModel = SessionViewModel()
        try await Task.sleep(nanoseconds: 300_000_000)
        viewModel.isConnected = true
        // Keep the mic "getting ready" so no real audio is touched in the simulator.
        viewModel.speechManager.prepareMic = {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return .iPhone
        }

        // Tap: a conversation starts.
        viewModel.startListening()
        XCTAssertTrue(viewModel.conversationActive)
        XCTAssertEqual(viewModel.state, .listening)
        XCTAssertFalse(viewModel.listeningIsFollowUp)

        // Answer spoken: it listens again by itself for a follow-up.
        viewModel.speechManager.stopListening()
        viewModel.state = .speaking
        viewModel.isProcessing = false
        viewModel.answerFinished()
        XCTAssertEqual(viewModel.state, .listening)
        XCTAssertTrue(viewModel.listeningIsFollowUp)
        XCTAssertTrue(viewModel.conversationActive)

        // Quiet during the follow-up window: conversation over, mic off.
        viewModel.speechManager.onListeningTimedOut?()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(viewModel.conversationActive)
        XCTAssertEqual(viewModel.state, .idle)

        // A later answer doesn't reopen the mic once the conversation is over.
        viewModel.state = .speaking
        viewModel.answerFinished()
        XCTAssertEqual(viewModel.state, .idle)
    }

    func testTapToStopEndsConversation() async throws {
        let viewModel = SessionViewModel()
        try await Task.sleep(nanoseconds: 300_000_000)
        viewModel.isConnected = true
        viewModel.speechManager.prepareMic = {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return .iPhone
        }
        viewModel.startListening()
        try await Task.sleep(nanoseconds: 100_000_000)
        viewModel.toggleListening()
        XCTAssertFalse(viewModel.conversationActive)
        XCTAssertEqual(viewModel.state, .idle)

        viewModel.state = .speaking
        viewModel.answerFinished()
        XCTAssertEqual(viewModel.state, .idle, "Mic reopened after you tapped stop")
    }
}
