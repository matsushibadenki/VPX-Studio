import XCTest
import AVFoundation
@testable import VPXStudio

final class ProductionPreflightTests: XCTestCase {
    private func frame(at time: Double) throws -> VideoFrame {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        let timestamp = CMTime(seconds: time, preferredTimescale: 1_000_000_000)
        return VideoFrame(identifier: 1, captureTime: timestamp, hostReceiveTime: timestamp,
            colorMetadata: .init(colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil),
            pixelBuffer: try XCTUnwrap(pixel), quality: .nominal)
    }

    func testFreshnessAndColorAreSeparateFromCameraOnlyCapture() throws {
        var video = try frame(at: 10)
        XCTAssertEqual(ProductionIssue.video(video, now: 10.2, profile: .liveFast, encoding: .automatic)?.reason, .unknownInputColor)
        XCTAssertNil(ProductionIssue.video(video, now: 10.2, profile: .liveFast, encoding: nil))
        XCTAssertNil(ProductionIssue.video(video, now: 10.5, profile: .liveFast, encoding: .sRGB))
        XCTAssertEqual(ProductionIssue.video(video, now: 10.3, profile: .liveQuality, encoding: .sRGB)?.reason, .preflightStale)
        video.telemetry.captured = 9
        XCTAssertEqual(ProductionIssue.video(video, now: 10, profile: .liveFast, encoding: nil)?.reason, .preflightStale)
    }

    func testTrackingChecksClockQualityAndVideoTime() {
        XCTAssertEqual(ProductionIssue.tracking(clock: .stale, quality: .nominal, aligned: true)?.reason, .preflightClock)
        XCTAssertEqual(ProductionIssue.tracking(clock: .current, quality: .lost, aligned: true)?.reason, .preflightTracking)
        XCTAssertEqual(ProductionIssue.tracking(clock: .current, quality: .nominal, aligned: false)?.reason, .preflightAlignment)
        XCTAssertNil(ProductionIssue.tracking(clock: .current, quality: .nominal, aligned: true))
    }

    func testPreviewMustBeCurrentAndBelongToTheSelectedSource() {
        let id = UUID()
        var metrics = RealtimeMetricsSnapshot()
        metrics.previewSourceID = id
        metrics.previewSubmittedAt = 4
        XCTAssertNotNil(ProductionIssue.preview(metrics, sourceID: UUID(), now: 4))
        XCTAssertNotNil(ProductionIssue.preview(metrics, sourceID: id, now: 5))
        XCTAssertNil(ProductionIssue.preview(metrics, sourceID: id, now: 4.1))
        metrics.protection = .unsupportedFormat
        XCTAssertEqual(ProductionIssue.preview(metrics, sourceID: id, now: 4)?.reason, .unsupportedInputFormat)
        metrics.gpuProtected = true
        XCTAssertEqual(ProductionIssue.preview(metrics, sourceID: id, now: 4)?.reason, .gpuProtection)
    }

    @MainActor func testFixedCameraFlowAndModeLock() throws {
        let studio = StudioModel(), id = UUID()
        XCTAssertEqual(studio.checkProduction()?.destination, .sources)
        studio.deviceRegistry.register(.init(id: id, displayName: "Camera", capabilities: [.video]), role: .primaryCamera)
        studio.deviceRegistry.updateState(for: id, to: .connected)
        studio.selectSource(id)
        studio.inputEncoding = .sRGB
        let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        let video = try frame(at: now)
        studio.realtimeCore.ingest(video, from: id)
        XCTAssertEqual(studio.checkProduction()?.destination, .calibration)
        var camera = CameraCalibration(name: "Test", imageWidth: 640, imageHeight: 360, fx: 500, fy: 500, cx: 320, cy: 180)
        camera.source = .measured
        try studio.restoreTakeCalibration(.init(id: UUID(), revision: 1, camera: camera, cameraID: id,
            lensID: "fixed", validatedAt: Date().addingTimeInterval(-2), expiresAt: Date().addingTimeInterval(60),
            reprojectionRMSEPixels: 0.4, sampleCount: 24))
        XCTAssertTrue(studio.canStartCameraRecording)
        XCTAssertFalse(studio.canStartCompositeRecording)
        studio.realtimeCore.metrics.recordFrameSubmitted(at: now, inputFrame: video, sourceID: id)
        studio.qualityProfile = .reviewCinema
        studio.mode = .live
        XCTAssertEqual(studio.mode, .build)
        studio.qualityProfile = .liveFast
        studio.mode = .live
        XCTAssertEqual(studio.mode, .live)
        XCTAssertTrue(studio.canStartCompositeRecording)
        XCTAssertTrue(studio.canStartLiveStream)
        // Cancel on this actor before the asynchronous microphone request runs.
        if RTMPPublisher.executable != nil {
            let target = try XCTUnwrap(LiveStreamDestination(server: "rtmp://127.0.0.1/live", streamKey: "test"))
            studio.startLiveStream(target)
            studio.mode = .build
            XCTAssertTrue(studio.isStreamingOrStarting)
            XCTAssertEqual(studio.mode, .live)
            studio.stopLiveStream()
        }
        studio.startCompositeRecording(in: FileManager.default.temporaryDirectory)
        XCTAssertTrue(studio.isPreparingRecording)
        studio.mode = .build
        XCTAssertEqual(studio.mode, .live)
        studio.finishCameraRecording()
        XCTAssertFalse(studio.modeLocked)
        studio.startCameraRecording(in: FileManager.default.temporaryDirectory)
        XCTAssertTrue(studio.modeLocked)
        studio.mode = .calibrate
        XCTAssertEqual(studio.mode, .live)
        studio.finishCameraRecording()
        studio.mode = .build
        XCTAssertEqual(studio.mode, .build)
        studio.realtimeCore.ingest(try frame(at: now - 1), from: id)
        studio.mode = .record
        XCTAssertEqual(studio.mode, .build)
        XCTAssertFalse(studio.canStartCameraRecording)
    }

    func testRecordingSizeHasEvenDimensionsAndProgramAspect() {
        let size = MetalRenderer.recordingSize(for: CGSize(width: 1391, height: 783))
        XCTAssertEqual(size, CGSize(width: 1376, height: 774))
        XCTAssertEqual(size.width * 9, size.height * 16)
        XCTAssertEqual(MetalRenderer.recordingSize(for: size), size)
    }
}
