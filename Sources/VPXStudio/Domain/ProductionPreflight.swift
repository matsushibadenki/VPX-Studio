import CoreMedia

/// The first actionable reason why the selected input cannot go to air.
struct ProductionIssue: Equatable {
    enum Destination { case sources, nodeMonitor, calibration, settings, diagnostics }
    let reason: LocalizationKey
    let destination: Destination

    init(_ reason: LocalizationKey, _ destination: Destination) {
        self.reason = reason
        self.destination = destination
    }

    static func video(_ frame: VideoFrame?, now: Double, profile: LiveQualityProfile,
                      encoding: SDRInputEncoding?) -> Self? {
        guard let frame else { return Self(.noInput, .sources) }
        guard VideoInputHealth.evaluate(ageSeconds: now - CMTimeGetSeconds(frame.hostReceiveTime),
            qualityLost: frame.quality == .lost, timeoutSeconds: profile.inputTimeoutSeconds,
            captureAgeSeconds: frame.telemetry.captured.map { now - $0 }) == .active else {
            return Self(.preflightStale, .sources)
        }
        if let encoding, encoding.resolved(for: frame.colorMetadata) == nil {
            return Self(.unknownInputColor, .settings)
        }
        return nil
    }

    static func tracking(clock: ClockFreshness, quality: StreamQuality, aligned: Bool) -> Self? {
        guard clock == .current else { return Self(.preflightClock, .nodeMonitor) }
        guard quality != .lost else { return Self(.preflightTracking, .nodeMonitor) }
        return aligned ? nil : Self(.preflightAlignment, .nodeMonitor)
    }

    static func preview(_ metrics: RealtimeMetricsSnapshot, sourceID: UUID, now: Double) -> Self? {
        guard metrics.previewSourceID == sourceID, let time = metrics.previewSubmittedAt,
              (0...0.5).contains(now - time) else { return Self(.preflightPreview, .diagnostics) }
        if metrics.gpuProtected { return Self(.gpuProtection, .diagnostics) }
        switch metrics.protection {
        case .normal: return nil
        case .unsupportedFormat, .inputLost: return Self(metrics.protection.localizationKey, .sources)
        case .unknownColor: return Self(.unknownInputColor, .settings)
        case .poseUnaligned, .trackingLost: return Self(metrics.protection.localizationKey, .nodeMonitor)
        case .gpuOverload: return Self(.gpuProtection, .diagnostics)
        }
    }
}
