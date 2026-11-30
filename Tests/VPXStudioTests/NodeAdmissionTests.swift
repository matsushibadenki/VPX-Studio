import XCTest
import VPXCaptureProtocol
@testable import VPXStudio

final class NodeAdmissionTests: XCTestCase {
    private func hello(_ node: UUID = UUID(), video: Bool = true) -> CaptureNodeHello {
        CaptureNodeHello(nodeID: node, displayName: "Node", capabilities: video ? [.video, .timeSync] : [.pose, .timeSync])
    }

    func testAdmissionChoosesInitialQualityAndReservesUnmeasuredStreams() {
        var policy = NodeAdmissionPolicy()
        let first = hello(), firstConnection = UUID(), second = UUID(), secondConnection = UUID()
        let adaptive = CaptureNodeHello(nodeID: second, displayName: "Adaptive", capabilities: [.video, .timeSync],
                                        supportsAdaptiveVideo: true)
        policy.budget = .init(bandwidthMbps: 60, sampledAt: 100, loadsByConnection: [:])
        XCTAssertEqual(policy.admit(first, connectionID: firstConnection, now: 100), .accepted)
        XCTAssertEqual(policy.admit(adaptive, connectionID: secondConnection, now: 100), .accepted)
        XCTAssertEqual(policy.initialVideoQuality(for: second, connectionID: secondConnection), .reduced)
        let third = CaptureNodeHello(nodeID: UUID(), displayName: "Another video", capabilities: [.video],
                                     supportsAdaptiveVideo: true)
        XCTAssertEqual(policy.admit(third, connectionID: UUID(), now: 100), .rejected(.bandwidthBudget))
        XCTAssertEqual(policy.admit(hello(video: false), connectionID: UUID(), now: 100), .accepted)

        // After the budget sample expires, the old measured/low-tier estimate cannot create headroom.
        XCTAssertEqual(policy.admit(third, connectionID: UUID(), now: 2_000_000_101), .rejected(.bandwidthBudget))
    }

    func testAdmissionUsesMeasuredDecodeAndBacklogButPreservesVideoReconnect() {
        var policy = NodeAdmissionPolicy()
        let existing = hello(), connection = UUID()
        XCTAssertEqual(policy.admit(existing, connectionID: connection), .accepted)
        let candidate = CaptureNodeHello(nodeID: UUID(), displayName: "Adaptive", capabilities: [.video],
                                         supportsAdaptiveVideo: true)
        policy.budget = .init(bandwidthMbps: 80, sampledAt: 10, loadsByConnection: [
            connection: .init(megabitsPerSecond: 10, decodedFramesPerSecond: 60,
                              decodeMillisecondsPerSecond: 760, transportDelayMilliseconds: 20)
        ])
        XCTAssertEqual(policy.admit(candidate, connectionID: UUID(), now: 10), .rejected(.decoderBudget))
        policy.budget = .init(bandwidthMbps: 80, sampledAt: 10, loadsByConnection: [
            connection: .init(megabitsPerSecond: 10, decodedFramesPerSecond: 60,
                              decodeMillisecondsPerSecond: 100, transportDelayMilliseconds: 121)
        ])
        XCTAssertEqual(policy.admit(candidate, connectionID: UUID(), now: 10), .rejected(.transportBacklog))
        policy.budget = .init(bandwidthMbps: 80, sampledAt: 10, loadsByConnection: [
            connection: .init(megabitsPerSecond: 10, decodedFramesPerSecond: 60,
                              decodeMillisecondsPerSecond: 725, transportDelayMilliseconds: 50)
        ])
        let admitted = UUID()
        XCTAssertEqual(policy.admit(candidate, connectionID: admitted, now: 10), .accepted)
        XCTAssertEqual(policy.initialVideoQuality(for: candidate.nodeID, connectionID: admitted), .minimum)
        let replacement = UUID()
        XCTAssertEqual(policy.admit(existing, connectionID: replacement, now: 10), .accepted)
        policy.remove(connectionID: connection)
        XCTAssertEqual(policy.admit(existing, connectionID: replacement, now: 10), .duplicate)
    }

