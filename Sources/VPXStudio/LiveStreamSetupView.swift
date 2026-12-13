import SwiftUI

struct LiveStreamSetupView: View {
    @Bindable var studio: StudioModel
    @Bindable var localization: LocalizationStore
    @Environment(\.dismiss) private var dismiss
    @State private var server = ""
    @State private var streamKey = ""

    var body: some View {
        let destination = LiveStreamDestination(server: server, streamKey: streamKey)
        let ffmpegAvailable = RTMPPublisher.executable != nil
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(localization.text(.liveStream), systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline)
                Spacer()
                Text("720p30 · H.264 / AAC").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            TextField(localization.text(.liveStreamServer), text: $server, prompt: Text("rtmps://host/application"))
            SecureField(localization.text(.liveStreamKey), text: $streamKey)
            if !ffmpegAvailable {
                Label(localization.text(.liveStreamTransportUnavailable), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else if studio.mode != .live {
                Label(localization.text(.liveStreamRequiresLive), systemImage: "info.circle")
            } else if let blocker = studio.preflight?.reason {
                Label(localization.text(blocker), systemImage: "exclamationmark.triangle")
            } else if destination?.usesTLS == false {
                Label(localization.text(.liveStreamPlainRTMP), systemImage: "lock.open")
                    .foregroundStyle(.orange)
            } else if destination == nil && !server.isEmpty && !streamKey.isEmpty {
                Label(localization.text(.liveStreamInvalidDestination), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(localization.text(.close)) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(localization.text(.startLiveStream)) {
                    guard let destination else { return }
                    studio.startLiveStream(destination)
                    streamKey = ""
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(destination == nil || !studio.canStartLiveStream || !ffmpegAvailable)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

extension LiveStreamFailure {
    var localizationKey: LocalizationKey {
        switch self {
        case .transportUnavailable: .liveStreamTransportUnavailable
        case .transportFailed: .liveStreamTransportFailed
        case .stalled: .liveStreamStalled
        case .encoderFailed: .liveStreamEncoderFailed
        case .microphoneUnavailable: .liveStreamMicrophoneUnavailable
        case .preflightFailed: .preflightInterrupted
        case .microphoneDenied: .liveStreamMicrophoneDenied
        }
    }
}
