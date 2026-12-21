@testable import ClaudeVision
import AVFoundation
import XCTest

/// Which input counts as "the glasses mic", decided without any hardware.
final class MicRoutingTests: XCTestCase {

    private let phoneMic = AudioPortInfo(type: .builtInMic, name: "iPhone Microphone")
    private let glassesCallMode = AudioPortInfo(type: .bluetoothHFP, name: "RB Meta 013P")
    private let glassesMusic = AudioPortInfo(type: .bluetoothA2DP, name: "RB Meta 013P")
    private let carKit = AudioPortInfo(type: .bluetoothHFP, name: "Honda HandsFreeLink")

    func testPicksGlassesHandsFreeMicOverPhoneMic() {
        XCTAssertEqual(MicRouting.glassesInputIndex(in: [phoneMic, glassesCallMode]), 1)
    }

    func testNeverPicksMusicProfileBecauseItHasNoMic() {
        XCTAssertNil(MicRouting.glassesInputIndex(in: [phoneMic, glassesMusic]))
    }

    func testPrefersGlassesWhenAnotherHandsFreeDeviceIsConnected() {
        XCTAssertEqual(MicRouting.glassesInputIndex(in: [carKit, phoneMic, glassesCallMode]), 2)
    }

    func testAnyHandsFreeMicIfNoNameMatches() {
        let unnamed = AudioPortInfo(type: .bluetoothHFP, name: "Headset")
        XCTAssertEqual(MicRouting.glassesInputIndex(in: [phoneMic, unnamed]), 1)
    }

    func testNoGlassesMicWhenNothingOffered() {
        XCTAssertNil(MicRouting.glassesInputIndex(in: []))
        XCTAssertNil(MicRouting.glassesInputIndex(in: [phoneMic]))
    }

    func testRouteCheckOnlyTrustsHandsFreeInput() {
        XCTAssertTrue(MicRouting.routeUsesGlassesMic([glassesCallMode]))
        XCTAssertFalse(MicRouting.routeUsesGlassesMic([phoneMic]))
        XCTAssertFalse(MicRouting.routeUsesGlassesMic([]))
    }

    func testGlassesNames() {
        for name in ["RB Meta 013P", "Ray-Ban Meta", "Meta Ray-Ban Display", "rayban glasses"] {
            XCTAssertTrue(MicRouting.looksLikeGlasses(name), name)
        }
        for name in ["iPhone Microphone", "AirPods Pro", "Honda HandsFreeLink"] {
            XCTAssertFalse(MicRouting.looksLikeGlasses(name), name)
        }
    }

    func testFallbackReasonListsWhatIOSOffered() {
        let text = MicRouting.describe(available: [phoneMic], inUse: [phoneMic], outputs: [glassesMusic])
        XCTAssertEqual(text, "Mics iOS offered: iPhone Microphone. In use: iPhone Microphone. Sound to: RB Meta 013P.")
    }
}
