import SwiftUI

struct TakeFrameComparisonView: View {
    struct Selection: Identifiable {
        let directory: URL
        let manifest: TakeManifest
        let row: TakeAuxiliaryTracks.Row

        var id: Int { row.frameIndex }
    }

    let selection: Selection
    let localization: LocalizationStore
    @Environment(\.dismiss) private var dismiss
    @State private var comparison: TakeFrameComparison?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label(localization.text(.keyComparison), systemImage: "square.grid.2x2")
                Text("#\(selection.row.frameIndex + 1)").monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel("\(localization.text(.takeIndexedFrame)) \(selection.row.frameIndex + 1)")
                Spacer()
                Button(localization.text(.close)) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let comparison {
                Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        tile(comparison.input, label: .videoPass)
                        tile(comparison.cleanPlate, label: .cleanPlateAsset, status: comparison.cleanPlateState)
                    }
                    GridRow {
                        tile(comparison.matte, label: .mattePass)
                        tile(comparison.composite, label: .takeRecordedComposite)
                    }
                }
            } else if let error {
                ContentUnavailableView(localization.text(.keyComparisonFailed),
                    systemImage: "exclamationmark.triangle")
                    .help(error)
            } else {
                ProgressView(localization.text(.takePreparingPlayback))
            }
        }
        .padding(16)
        .frame(minWidth: 420, idealWidth: 680, minHeight: 300)
        .task {
            do {
                comparison = try await TakeReviewService().compareFrame(directory: selection.directory,
                    manifest: selection.manifest, frameIndex: selection.row.frameIndex)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func tile(_ image: CGImage?, label: LocalizationKey, status: CleanPlate.State? = nil) -> some View {
        let aspect = comparison.map { CGFloat($0.composite.width) / CGFloat($0.composite.height) } ?? 16 / 9
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(.black).overlay {
                if image == nil {
                    Label(localization.text(.takeMissing), systemImage: "photo")
                        .foregroundStyle(.white).padding(8)
                }
            }
            if let image {
                Image(decorative: image, scale: 1).resizable()
                    .aspectRatio(aspect, contentMode: .fit)
                    .accessibilityLabel(localization.text(label))
            }
            HStack(spacing: 4) {
                Text(localization.text(label))
                if let status {
                    Image(systemName: status == .matched ? "checkmark.circle" : "exclamationmark.circle")
                        .help(localization.text(status.localizationKey))
                        .accessibilityLabel(localization.text(status.localizationKey))
                }
            }
            .font(.caption).foregroundStyle(.white)
            .padding(6).background(.black.opacity(0.7), in: .rect(cornerRadius: 5))
            .padding(6)
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 6))
    }
}
