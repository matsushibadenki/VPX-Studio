import AVKit
import SwiftUI

struct TakeRecompositionPlayer: View {
    let directory: URL
    let manifest: TakeManifest
    let localization: LocalizationStore
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var temporaryMovie: URL?
    @State private var error: String?
    @State private var progress: Double?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label(localization.text(.takePlayFullRecomposition), systemImage: "play.rectangle")
                Spacer()
                Button(localization.text(.close)) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let player {
                VideoPlayer(player: player)
            } else if let error {
                Label(localization.text(.takeRecompositionFailed), systemImage: "exclamationmark.triangle")
                    .help(error)
            } else {
                ProgressView(localization.text(.takePreparingPlayback), value: progress)
                    .accessibilityValue(progress.map { $0.formatted(.percent) } ?? "")
            }
        }
        .padding(16)
        .frame(minWidth: 480, idealWidth: 680, minHeight: 300, idealHeight: 420)
        .task { await prepare() }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            if let temporaryMovie { try? FileManager.default.removeItem(at: temporaryMovie) }
            temporaryMovie = nil
        }
    }

    @MainActor private func prepare() async {
        let movie = FileManager.default.temporaryDirectory
            .appendingPathComponent("VPX-Review-\(UUID().uuidString).mov")
        do {
            try await TakeReviewService().exportRecomposition(directory: directory, manifest: manifest, to: movie,
                format: .playback) { count, total in
                    Task { @MainActor in progress = Double(count) / Double(total) }
                }
            try Task.checkCancellation()
            let item = AVPlayerItem(url: movie)
            let prepared = AVPlayer(playerItem: item)
            temporaryMovie = movie
            player = prepared
            prepared.play()
        } catch {
            try? FileManager.default.removeItem(at: movie)
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
