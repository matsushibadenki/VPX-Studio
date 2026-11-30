import Foundation
import VPXCaptureProtocol

/// Reserves authenticated stream slots and, when enabled, estimated workload headroom.
/// Accessed only on the Host networking queue.
struct NodeAdmissionPolicy {
    struct Limits: Codable, Equatable, Sendable {
        var nodes: Int
        var videoStreams: Int
        static let standard = Limits(nodes: 4, videoStreams: 4)
    }
    struct Budget: Sendable {
        let bandwidthMbps: Double
        let sampledAt: UInt64
        let loadsByConnection: [UUID: NodeVideoLoad]
        var provisionalQualityByConnection: [UUID: CaptureVideoQuality] = [:]
    }

    // An unmeasured connection may start at the standard iPhone profile.
    private static let decodeBudgetMillisecondsPerSecond = 800.0
    private static let maximumTransportDelayMilliseconds = 120.0

    enum Rejection: String, Codable, Sendable {
        case nodeLimit, videoLimit, bandwidthBudget, decoderBudget, transportBacklog, identityChanged, capabilitiesChanged
    }
    enum Decision: Equatable {
        case accepted, duplicate, rejected(Rejection)
    }
    private struct Reservation {
        let nodeID: UUID
        let connectionID: UUID
        let capabilities: Set<CaptureNodeCapability>
        let adaptiveVideo: Bool
        let initialQuality: CaptureVideoQuality
    }
    let limits: Limits
    var budget: Budget?
    private var reservations: [UUID: Reservation] = [:]

    init(limits: Limits = .standard) {
        precondition(limits.nodes > 0 && limits.videoStreams >= 0 && limits.videoStreams <= limits.nodes)
        self.limits = limits
    }

    mutating func admit(_ hello: CaptureNodeHello, connectionID: UUID,
                        now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Decision {
        if let current = reservations.values.first(where: { $0.connectionID == connectionID }) {
            guard current.nodeID == hello.nodeID else { return .rejected(.identityChanged) }
            guard current.capabilities == hello.capabilities, current.adaptiveVideo == (hello.supportsAdaptiveVideo == true) else { return .rejected(.capabilitiesChanged) }
            return .duplicate
        }
        let others = reservations.values.filter { $0.nodeID != hello.nodeID }
        guard others.count < limits.nodes else { return .rejected(.nodeLimit) }
        if hello.capabilities.contains(.video),
           others.filter({ $0.capabilities.contains(.video) }).count >= limits.videoStreams {
            return .rejected(.videoLimit)
        }
        var initialQuality = CaptureVideoQuality.standard
        if hello.capabilities.contains(.video), let budget {
            if let previous = reservations[hello.nodeID], previous.capabilities.contains(.video) {
                // Preserve continuity without counting the old stream twice.
                if hello.supportsAdaptiveVideo == true { initialQuality = previous.initialQuality }
            } else {
                let candidates: [CaptureVideoQuality] = hello.supportsAdaptiveVideo == true ? [.standard, .reduced, .minimum] : [.standard]
                switch fitVideo(candidates, budget: budget, others: others, now: now) {
                case .accepted(let quality): initialQuality = quality
                case .rejected(let reason): return .rejected(reason)
                }
            }
        }
        reservations[hello.nodeID] = Reservation(nodeID: hello.nodeID, connectionID: connectionID, capabilities: hello.capabilities,
            adaptiveVideo: hello.supportsAdaptiveVideo == true, initialQuality: initialQuality)
        return .accepted
    }

    func initialVideoQuality(for nodeID: UUID, connectionID: UUID) -> CaptureVideoQuality? {
        guard let reservation = reservations[nodeID], reservation.connectionID == connectionID,
              reservation.capabilities.contains(.video), reservation.adaptiveVideo else { return nil }
        return reservation.initialQuality
    }

    private enum VideoFit {
        case accepted(CaptureVideoQuality)
        case rejected(Rejection)
    }

    private func fitVideo(_ candidates: [CaptureVideoQuality], budget: Budget, others: [Reservation], now: UInt64) -> VideoFit {
        let fresh = now >= budget.sampledAt && now - budget.sampledAt <= 2_000_000_000
        var bandwidth = 0.0
        var decode = 0.0
        var delay = 0.0
        for reservation in others where reservation.capabilities.contains(.video) {
            let measured = fresh ? budget.loadsByConnection[reservation.connectionID] : nil
            let quality = fresh ? budget.provisionalQualityByConnection[reservation.connectionID] ?? reservation.initialQuality : .standard
            bandwidth += measured?.megabitsPerSecond ?? bandwidthEstimate(quality)
            decode += measured?.decodeMillisecondsPerSecond ?? decodeEstimate(quality)
            delay = max(delay, measured?.transportDelayMilliseconds ?? 0)
        }
        if delay > Self.maximumTransportDelayMilliseconds { return .rejected(.transportBacklog) }
        let bandwidthFits = candidates.filter { bandwidth + bandwidthEstimate($0) <= budget.bandwidthMbps }
        guard !bandwidthFits.isEmpty else { return .rejected(.bandwidthBudget) }
        guard let quality = bandwidthFits.first(where: { decode + decodeEstimate($0) <= Self.decodeBudgetMillisecondsPerSecond }) else {
            return .rejected(.decoderBudget)
        }
        return .accepted(quality)
    }

    private func bandwidthEstimate(_ quality: CaptureVideoQuality) -> Double {
        Double(quality.bitRate(for: .uhd60HEVC)) / 1_000_000
    }

    private func decodeEstimate(_ quality: CaptureVideoQuality) -> Double {
        switch quality {
        case .standard: 200
        case .reduced: 100
        case .minimum: 50
        }
    }

    func permits(_ payload: CaptureTelemetryPayload, nodeID: UUID, connectionID: UUID) -> Bool {
        guard let current = reservations[nodeID], current.connectionID == connectionID else { return false }
        switch payload {
        case .nodeStatus: return true
        case .motion: return current.capabilities.contains(.imu)
        case .pose, .diagnostic: return current.capabilities.contains(.pose)
        }
    }

    mutating func remove(connectionID: UUID) {
        reservations = reservations.filter { $0.value.connectionID != connectionID }
    }
    mutating func reset() { reservations.removeAll() }
}

struct NodeAdmissionEvent: Codable, Identifiable {
    var id = UUID()
    let nodeID: UUID
    let name: String
    let reason: NodeAdmissionPolicy.Rejection
    let occurredAt: Date
}
