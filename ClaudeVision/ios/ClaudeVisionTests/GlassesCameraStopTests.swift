@testable import ClaudeVision
import MWDATCore
import MWDATMockDevice
import UIKit
import XCTest

/// Uses Meta's simulated Ray-Ban Meta glasses (MockDeviceKit) with a test video as the camera.
/// Only uses RayBanManager calls that also exist in the Saturday build, so the same test can
/// be run against that build to show it catches the stuck-picture bug.
@MainActor
final class GlassesCameraStopTests: XCTestCase {

    private var glasses: MockGlasses?

    override func setUp() async throws {
        try await super.setUp()
        try? Wearables.configure()
        MockDeviceKit.shared.enable()
        let device = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
        glasses = device
        let feed = try XCTUnwrap(
            Bundle(for: GlassesCameraStopTests.self).url(forResource: "mockfeed", withExtension: "mp4"),
            "Test video missing from the test bundle"
        )
        device.services.camera.setCameraFeed(fileURL: feed)
        device.powerOn()
        device.don()
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }

    override func tearDown() async throws {
        await MockDeviceKit.shared.disable()
        glasses = nil
        try await super.tearDown()
    }

    /// The bug: after a glasses photo, the last picture stayed on screen.
    /// Turn the glasses camera on and off several times; after every stop, no picture
    /// may come back and the camera must not claim to be running.
    func testNoPictureComesBackAfterGlassesCameraStops() async throws {
        let manager = RayBanManager()
        manager.startMonitoringRegistration()
        manager.configure(frameInterval: 0.1, jpegQuality: 0.5)
        defer { manager.cleanup() }

        var problems: [String] = []
        for round in 1...6 {
            manager.latestFrame = nil
            try manager.start()
            let gotFrame = await waitUntil(30) { manager.latestFrame != nil && manager.latestImage != nil }
            XCTAssertTrue(gotFrame, "Round \(round): no picture from the test glasses within 30 s")
            guard gotFrame else { break }

            manager.stop()

            // Watch for 2 s after the stop.
            let end = Date().addingTimeInterval(2)
            var pictureBack = false
            var claimsRunning = false
            while Date() < end {
                if manager.latestImage != nil { pictureBack = true }
                if manager.isRunning { claimsRunning = true }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            if pictureBack { problems.append("round \(round): picture came back after stop") }
            if claimsRunning { problems.append("round \(round): camera said running after stop") }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "; "))
    }

    /// Polls `condition` every 50 ms until it is true or `timeout` seconds pass.
    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }
}
