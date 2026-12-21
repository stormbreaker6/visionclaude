@testable import ClaudeVision
import MWDATCore
import MWDATMockDevice
import UIKit
import XCTest

/// The fix for the stuck picture, checked two ways: directly (a late frame is dropped) and
/// through the real "take one photo for a question" flow with Meta's simulated glasses.
@MainActor
final class GlassesPictureTests: XCTestCase {

    private var glasses: MockGlasses?

    private func tinyImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    /// A frame sent before the camera stopped but arriving after must be thrown away.
    func testFrameArrivingAfterStopIsDropped() {
        let manager = RayBanManager()
        let beforeStop = manager.streamGeneration
        manager.stop()
        manager.deliverFrame(tinyImage(), generation: beforeStop)
        XCTAssertNil(manager.latestImage)
        XCTAssertNil(manager.latestFrame)
    }

    /// A frame from the current camera session is shown as normal.
    func testFrameFromCurrentCameraIsShown() {
        let manager = RayBanManager()
        manager.deliverFrame(tinyImage(), generation: manager.streamGeneration)
        XCTAssertNotNil(manager.latestImage)
        XCTAssertNotNil(manager.latestFrame)
    }

    /// The real flow: ask a question that needs a photo in Ray-Ban mode, three times.
    /// Each time a photo must come back, and afterwards the screen must be black
    /// (no glasses picture shown) and stay black.
    func testPhotoForAQuestionThenScreenGoesBlack() async throws {
        try? Wearables.configure()
        MockDeviceKit.shared.enable()
        let device = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
        glasses = device
        let feed = try XCTUnwrap(
            Bundle(for: GlassesPictureTests.self).url(forResource: "mockfeed", withExtension: "mp4")
        )
        device.services.camera.setCameraFeed(fileURL: feed)
        device.powerOn()
        device.don()
        try await Task.sleep(nanoseconds: 1_000_000_000)

        let viewModel = SessionViewModel()
        viewModel.activeFrameSource = .rayBan
        defer { viewModel.rayBanManager.cleanup() }

        for round in 1...3 {
            let photo = await viewModel.captureFrameOnDemand()
            XCTAssertNotNil(photo, "Round \(round): no photo from the test glasses")
            XCTAssertGreaterThan(photo?.count ?? 0, 1000, "Round \(round): photo is empty")

            // Screen updates arrive on the next run-loop turns; give them a moment.
            let cleared = await waitUntil(1) { !viewModel.showsGlassesPicture }
            XCTAssertTrue(cleared, "Round \(round): glasses picture still on screen after the photo")

            // ...and it must stay black.
            let end = Date().addingTimeInterval(2)
            var cameBack = false
            while Date() < end {
                if viewModel.showsGlassesPicture || viewModel.rayBanManager.latestImage != nil {
                    cameBack = true
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(cameBack, "Round \(round): picture came back on screen after the photo")
            XCTAssertFalse(viewModel.rayBanManager.isRunning, "Round \(round): camera left on")
        }
    }

    override func tearDown() async throws {
        if glasses != nil { await MockDeviceKit.shared.disable() }
        glasses = nil
        try await super.tearDown()
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }
}