    func testTrackingTelemetryRequiresCurrentConnectionAndDeclaredCapability() {
        var policy = NodeAdmissionPolicy()
        let node = UUID(), first = UUID(), replacement = UUID()
        let event: CaptureTelemetryPayload = .diagnostic(.init(sequence: 1, captureTimeNanoseconds: 1,
            quality: .lost, reason: .disconnected, referenceSpaceRevision: 0))
        XCTAssertEqual(policy.admit(.init(nodeID: node, displayName: "Video", capabilities: [.video]), connectionID: first), .accepted)
        XCTAssertFalse(policy.permits(event, nodeID: node, connectionID: first))
        XCTAssertEqual(policy.admit(.init(nodeID: node, displayName: "Tracker", capabilities: [.pose]), connectionID: replacement), .accepted)
        XCTAssertFalse(policy.permits(event, nodeID: node, connectionID: first))
        XCTAssertTrue(policy.permits(event, nodeID: node, connectionID: replacement))
    }

    func testVideoBudgetPreservesTrackingSlotsAndRejectsWithoutConsumingCapacity() {
        var policy = NodeAdmissionPolicy(limits: .init(nodes: 3, videoStreams: 1))
        let video = UUID()
        XCTAssertEqual(policy.admit(hello(), connectionID: video), .accepted)
        XCTAssertEqual(policy.admit(hello(), connectionID: UUID()), .rejected(.videoLimit))
        XCTAssertEqual(policy.admit(hello(video: false), connectionID: UUID()), .accepted)
        XCTAssertEqual(policy.admit(hello(video: false), connectionID: UUID()), .accepted)
        XCTAssertEqual(policy.admit(hello(video: false), connectionID: UUID()), .rejected(.nodeLimit))
        policy.remove(connectionID: video)
        XCTAssertEqual(policy.admit(hello(), connectionID: UUID()), .accepted)
    }

    func testReconnectAtCapacityAndDelayedOldDisconnectDoNotReleaseNewReservation() {
        var policy = NodeAdmissionPolicy(limits: .init(nodes: 1, videoStreams: 1))
        let node = hello(), old = UUID(), replacement = UUID()
        XCTAssertEqual(policy.admit(node, connectionID: old), .accepted)
        XCTAssertEqual(policy.admit(node, connectionID: replacement), .accepted)
        policy.remove(connectionID: old)
        XCTAssertEqual(policy.admit(hello(), connectionID: UUID()), .rejected(.nodeLimit))
        policy.remove(connectionID: replacement)
        XCTAssertEqual(policy.admit(hello(), connectionID: UUID()), .accepted)
    }

    func testDuplicateHelloDoesNotResetSessionAndIdentityCannotChange() {
        var policy = NodeAdmissionPolicy()
        let node = hello(), connection = UUID()
        XCTAssertEqual(policy.admit(node, connectionID: connection), .accepted)
        XCTAssertEqual(policy.admit(node, connectionID: connection), .duplicate)
        XCTAssertEqual(policy.admit(hello(), connectionID: connection), .rejected(.identityChanged))
        XCTAssertEqual(policy.admit(hello(node.nodeID, video: false), connectionID: connection), .rejected(.capabilitiesChanged))
        XCTAssertEqual(policy.admit(node, connectionID: connection), .duplicate)
    }

    func testFailedUpgradePreservesExistingReservationAndResetReleasesAll() {
        var policy = NodeAdmissionPolicy(limits: .init(nodes: 2, videoStreams: 1))
        let tracker = hello(video: false), connection = UUID()
        XCTAssertEqual(policy.admit(tracker, connectionID: connection), .accepted)
        XCTAssertEqual(policy.admit(hello(), connectionID: UUID()), .accepted)
        XCTAssertEqual(policy.admit(hello(tracker.nodeID), connectionID: UUID()), .rejected(.videoLimit))
        XCTAssertEqual(policy.admit(tracker, connectionID: connection), .duplicate)
        policy.reset()
        XCTAssertEqual(policy.admit(hello(tracker.nodeID), connectionID: UUID()), .accepted)
    }
}
