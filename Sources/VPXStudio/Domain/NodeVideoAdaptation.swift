import Foundation
import VPXCaptureProtocol

struct NodeVideoLoad: Codable, Equatable, Sendable {
    let megabitsPerSecond: Double
    let decodedFramesPerSecond: Double
    let decodeMillisecondsPerSecond: Double
    let transportDelayMilliseconds: Double?
}

/// Observed HEVC payload, decode work and frame transport delay over a bounded window.
struct NodeVideoLoadMeter {
    private var startedAt: UInt64?
    private var bytes = 0
    private var frames = 0
    private var decodeMilliseconds = 0.0
    private var transportPeak: Double?
    private var last: NodeVideoLoad?

    mutating func observeVideo(bytes: Int, now: UInt64, transportMilliseconds: Double? = nil) {
        if startedAt == nil { startedAt = now }
        self.bytes += bytes
        if let transportMilliseconds { transportPeak = max(transportPeak ?? 0, transportMilliseconds) }
    }

    mutating func observeDecode(milliseconds: Double?) {
        frames += 1
        decodeMilliseconds += milliseconds ?? 0
    }

    mutating func sample(now: UInt64) -> NodeVideoLoad? {
        guard let startedAt, now >= startedAt else { return nil }
        let elapsed = Double(now - startedAt) / 1e9
        guard elapsed >= 1 else { return last }
        last = bytes == 0 && frames == 0 ? nil : NodeVideoLoad(
            megabitsPerSecond: Double(bytes) * 8 / (1e6 * elapsed),
            decodedFramesPerSecond: Double(frames) / elapsed,
            decodeMillisecondsPerSecond: decodeMilliseconds / elapsed,
            transportDelayMilliseconds: transportPeak)
        self.startedAt = now
        bytes = 0
        frames = 0
        decodeMilliseconds = 0
        transportPeak = nil
        return last
    }
}

struct NodeVideoQualityControl: Codable {
    private(set) var quality: CaptureVideoQuality = .standard
    private(set) var requested: CaptureVideoQuality?
    private(set) var unavailable = false
    private(set) var isUncertain = false
    private(set) var acknowledgedAt: UInt64?
    private var commandID: UUID?
    private var deadline: UInt64?

    init(initialQuality: CaptureVideoQuality = .standard) { quality = initialQuality }

    mutating func request(_ quality: CaptureVideoQuality, now: UInt64) -> CaptureNodeControlCommand? {
        if unavailable || requested != nil || self.quality == quality { return nil }
        let command = CaptureNodeControlCommand(action: .setVideoProfile, videoQuality: quality)
        requested = quality
        commandID = command.commandID
        deadline = now + 3_000_000_000
        return command
    }

    mutating func complete(_ result: CaptureMediaControlResult, now: UInt64) -> Bool {
        expire(now: now)
        guard let commandID, let requested, result.commandID == commandID, result.videoQuality == requested else { return false }
        if result.accepted == true {
            quality = requested
            acknowledgedAt = now
            clearRequest()
        } else {
            fail()
        }
        return true
    }

    mutating func expire(now: UInt64) {
        if let deadline, now >= deadline { fail(uncertain: true) }
    }

    mutating func fail(uncertain: Bool = false) {
        unavailable = true
        isUncertain = uncertain
        clearRequest()
    }

    private mutating func clearRequest() {
        requested = nil
        commandID = nil
        deadline = nil
    }
}

/// Closed-loop policy. Received throughput is a workload measurement; delay
/// adds congestion feedback when delivered throughput is limited by the link.
struct NodeVideoAdaptation {
    struct Node {
        let id: UUID
        let priority: Int
        let load: NodeVideoLoad?
        let quality: CaptureVideoQuality
        let supportsQuality: Bool
        let automaticallyPaused: Bool
        let canChange: Bool
        let canPause: Bool
    }

    enum Action: Equatable {
        case quality(UUID, CaptureVideoQuality)
        case pause(UUID)
        case resume(UUID)
    }

    private var lastSample: UInt64?
    private var lastAction: UInt64?
    private var overloaded = 0
    private var healthy = 0

    mutating func evaluate(now: UInt64, enabled: Bool, budgetMbps: Double, nodes: [Node]) -> Action? {
        if let lastSample, now >= lastSample, now - lastSample < 1_000_000_000 { return nil }
        lastSample = now
        let ordered = nodes.sorted {
            $0.priority == $1.priority ? $0.id.uuidString < $1.id.uuidString : $0.priority < $1.priority
        }
        if !enabled {
            overloaded = 0
            healthy = 0
            return restoration(in: ordered.reversed())
        }
        let loads = nodes.compactMap(\.load)
        guard !loads.isEmpty else { overloaded = 0; healthy = 0; return nil }
        let bandwidth = loads.reduce(0) { $0 + $1.megabitsPerSecond }
        let decode = loads.reduce(0) { $0 + $1.decodeMillisecondsPerSecond }
        let transport = loads.compactMap(\.transportDelayMilliseconds).max() ?? 0
        if bandwidth > budgetMbps || decode > 800 || transport > 120 {
            overloaded = min(3, overloaded + 1)
            healthy = 0
        } else if bandwidth < budgetMbps * 0.55 && decode < 440 && transport < 60 {
            healthy = min(10, healthy + 1)
            overloaded = 0
        } else {
            overloaded = 0
            healthy = 0
        }
        if let lastAction, now >= lastAction, now - lastAction < 4_000_000_000 { return nil }
        let action: Action?
        if overloaded >= 3 {
            action = ordered.lazy.compactMap { node -> Action? in
                guard node.canChange, !node.automaticallyPaused, node.load != nil else { return nil }
                if node.supportsQuality {
                    if node.quality == .standard { return .quality(node.id, .reduced) }
                    if node.quality == .reduced { return .quality(node.id, .minimum) }
                }
                return node.canPause ? .pause(node.id) : nil
            }.first
        } else if healthy >= 10 {
            action = restoration(in: ordered.reversed(), bandwidth: bandwidth, budget: budgetMbps)
        } else {
            action = nil
        }
        if action != nil {
            lastAction = now
            overloaded = 0
            healthy = 0
        }
        return action
    }

    private func restoration(in nodes: ReversedCollection<[Node]>, bandwidth: Double = 0, budget: Double? = nil) -> Action? {
        for node in nodes where node.canChange {
            let next: CaptureVideoQuality
            if node.automaticallyPaused {
                next = node.quality
            } else {
                guard node.supportsQuality, node.quality != .standard else { continue }
                next = node.quality == .minimum ? .reduced : .standard
            }
            let proposed = bandwidth - (node.load?.megabitsPerSecond ?? 0) + Double(next.bitRate(for: .uhd60HEVC)) / 1_000_000
            if let budget, proposed > budget { continue }
            return node.automaticallyPaused ? .resume(node.id) : .quality(node.id, next)
        }
        return nil
    }
}
