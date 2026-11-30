import XCTest
import Network
import VPXCaptureProtocol
@testable import VPXStudio

private final class MediaNetworkState: @unchecked Sendable {
    // All fields accessed on the same networking queue.
    var port: NWEndpoint.Port?
    weak var channel: CaptureSecureChannel?
    var connections: [UUID: UUID] = [:]
}

final class NodeMediaControlNetworkTests: XCTestCase {
    @MainActor func testTwoNodesAuthenticateWithOnePairingSession() async throws {
        let queue = DispatchQueue(label: "vpx.test.multi-node-pairing")
        let state = MediaNetworkState()
        let credential = try CapturePairingCredential.create()
        let scanned = try CapturePairingCredential(qrPayload: credential.qrPayload)
        XCTAssertEqual(scanned.verificationCode, credential.verificationCode)
        let ready = expectation(description: "Host ready")
        let admitted = expectation(description: "Both nodes admitted")
        admitted.expectedFulfillmentCount = 2
        let nodeIDs = [UUID(), UUID()]
        let host = CaptureNodeBonjourHost(credential: credential, queue: queue)
        host.onReady = { port in state.port = port; ready.fulfill() }
        host.onHello = { hello, channel, _ in
            XCTAssertTrue(nodeIDs.contains(hello.nodeID))
            state.connections[hello.nodeID] = channel.connectionID
            admitted.fulfill()
        }
        try host.start(port: .any)
        defer { host.stop() }
        await fulfillment(of: [ready], timeout: 5)
        let port = try queue.sync { try XCTUnwrap(state.port) }
        let clients = nodeIDs.map { id in
            let client = CaptureSecureChannel(host: "127.0.0.1", port: port, credential: scanned)
            client.onStateChanged = { [weak client] status in
                guard status == .ready else { return }
                do {
                    try client?.sendControl(CaptureMessageEnvelope(kind: .hello,
                        payload: CaptureNodeHello(nodeID: id, displayName: "Loopback", capabilities: [.video, .timeSync])))
                } catch { XCTFail(error.localizedDescription) }
            }
            client.start(on: queue)
            return client
        }
        defer { clients.forEach { $0.cancel() } }
        await fulfillment(of: [admitted], timeout: 5)
        let connections = queue.sync { state.connections }
        XCTAssertEqual(Set(connections.keys), Set(nodeIDs))
        XCTAssertEqual(Set(connections.values).count, 2)
    }

    @MainActor func testReliablePauseClockAndResumeRoundTrip() async throws {
        let queue = DispatchQueue(label: "vpx.test.media-control")
        let state = MediaNetworkState()
        let credential = try CapturePairingCredential.create()
        let ready = expectation(description: "Host ready")
        let paused = expectation(description: "Pause acknowledged")
        let clock = expectation(description: "Clock continues during pause")
        let resumed = expectation(description: "Resume acknowledged")
        let qualityAcknowledged = expectation(description: "Quality acknowledged independently")
        let pause = CaptureNodeControlCommand(action: .suspendMedia)
        let resume = CaptureNodeControlCommand(action: .resumeMedia)
        let quality = CaptureNodeControlCommand(action: .setVideoProfile, videoQuality: .reduced)
        let nodeID = UUID()
        let host = CaptureNodeBonjourHost(credential: credential, queue: queue)
        host.onReady = { port in state.port = port; ready.fulfill() }
        host.onHello = { _, channel, _ in
            state.channel = channel
            channel.onClockReply = { [weak channel] reply in
                XCTAssertEqual(reply.hostSendNanoseconds, 100)
                clock.fulfill()
                do { try channel?.sendControl(CaptureMessageEnvelope(kind: .control, payload: resume)) }
                catch { XCTFail(error.localizedDescription) }
            }
            do { try channel.sendControl(CaptureMessageEnvelope(kind: .control, payload: pause)) }
            catch { XCTFail(error.localizedDescription) }
        }
        host.onMediaControlResult = { node, connection, result in
            XCTAssertEqual(node, nodeID); XCTAssertEqual(connection, state.channel?.connectionID)
            if result.commandID == pause.commandID {
                XCTAssertTrue(result.suspended); paused.fulfill()
                do { try state.channel?.sendClockProbe(.init(hostSendNanoseconds: 100)) }
                catch { XCTFail(error.localizedDescription) }
            } else if result.commandID == resume.commandID {
                XCTAssertFalse(result.suspended); resumed.fulfill()
                do { try state.channel?.sendControl(CaptureMessageEnvelope(kind: .control, payload: quality)) }
                catch { XCTFail(error.localizedDescription) }
            } else {
                XCTAssertEqual(result.commandID, quality.commandID)
                XCTAssertEqual(result.videoQuality, .reduced)
                XCTAssertEqual(result.accepted, true)
                qualityAcknowledged.fulfill()
            }
        }
        try host.start(port: .any)
        defer { host.stop() }
        await fulfillment(of: [ready], timeout: 5)
        let port = try queue.sync { try XCTUnwrap(state.port) }
        let client = CaptureSecureChannel(host: "127.0.0.1", port: port, credential: credential)
        defer { client.cancel() }
        let gate = CaptureMediaTransmissionGate()
        client.onStateChanged = { [weak client] status in
            if status == .ready {
                do { try client?.sendControl(CaptureMessageEnvelope(kind: .hello,
                    payload: CaptureNodeHello(nodeID: nodeID, displayName: "Test", capabilities: [.video, .timeSync]))) }
                catch { XCTFail(error.localizedDescription) }
            }
        }
        client.onControlPacket = { [weak client] envelope in
            guard envelope.kind == .control else { return }
            do {
                let command = try envelope.decodePayload(CaptureNodeControlCommand.self)
                if command.action == .setVideoProfile, let videoQuality = command.videoQuality {
                    let result = CaptureMediaControlResult(commandID: command.commandID, suspended: false,
                        videoQuality: videoQuality, accepted: true)
                    try client?.sendControl(CaptureMessageEnvelope(kind: .mediaControlResult, payload: result))
                    return
                }
                try gate.apply(command) { result in
                    try client?.sendControl(CaptureMessageEnvelope(kind: .mediaControlResult, payload: result))
                }
            } catch { XCTFail(error.localizedDescription) }
        }
        client.onClockProbe = { [weak client] probe in
            do { try client?.sendClockReply(.init(hostSendNanoseconds: probe.hostSendNanoseconds,
                nodeReceiveNanoseconds: 200, nodeSendNanoseconds: 201)) }
            catch { XCTFail(error.localizedDescription) }
        }
        client.start(on: queue)
        await fulfillment(of: [paused, clock, resumed, qualityAcknowledged], timeout: 5, enforceOrder: true)
    }
}
