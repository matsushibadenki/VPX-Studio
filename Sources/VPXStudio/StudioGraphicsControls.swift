import SwiftUI
import AppKit

struct StudioGraphicsControls: View {
    @Bindable var studio: StudioModel
    @Bindable var localization: LocalizationStore
    let close: () -> Void
    @State private var previewMetrics = RealtimeMetricsStore()
    @State private var selectedID: UUID?

    var body: some View {
        let preview = studio.graphicBuses.preview
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(localization.text(.studioGraphics), systemImage: "square.3.layers.3d").font(.headline)
                Spacer()
                if studio.loadingGraphic != nil { ProgressView().controlSize(.small) }
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(localization.text(.close))
                    .accessibilityLabel(localization.text(.close))
            }
            Label(localization.text(.graphicsPreview), systemImage: "rectangle.inset.filled")
                .font(.subheadline.weight(.semibold))
            MetalPreviewView(latestVideoFrame: studio.realtimeCore.latestVideoFrame, metrics: previewMetrics,
                chromaKeyEnabled: studio.chromaKeyEnabled, chromaGreenThreshold: studio.chromaGreenThreshold,
                chromaGreenSoftness: studio.chromaGreenSoftness, focalLengthMillimeters: studio.focalLengthMillimeters,
                radialDistortionK1: studio.radialDistortionK1, renderSettings: studio.graphicsPreviewSettings,
                recordsComposite: false, frameRateLimit: 30, didPresentGraphics: { revision in
                    Task { @MainActor in studio.notePresentedGraphics(revision) }
                })
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(height: 171)
                .clipShape(.rect(cornerRadius: 8))
            HStack {
                Label(localization.text(studio.graphicBuses.hasChanges ? .graphicsDraft : .graphicsProgramCurrent),
                    systemImage: studio.graphicBuses.hasChanges ? "circle.dotted" : "checkmark.circle")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 8)
                Button(localization.text(.graphicsTake), systemImage: "arrow.right.to.line") { studio.takeGraphics() }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .disabled(!studio.canTakeGraphics)
                    .help(localization.text(studio.recordingGraphicsLocked || studio.isPreparingRecording
                        ? .graphicsTakeLocked : .graphicsTakeHelp))
            }
            HStack {
                Button(localization.text(.graphicTitle), systemImage: "plus") { chooseGraphic(.title) }
                    .disabled(!studio.canEditGraphics || preview.titles.count >= StudioGraphicStack.maximumTitles)
                Spacer(minLength: 0)
                Button(localization.text(.graphicBackground), systemImage: "photo") {
                    chooseGraphic(.background, replacing: preview.background?.id)
                }
                .disabled(!studio.canEditGraphics)
            }
            ForEach(preview.titles.reversed()) { layer in layerRow(layer, slot: .title) }
            Divider()
            Label(localization.text(.takeCamera), systemImage: "video").foregroundStyle(.secondary)
            Label(localization.text(.scenePass), systemImage: "cube.transparent").foregroundStyle(.secondary)
            if let background = preview.background { layerRow(background, slot: .background) }
            if let selectedID, let layer = preview[selectedID] {
                Divider()
                if layer.id != preview.background?.id {
                    slider(.graphicHorizontal, icon: "arrow.left.and.right", layer: layer, component: 0, range: 0...1)
                    slider(.graphicVertical, icon: "arrow.up.and.down", layer: layer, component: 1, range: 0...1)
                    slider(.graphicSize, icon: "arrow.up.left.and.arrow.down.right", layer: layer, component: 2, range: 0.05...1)
                }
                slider(.graphicOpacity, icon: "circle.lefthalf.filled", layer: layer, component: 3, range: 0...1)
            }
        }
        .padding(16)
        .alert(localization.text(.assetImportFailed), isPresented: Binding(
            get: { studio.graphicImportErrorKey != nil }, set: { if !$0 { studio.graphicImportErrorKey = nil } }
        )) {
            Button(localization.text(.close)) { studio.graphicImportErrorKey = nil }
        } message: {
            Text(localization.text(studio.graphicImportErrorKey ?? .assetImportFailed))
        }
    }

    private func layerRow(_ layer: StudioGraphicLayer, slot: StudioGraphicSlot) -> some View {
        let titles = studio.graphicBuses.preview.titles
        return HStack(spacing: 5) {
            iconButton(layer.visible ? "eye" : "eye.slash", layer.visible ? .hideGraphic : .showGraphic) {
                studio.editGraphic(layer.id) { $0.visible.toggle() }
            }
            Button { selectedID = layer.id } label: {
                Text(layer.image.name).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(selectedID == layer.id ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selectedID == layer.id ? .isSelected : [])
            .help(layer.image.name)
            Spacer(minLength: 0)
            if slot == .title {
                iconButton("chevron.up", .raiseGraphic) { studio.moveGraphic(layer.id, by: 1) }
                    .disabled(titles.last?.id == layer.id)
                iconButton("chevron.down", .lowerGraphic) { studio.moveGraphic(layer.id, by: -1) }
                    .disabled(titles.first?.id == layer.id)
            }
            iconButton("arrow.clockwise", .replaceGraphic) { chooseGraphic(slot, replacing: layer.id) }
            iconButton("xmark.circle", .removeGraphic) { studio.removeGraphic(layer.id) }
        }
    }

    private func iconButton(_ icon: String, _ title: LocalizationKey, action: @escaping () -> Void) -> some View {
        let label = localization.text(title)
        return Button(action: action) { Image(systemName: icon) }
            .buttonStyle(.borderless)
            .disabled(!studio.canEditGraphics)
            .accessibilityLabel(label)
            .help(label)
    }

    private func slider(_ title: LocalizationKey, icon: String, layer: StudioGraphicLayer, component: Int,
                        range: ClosedRange<Float>) -> some View {
        let label = localization.text(title)
        let value = Binding(get: { studio.graphicBuses.preview[layer.id]?.layout[component] ?? layer.layout[component] },
                            set: { value in studio.editGraphic(layer.id) { $0.layout[component] = value } })
        return Slider(value: value, in: range) { Image(systemName: icon) }
            .disabled(!studio.canEditGraphics)
            .accessibilityLabel(label)
            .help(label)
    }

    private func chooseGraphic(_ slot: StudioGraphicSlot, replacing id: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.title = localization.text(slot == .title ? .graphicTitle : .graphicBackground)
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = slot.contentTypes
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            if url.pathExtension.lowercased() == "svg", LumaPaintSVG.executable == nil {
                studio.graphicImportErrorKey = .graphicSVGHelperUnavailable
                return
            }
            Task {
                await studio.loadGraphic(from: url, into: slot, replacing: id)
                selectedID = id ?? (slot == .title ? studio.graphicBuses.preview.titles.last?.id : studio.graphicBuses.preview.background?.id)
            }
        }
    }
}
