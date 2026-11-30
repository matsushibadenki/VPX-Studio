import XCTest
import VPXCaptureProtocol
@testable import VPXStudio

final class NodeVideoAdaptationTests: XCTestCase {
    func testLowPriorityVideoStepsDownBeforePausingAndRecoversGradually() {
        let selected = UUID(), secondary = UUID()
        let heavy = NodeVideoLoad(megabitsPerSecond: 50, decodedFramesPerSecond: 60,
                                  decodeMillisecondsPerSecond: 450, transportDelayMilliseconds: 50)
        let light = NodeVideoLoad(megabitsPerSecond: 10, decodedFramesPerSecond: 24,
                                  decodeMillisecondsPerSecond: 100, transportDelayMilliseconds: 30)
        var policy = NodeVideoAdaptation()
        var lowQuality = CaptureVideoQuality.standard
        var paused = false
        func evaluate(_ second: UInt64, primaryLoad: NodeVideoLoad = .init(megabitsPerSecond: 50,
                      decodedFramesPerSecond: 60, decodeMillisecondsPerSecond: 450, transportDelayMilliseconds: 50),
                      enabled: Bool = true) -> NodeVideoAdaptation.Action? {
            policy.evaluate(now: second * 1_000_000_000, enabled: enabled, budgetMbps: 80, nodes: [
                .init(id: selected, priority: 2, load: primaryLoad, quality: .standard, supportsQuality: true,
                      automaticallyPaused: false, canChange: false, canPause: false),
                .init(id: secondary, priority: 0, load: paused ? nil : heavy, quality: lowQuality, supportsQuality: true,
                      automaticallyPaused: paused, canChange: true, canPause: true)
            ])
        }
        XCTAssertNil(evaluate(0))
        XCTAssertNil(evaluate(1))
        XCTAssertEqual(evaluate(2), .quality(secondary, .reduced))
        lowQuality = .reduced
        for second in 3...5 { XCTAssertNil(evaluate(UInt64(second))) }
        XCTAssertEqual(evaluate(6), .quality(secondary, .minimum))
        lowQuality = .minimum
        for second in 7...9 { XCTAssertNil(evaluate(UInt64(second))) }
        XCTAssertEqual(evaluate(10), .pause(secondary))
        paused = true
        for second in 11...19 { XCTAssertNil(evaluate(UInt64(second), primaryLoad: light)) }
        XCTAssertEqual(evaluate(20, primaryLoad: light), .resume(secondary))
        paused = false
        XCTAssertEqual(evaluate(21, enabled: false), .quality(secondary, .reduced))
        lowQuality = .reduced
        XCTAssertEqual(evaluate(22, enabled: false), .quality(secondary, .standard))
    }

    func testRecoveryDoesNotUpgradeAnAdmittedLowBandwidthStreamPastBudget() {
        let id = UUID()
        let load = NodeVideoLoad(megabitsPerSecond: 3, decodedFramesPerSecond: 24,
                                 decodeMillisecondsPerSecond: 100, transportDelayMilliseconds: 20)
        let node = NodeVideoAdaptation.Node(id: id, priority: 2, load: load, quality: .reduced,
            supportsQuality: true, automaticallyPaused: false, canChange: true, canPause: false)
        var policy = NodeVideoAdaptation()
        for second in 0...10 {
            XCTAssertNil(policy.evaluate(now: UInt64(second) * 1_000_000_000, enabled: true, budgetMbps: 12, nodes: [node]))
        }
        XCTAssertEqual(policy.evaluate(now: 11_000_000_000, enabled: true, budgetMbps: 60, nodes: [node]), .quality(id, .standard))
    }

    func testDecodeAndTransportPressureCanTriggerWithoutHighThroughput() {
        for load in [
            NodeVideoLoad(megabitsPerSecond: 2, decodedFramesPerSecond: 30,
                          decodeMillisecondsPerSecond: 810, transportDelayMilliseconds: 0),
            NodeVideoLoad(megabitsPerSecond: 2, decodedFramesPerSecond: 30,
                          decodeMillisecondsPerSecond: 200, transportDelayMilliseconds: 121)
        ] {
            let id = UUID()
            let node = NodeVideoAdaptation.Node(id: id, priority: 2, load: load, quality: .standard,
                supportsQuality: true, automaticallyPaused: false, canChange: true, canPause: false)
            var policy = NodeVideoAdaptation()
            XCTAssertNil(policy.evaluate(now: 0, enabled: true, budgetMbps: 80, nodes: [node]))
            XCTAssertNil(policy.evaluate(now: 1_000_000_000, enabled: true, budgetMbps: 80, nodes: [node]))
            XCTAssertEqual(policy.evaluate(now: 2_000_000_000, enabled: true, budgetMbps: 80, nodes: [node]),
                .quality(id, .reduced))
        }
    }

    func testQualityAcknowledgementAndTimeoutDoNotRepurposePause() throws {
        var control = NodeVideoQualityControl()
        let command = try XCTUnwrap(control.request(.reduced, now: 0))
        XCTAssertEqual(command.action, .setVideoProfile)
        XCTAssertEqual(command.videoQuality, .reduced)
        let envelope = try CaptureMessageEnvelope(kind: .control, payload: command)
        XCTAssertEqual(try envelope.decodePayload(CaptureNodeControlCommand.self), command)
        XCTAssertFalse(control.complete(.init(commandID: command.commandID, suspended: true), now: 1))
        XCTAssertFalse(control.complete(.init(commandID: UUID(), suspended: false,
            videoQuality: .reduced, accepted: true), now: 1))
        XCTAssertTrue(control.complete(.init(commandID: command.commandID, suspended: false,
            videoQuality: .reduced, accepted: true), now: 1))
        XCTAssertEqual(control.quality, .reduced)
        let second = try XCTUnwrap(control.request(.minimum, now: 2))
        control.expire(now: 3_000_000_002)
        XCTAssertTrue(control.unavailable)
        XCTAssertTrue(control.isUncertain)
        XCTAssertFalse(control.complete(.init(commandID: second.commandID, suspended: false,
            videoQuality: .minimum, accepted: true), now: 3_000_000_003))
        XCTAssertEqual(control.quality, .reduced)
    }

    func testVideoLoadWindowAndEncoderCadence() throws {
        var meter = NodeVideoLoadMeter()
        meter.observeVideo(bytes: 1_000_000, now: 0, transportMilliseconds: 90)
        meter.observeDecode(milliseconds: 25)
        XCTAssertNil(meter.sample(now: 999_999_999))
        let load = try XCTUnwrap(meter.sample(now: 1_000_000_000))
        XCTAssertEqual(load.megabitsPerSecond, 8)
        XCTAssertEqual(load.decodeMillisecondsPerSecond, 25)
        XCTAssertEqual(load.transportDelayMilliseconds, 90)
        XCTAssertNil(meter.sample(now: 2_000_000_000))
        var cadence = CaptureVideoCadence()
        let frameRate = CaptureVideoQuality.minimum.frameRate(for: .uhd60HEVC)
        let frames = (0..<30).filter { cadence.accepts(timestamp: UInt64($0) * 1_000_000_000 / 30, frameRate: frameRate) }
        XCTAssertEqual(frames.count, 12)
        XCTAssertTrue(cadence.accepts(timestamp: 5_000_000_000, frameRate: frameRate))
        XCTAssertFalse(cadence.accepts(timestamp: 5_030_000_000, frameRate: frameRate))
    }
}
