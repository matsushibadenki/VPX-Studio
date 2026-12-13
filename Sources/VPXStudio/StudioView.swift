import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct StudioView: View {
    @Bindable var studio: StudioModel
    @Bindable var localization: LocalizationStore
    @Bindable var settings: AppSettings
    @State private var showsCaptureNodePairing = false
    @State private var showsLiveStreamSetup = false
    @State private var showsPreflight = false
    @State private var showsGraphics = false
    @State private var diagnosticsExportError: String?
    @State private var showsDiagnostics = false
    @State private var showsNodeMonitor = false
    @State private var showsTakeReview = false
    @State private var initialTakeDirectory: URL?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                ScrollView { sourcePanel }
                    .frame(width: 220)
                Divider()
                viewport
                Divider()
                ScrollView {
                    if showsGraphics {
                        StudioGraphicsControls(studio: studio, localization: localization) { showsGraphics = false }
                    } else {
                        inspector
                    }
                }
                .id(studio.mode)
                .frame(width: showsGraphics ? 336 : 294)
            }
            Divider()
            statusBar
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .alert(localization.text(.recordingFailed), isPresented: Binding(
            get: { studio.recordingError != nil }, set: { if !$0 { studio.recordingError = nil } }
        )) {
            Button(localization.text(.close)) { studio.recordingError = nil }
        } message: { Text(studio.recordingErrorKey.map { localization.text($0) } ?? studio.recordingError ?? "") }
        .onAppear { studio.startPreview() }
        .onDisappear { studio.stopPreview() }
        .sheet(isPresented: $showsLiveStreamSetup) {
            LiveStreamSetupView(studio: studio, localization: localization)
        }
        .sheet(isPresented: $showsDiagnostics) {
            DiagnosticsHistoryView(studio: studio, localization: localization)
        }
        .sheet(isPresented: $showsNodeMonitor) {
            NodeMonitorView(studio: studio, localization: localization)
        }
        .sheet(isPresented: $showsTakeReview) { TakeReviewView(studio: studio, localization: localization, initialDirectory: initialTakeDirectory) }
        .alert(localization.text(.diagnosticsExportFailed), isPresented: Binding(
            get: { diagnosticsExportError != nil },
            set: { if !$0 { diagnosticsExportError = nil } }
        )) {
            Button("OK") { diagnosticsExportError = nil }
        } message: {
            Text(diagnosticsExportError ?? "")
        }
        .alert(localization.text(.assetImportFailed), isPresented: Binding(
            get: { studio.assetImportError != nil },
            set: { if !$0 { studio.assetImportError = nil } }
        )) {
            Button("OK") { studio.assetImportError = nil }
        } message: { Text(studio.assetImportError ?? "") }
        .task {
            while !Task.isCancelled {
                studio.refreshMetrics()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Picker(localization.text(.mode), selection: Binding(
                get: { studio.mode },
                set: { requested in
                    guard !studio.modeLocked else { return }
                    studio.mode = requested
                    if studio.mode != requested { showsPreflight = true }
                    else { showsGraphics = false }
                }
            )) {
                ForEach(StudioMode.allCases.filter { $0 != .review }) { mode in
                    Text(localization.text(mode.localizationKey)).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(studio.modeLocked)
            .help(localization.text(studio.modeLocked ? .modeLocked : studio.preflight?.reason ?? .preflightReady))
            Button {
                initialTakeDirectory = studio.savedRecording
                showsTakeReview = true
            } label: {
                Label(localization.text(.review), systemImage: "film.stack")
            }
            .disabled(studio.modeLocked)
            .help(localization.text(.takeIntegrity))
            Spacer(minLength: 4)
            Button { showsPreflight.toggle() } label: {
                Image(systemName: studio.preflight == nil ? "checkmark.shield.fill" : "exclamationmark.shield")
                    .foregroundStyle(studio.preflight == nil ? Color.green : Color.orange)
            }
            .help(localization.text(studio.preflight?.reason ?? .preflightReady))
            .accessibilityLabel(localization.text(.preflight))
            .popover(isPresented: $showsPreflight) { preflightPanel }
            Button { showsNodeMonitor = true } label: { Image(systemName: "network") }
                .help(localization.text(.nodeMonitor))
                .accessibilityLabel(localization.text(.nodeMonitor))
            Button { showsDiagnostics = true } label: {
                Image(systemName: "waveform.path.ecg")
            }
            .help(localization.text(.diagnosticsHistory))
            .accessibilityLabel(localization.text(.diagnosticsHistory))
            Button {
                exportDiagnostics()
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .help(localization.text(.exportDiagnostics))
            .accessibilityLabel(localization.text(.exportDiagnostics))
            Menu {
                Picker(localization.text(.language), selection: $localization.selectedLanguageID) {
                    ForEach(localization.languages, id: \.id) { language in
                        Text(language.name).tag(language.id)
                    }
                }
                Divider()
                Picker(localization.text(.appearance), selection: $settings.appearance) {
                    Text(localization.text(.system)).tag(AppearanceOption.system)
                    Text(localization.text(.light)).tag(AppearanceOption.light)
                    Text(localization.text(.dark)).tag(AppearanceOption.dark)
                }
            } label: {
                Image(systemName: "globe")
                    .accessibilityLabel(localization.text(.language))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            liveStreamButton
            if studio.isRecording || studio.isPreparingRecording {
                Button(localization.text(.stop)) { studio.finishCameraRecording() }
                    .tint(.red)
            } else if studio.isFinalizingRecording {
                Label(localization.text(.finalizingTake), systemImage: "hourglass")
            } else {
                Menu {
                    Button(localization.text(.recordCamera)) { chooseRecordingDirectory(composite: false) }
                    Button(localization.text(.recordCamera10Bit)) { chooseRecordingDirectory(composite: false, preserve10Bit: true) }
                    Divider()
                    Text(localization.text(studio.usesProgram ? .graphicsProgram : .graphicsPreview))
                    Button(localization.text(.recordCompositeAudio)) { chooseRecordingDirectory(composite: true) }
                        .disabled(!studio.canStartCompositeRecording)
                    Button(localization.text(.recordComposite10Bit)) { chooseRecordingDirectory(composite: true, preserve10Bit: true) }
                        .disabled(!studio.canStartCompositeRecording)
                } label: {
                    Image(systemName: "record.circle")
                        .accessibilityLabel(localization.text(.record))
                }
                .fixedSize()
                .disabled(!studio.canStartCameraRecording)
                .help(localization.text(studio.preflight?.reason ?? .record))
            }
        }
        .padding(.bottom, 12)
    }

    private var preflightPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(localization.text(.preflight), systemImage: "checklist").font(.headline)
            if let issue = studio.preflight {
                Text(localization.text(issue.reason)).fixedSize(horizontal: false, vertical: true)
                switch issue.destination {
                case .nodeMonitor:
                    Button(localization.text(.nodeMonitor)) { showsPreflight = false; showsNodeMonitor = true }
                case .diagnostics:
                    Button(localization.text(.diagnosticsHistory)) { showsPreflight = false; showsDiagnostics = true }
                case .calibration, .settings, .sources:
                    let target: StudioMode = issue.destination == .calibration ? .calibrate : .build
                    Button(localization.text(target.localizationKey)) {
                        showsPreflight = false
                        studio.mode = target
                        showsGraphics = false
                    }
                    .disabled(studio.modeLocked)
                }
            } else {
                Label(localization.text(.preflightReady), systemImage: "checkmark.circle").foregroundStyle(.green)
            }
            if studio.graphicBuses.hasChanges {
                Divider()
                Button(localization.text(.graphicsDraft), systemImage: "square.3.layers.3d") {
                    showsPreflight = false
                    showsGraphics = true
                }
                .help(localization.text(.programDraftHelp))
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    private var liveStreamButton: some View {
        Group {
            if studio.isStreamingOrStarting {
                Button { studio.stopLiveStream() } label: {
                    Image(systemName: "stop.circle.fill").foregroundStyle(.red)
                }
                .help(localization.text(.stopLiveStream))
                .accessibilityLabel(localization.text(.stopLiveStream))
            } else {
                Button { showsLiveStreamSetup = true } label: { Image(systemName: "antenna.radiowaves.left.and.right") }
                    .help(localization.text(.liveStream))
                    .accessibilityLabel(localization.text(.liveStream))
            }
        }
    }

    private func chooseRecordingDirectory(composite: Bool, preserve10Bit: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = localization.text(composite ? (preserve10Bit ? .recordComposite10Bit : .recordCompositeAudio) : (preserve10Bit ? .recordCamera10Bit : .recordCamera))
        panel.begin { response in
            guard response == .OK, let directory = panel.url else { return }
            if composite { studio.startCompositeRecording(in: directory, preserve10Bit: preserve10Bit) }
            else { studio.startCameraRecording(in: directory, preserve10Bit: preserve10Bit) }
        }
    }

    private var sourcePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localization.text(.sources)).font(.headline)
            Button(localization.text(.loadScene), systemImage: "cube.transparent") { chooseAsset(isScene: true) }
                .disabled(isProduction)
            Text(studio.scene.name).font(.caption).lineLimit(1).help(studio.scene.name)
            Button(localization.text(.studioGraphics), systemImage: "square.3.layers.3d") {
                showsGraphics.toggle()
            }
            .accessibilityAddTraits(showsGraphics ? .isSelected : [])
            Button(localization.text(.runBenchmark), systemImage: "speedometer") {
                studio.startBenchmark()
            }
            .disabled(studio.isBenchmarkRunning || isProduction)
            Divider()
            Button(localization.text(.connectLocalCamera), systemImage: "video") {
                studio.connectLocalCamera()
            }
            .buttonStyle(.bordered)
            .disabled(isProduction)
            Button(localization.text(.startIPhonePairing), systemImage: "iphone") {
                studio.startCaptureNodeHost()
                showsCaptureNodePairing = studio.activeCapturePairingCredential != nil
            }
            .buttonStyle(.bordered)
            .disabled(isProduction)
            Divider()
            if studio.deviceRegistry.devices.isEmpty {
                Text(localization.text(.noConnectedDevices))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(studio.deviceRegistry.devices) { device in
                    Button { studio.selectSource(device.id) } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: device.descriptor.capabilities.contains(.video) ? "video.fill" : "dot.radiowaves.left.and.right")
                            .foregroundStyle(deviceStateColor(device.state))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.descriptor.displayName)
                                .lineLimit(1)
                            Text(deviceStateText(device.state))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if studio.selectedSourceID == device.id {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                        }
                    }
                    }
                    .buttonStyle(.plain)
                    .disabled(!device.canSelectVideo || isProduction)
                    .accessibilityAddTraits(studio.selectedSourceID == device.id ? .isSelected : [])
                }
            }
        }
        .padding(12)
        .sheet(isPresented: $showsCaptureNodePairing) {
            if let credential = studio.activeCapturePairingCredential {
                CaptureNodePairingSheet(
                    credential: credential,
                    localization: localization,
                    stop: studio.stopCaptureNodeHost
                )
            }
        }
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "VPX-diagnostics.json"
        panel.title = localization.text(.exportDiagnostics)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try studio.diagnosticsReport().save(to: url)
            } catch {
                diagnosticsExportError = error.localizedDescription
            }
        }
    }

    private var viewport: some View {
        MetalPreviewView(
            latestVideoFrame: studio.realtimeCore.latestVideoFrame,
            metrics: studio.realtimeCore.metrics,
            chromaKeyEnabled: studio.chromaKeyEnabled,
            chromaGreenThreshold: studio.chromaGreenThreshold,
            chromaGreenSoftness: studio.chromaGreenSoftness,
            focalLengthMillimeters: studio.focalLengthMillimeters,
            radialDistortionK1: studio.radialDistortionK1,
            renderSettings: studio.renderSettings
        )
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 10))
            .overlay(alignment: .topLeading) {
                if studio.debugView == .keyComparison && studio.mode == .rehearse && !isProduction {
                    keyComparisonLabels
                        .padding(12)
                        .allowsHitTesting(false)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(localization.text(studio.usesProgram ? .graphicsProgram : .graphicsPreview))
                                .fontWeight(.semibold)
                            if studio.graphicBuses.hasChanges {
                                Button(localization.text(.graphicsDraft), systemImage: "circle.dotted") { showsGraphics = true }
                                    .buttonStyle(.plain).foregroundStyle(.orange)
                                    .help(localization.text(.programDraftHelp))
                            }
                        }
                        Text(String(format: "%.1f fps · GPU %.2f ms",studio.frameRate,studio.gpuFrameMilliseconds))
                        if studio.debugView == .pose && !isProduction {
                            posePreviewOverlay
                        }
                        if studio.outputProtection != .normal && (studio.outputProtection != .inputLost || studio.usesProgram || studio.isRecording) {
                            Label(localization.text(studio.outputProtection.localizationKey),systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption.monospaced()).foregroundStyle(.white)
                    .padding(8).background(.black.opacity(0.7),in: RoundedRectangle(cornerRadius: 8)).padding(12)
                }
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 16)
    }

    private var keyComparisonLabels: some View {
        GeometryReader { geometry in
            let width = geometry.size.width / 2
            let height = geometry.size.height / 2
            comparisonLabel(.videoPass).offset(x: 8, y: 8)
            comparisonLabel(.cleanPlateAsset, missing: studio.cleanPlate == nil).offset(x: width + 8, y: 8)
            comparisonLabel(.mattePass).offset(x: 8, y: height + 8)
            comparisonLabel(.compositePass).offset(x: width + 8, y: height + 8)
        }
    }

    private func comparisonLabel(_ key: LocalizationKey, missing: Bool = false) -> some View {
        HStack(spacing: 5) {
            Text(localization.text(key))
            if missing {
                Image(systemName: "photo")
                    .accessibilityLabel(localization.text(.takeMissing))
            }
        }
        .font(.caption).foregroundStyle(.white)
        .padding(5).background(.black.opacity(0.7), in: .rect(cornerRadius: 5))
    }

    @ViewBuilder
    private var posePreviewOverlay: some View {
        if studio.outputProtection == .normal,
           let alignment = studio.poseAlignmentTelemetry, let preview = alignment.preview,
           preview.sourceID == studio.selectedSourceID {
            let p = preview.positionMeters
            let q = preview.orientationXYZW
            Label(localization.text(alignment.mode.localizationKey), systemImage: "scope")
            Text("\(localization.text(.posePreviewFrame)) \(preview.frameIdentifier)")
            Text(String(format: "XYZ  %.3f  %.3f  %.3f m", p.x, p.y, p.z))
            Text(String(format: "XYZW  %.3f  %.3f  %.3f  %.3f", q.x, q.y, q.z))
            if alignment.mode == .predicted, let horizon = alignment.horizonMilliseconds {
                Text("\(localization.text(.posePredictionHorizon)) \(horizon, specifier: "%.1f") ms")
            }
        } else {
            Label(localization.text(.posePreviewUnavailable), systemImage: "scope")
        }
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isProduction {
                Text(localization.text(.monitor)).font(.headline)
                if studio.mode == .live {
                    metric(localization.text(.liveStream), "720p30 · H.264 / AAC")
                }
                monitoring
            } else {
                switch studio.mode {
                case .calibrate:
                    Text(localization.text(.calibrate)).font(.headline)
                    calibrationControls
                    debugControls
                case .rehearse:
                    Text(localization.text(.rehearse)).font(.headline)
                    debugControls
                    keyControls
                    inputControls
                default:
                    Text(localization.text(.build)).font(.headline)
                    inputControls
                    debugControls
                    lensControls
                }
                Divider()
                DisclosureGroup(localization.text(.monitor)) {
                    VStack(alignment: .leading, spacing: 10) { monitoring }.padding(.top, 8)
                }
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var inputControls: some View {
        Picker(localization.text(.qualityProfile), selection: $studio.qualityProfile) {
            Text(localization.text(.liveFast)).tag(LiveQualityProfile.liveFast)
            Text(localization.text(.liveQuality)).tag(LiveQualityProfile.liveQuality)
            Text(localization.text(.reviewCinema)).tag(LiveQualityProfile.reviewCinema)
        }.disabled(isProduction)
        Picker(localization.text(.inputEncoding), selection: $studio.inputEncoding) {
            Text(localization.text(.automaticInput)).tag(SDRInputEncoding.automatic)
            Text("sRGB").tag(SDRInputEncoding.sRGB)
            Text("Rec.709").tag(SDRInputEncoding.rec709)
            Text(localization.text(.linearInput)).tag(SDRInputEncoding.linear)
        }.disabled(isProduction)
        HStack {
            Button(localization.text(.loadCompositeLUT), systemImage: "circle.lefthalf.filled") { chooseCompositeLUT() }
            if let lut = studio.compositeLUT {
                Text(lut.reference.name).lineLimit(1).help(lut.reference.name)
                Button(localization.text(.clearCompositeLUT), systemImage: "xmark.circle") { studio.clearCompositeLUT() }
                    .labelStyle(.iconOnly).help(localization.text(.clearCompositeLUT))
            }
        }
        .disabled(isProduction || studio.isPreparingRecording || studio.isLoadingCompositeLUT)
    }

    @ViewBuilder
    private var debugControls: some View {
        Picker(localization.text(.debugPass), selection: $studio.debugView) {
            Text(localization.text(.compositePass)).tag(CompositeDebugView.composite)
            Text(localization.text(.scenePass)).tag(CompositeDebugView.scene)
            Text(localization.text(.videoPass)).tag(CompositeDebugView.video)
            Text(localization.text(.mattePass)).tag(CompositeDebugView.matte)
            Text(localization.text(.trimapPass)).tag(CompositeDebugView.trimap)
            Text(localization.text(.depthPass)).tag(CompositeDebugView.depth)
            Text(localization.text(.depthConfidencePass)).tag(CompositeDebugView.depthConfidence)
            Text(localization.text(.lensComparisonPass)).tag(CompositeDebugView.lensCorrection)
            Text(localization.text(.colorComparisonPass)).tag(CompositeDebugView.colorConversion)
            if studio.mode == .rehearse {
                Text(localization.text(.keyComparison)).tag(CompositeDebugView.keyComparison)
            }
            Text(localization.text(.posePreviewPass)).tag(CompositeDebugView.pose)
            if studio.cleanPlate != nil {
                Text(localization.text(.cleanPlateComparison)).tag(CompositeDebugView.cleanPlate)
            }
        }
        .labelsHidden()
        .accessibilityLabel(localization.text(.debugPass))
        .help(localization.text(.debugPass))
        .disabled(isProduction)
        if studio.debugView == .cleanPlate {
            let help = localization.text(.cleanPlateComparisonHelp)
            Image(systemName: "info.circle").help(help).accessibilityLabel(help)
        }
        if studio.debugView == .trimap {
            let help = localization.text(.trimapHelp)
            Image(systemName: "info.circle").help(help).accessibilityLabel(help)
        }
        if studio.debugView == .lensCorrection || studio.debugView == .colorConversion {
            let help = localization.text(studio.debugView == .lensCorrection ? .lensComparisonHelp : .colorComparisonHelp)
            Image(systemName: "info.circle").help(help).accessibilityLabel(help)
        }
        if studio.debugView == .depth || studio.debugView == .depthConfidence {
            HStack {
                Image(systemName: "info.circle")
                    .help(localization.text(.depthPreviewHelp))
                    .accessibilityLabel(localization.text(.depthPreviewHelp))
                if let depth = studio.depthPreviewTelemetry, depth.available {
                    Text("\(depth.width ?? 0) × \(depth.height ?? 0)").font(.caption.monospacedDigit())
                    if depth.sameARKitFrame == true {
                        Image(systemName: "link").help(localization.text(.depthSameARKitFrame))
                            .accessibilityLabel(localization.text(.depthSameARKitFrame))
                    }
                } else {
                    Text(localization.text(.depthPreviewMissing)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if studio.debugView == .depth {
                chromaControl(localization.text(.depthPreviewFar),value: $studio.depthPreviewFarMeters,range: 0.5...20)
                    .disabled(isProduction)
            }
            if let age = studio.depthPreviewTelemetry?.ageMilliseconds {
                metric(localization.text(.depthPreviewAge),String(format: "%.1f ms",age))
            }
        }
    }

    @ViewBuilder
    private var calibrationControls: some View {
        HStack {
            Button(localization.text(.loadCalibration),systemImage: "camera.metering.matrix") { chooseAsset(isScene: false) }
                .disabled(isProduction)
            Button {
                guard let id = studio.selectedSourceID else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id.uuidString, forType: .string)
            } label: { Image(systemName: "doc.on.doc") }
            .disabled(studio.selectedSourceID == nil)
            .help(localization.text(.copyCameraID))
            .accessibilityLabel(localization.text(.copyCameraID))
        }
        Button(localization.text(.resetTrackingOrigin),systemImage: "scope") { studio.resetTrackingOrigin() }
            .disabled(isProduction)
        HStack {
            Button(localization.text(.solveCheckerboard),systemImage: "checkerboard.rectangle") { chooseCheckerboard() }
                .disabled(!studio.canSolveCheckerboard)
            Image(systemName: "info.circle")
                .help(localization.text(.checkerboardHelp))
                .accessibilityLabel(localization.text(.checkerboardHelp))
        }
        if studio.isSolvingCheckerboard {
            ProgressView(localization.text(.checkerboardSolving)).controlSize(.small)
        }
        if let error = studio.checkerboardError {
            Text(localization.text(error.localizationKey)).font(.caption).foregroundStyle(.orange)
        }
        HStack {
            Button(localization.text(.registerStage), systemImage: "viewfinder") { studio.registerStage() }
                .disabled(!studio.canRegisterStage)
            Image(systemName: "info.circle")
                .help(localization.text(.registerStageHelp))
                .accessibilityLabel(localization.text(.registerStageHelp))
            Button { saveCalibration() } label: { Image(systemName: "square.and.arrow.up") }
                .disabled(studio.calibrationProfile == nil || isProduction || studio.isSolvingCheckerboard)
                .help(localization.text(.saveCalibration))
                .accessibilityLabel(localization.text(.saveCalibration))
        }
        if let calibration = studio.cameraCalibration {
            HStack {
                Text(calibration.name).font(.caption).lineLimit(1).help(calibration.name)
                Button { studio.clearCalibration() } label: { Image(systemName: "xmark.circle") }
                    .help(localization.text(.clearCalibration)).accessibilityLabel(localization.text(.clearCalibration))
                    .disabled(isProduction)
            }
        }
        Label(localization.text(studio.calibrationIssue?.localizationKey ?? .calibrationReady),
              systemImage: studio.calibrationIssue == nil ? "checkmark.shield" : "exclamationmark.shield")
            .font(.caption).foregroundStyle(studio.calibrationIssue == nil ? Color.green : Color.orange)
        if let profile = studio.calibrationProfile {
            if let measurement = profile.intrinsicsMeasurement {
                metric(localization.text(.checkerboardIntrinsicRMSE),
                       String(format: "%.2f px", measurement.reprojectionRMSEPixels))
                metric(localization.text(.checkerboardViewCount), String(measurement.viewRMSEPixels.count))
            }
            if let measurement = profile.checkerboardMeasurement {
                Label(localization.text(.checkerboardMeasured),systemImage: "checkerboard.rectangle")
                    .font(.caption)
                metric(localization.text(.checkerboardMaximumResidual),String(format: "%.2f px",measurement.maximumResidualPixels))
            }
            if let registration = profile.stageRegistration {
                metric(localization.text(.stageAnchoredAt), registration.anchoredAt.formatted(date: .abbreviated, time: .shortened))
            }
            metric(localization.text(.calibrationRMSE), String(format: "%.2f px", profile.reprojectionRMSEPixels))
            metric(localization.text(.calibrationValidated), profile.validatedAt.formatted(date: .abbreviated, time: .shortened))
        }
        chromaControl(localization.text(.focusDistance),value: $studio.focusDistanceMeters,range: 0.1...20)
            .disabled(studio.cameraCalibration?.breathing.isEmpty != false || isProduction)
        lensControls
    }

    @ViewBuilder
    private var lensControls: some View {
        focalLengthControl
            .disabled(studio.cameraCalibration != nil || isProduction)
        radialDistortionControl
            .disabled(studio.cameraCalibration != nil || isProduction)
    }

    @ViewBuilder
    private var keyControls: some View {
        HStack {
            Button(localization.text(.captureCleanPlate), systemImage: "photo.badge.plus") {
                studio.captureCleanPlate()
            }
            .disabled(!studio.canCaptureCleanPlate)
            .help(localization.text(.captureCleanPlateHelp))
            if studio.cleanPlate != nil {
                if let state = studio.cleanPlateState {
                    Image(systemName: state == .matched ? "checkmark.circle" : "exclamationmark.circle")
                        .help(localization.text(state.localizationKey))
                        .accessibilityLabel(localization.text(state.localizationKey))
                }
                Button(localization.text(.clearCleanPlate), systemImage: "xmark.circle") { studio.clearCleanPlate() }
                    .labelStyle(.iconOnly)
                    .disabled(!studio.canRestoreTakeScene)
                    .help(localization.text(.clearCleanPlate))
            }
        }
        Toggle(localization.text(.chromaKey), isOn: $studio.chromaKeyEnabled)
        chromaControl(
            localization.text(.greenThreshold),
            value: $studio.chromaGreenThreshold,
            range: 0.02...0.45
        )
        .disabled(!studio.chromaKeyEnabled)
        chromaControl(
            localization.text(.edgeSoftness),
            value: $studio.chromaGreenSoftness,
            range: 0.01...0.45
        )
        .disabled(!studio.chromaKeyEnabled)
        chromaControl(
            localization.text(.despillStrength),
            value: $studio.chromaDespillStrength,
            range: ChromaKeySettings.despillRange
        )
        .disabled(!studio.chromaKeyEnabled)
        .help(localization.text(.despillStrengthHelp))
        HStack {
            Toggle(localization.text(.temporalMatte), isOn: $studio.temporalMatteEnabled)
                .disabled(!studio.chromaKeyEnabled || isProduction)
            Image(systemName: "info.circle")
                .help(localization.text(.temporalMatteHelp))
                .accessibilityLabel(localization.text(.temporalMatteHelp))
        }
        HStack {
            Toggle(localization.text(.personMatte), isOn: $studio.personMatteEnabled)
                .disabled(!studio.chromaKeyEnabled || isProduction)
            let help = localization.text(.personMatteHelp)
            Image(systemName: "info.circle").help(help).accessibilityLabel(help)
        }
        HStack {
            Toggle(localization.text(.depthOcclusion), isOn: $studio.depthOcclusionEnabled).disabled(isProduction)
            let help = localization.text(.depthOcclusionHelp)
            Image(systemName: "info.circle").help(help).accessibilityLabel(help)
        }
        if studio.temporalMatteEnabled {
            chromaControl(localization.text(.temporalMatteStrength), value: $studio.temporalMatteStrength, range: 0...0.8)
                .disabled(!studio.chromaKeyEnabled || isProduction)
            if let mode = studio.temporalMatteMode {
                Text(localization.text(mode.localizationKey)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var monitoring: some View {
        metric(localization.text(.renderer), studio.rendererStatus.text(localization))
        metric(localization.text(.frameRate), String(format: "%.1f fps", studio.frameRate))
        metric(localization.text(.latency), String(format: "%.1f ms", studio.latencyMilliseconds))
        metric(localization.text(.gpuFrameTime), String(format: "%.2f ms", studio.gpuFrameMilliseconds))
        metric(localization.text(.droppedFrames), String(studio.droppedFrameEstimate))
        metric(
            localization.text(.inputColor),
            studio.inputColorMetadata.isEmpty ? "—" : studio.inputColorMetadata
        )
        metric(
            localization.text(.projectTarget),
            studio.projectConfiguration.liveVideoProfile.name
        )
        metric(
            localization.text(.stageSpace),
            "+X / +Y / -Z · m"
        )
        if studio.usesTracking {
            metric(localization.text(.tracking), localization.text(trackingQualityKey))
            metric(localization.text(.poseRejected), String(studio.poseRejectedCount))
            if let alignment = studio.poseAlignmentTelemetry {
                metric(localization.text(.poseAlignment), localization.text(alignment.mode.localizationKey))
                if let horizon = alignment.horizonMilliseconds {
                    metric(localization.text(.posePredictionHorizon), String(format: "%.1f ms", horizon))
                }
                if let error = alignment.predictionErrorMeters {
                    metric(localization.text(.posePredictionPositionError), String(format: "%.2f mm", error*1000))
                }
                if let error = alignment.predictionErrorRadians {
                    metric(localization.text(.posePredictionRotationError), String(format: "%.3f°", error*180 / .pi))
                }
            }
            if let rejection = studio.poseRejection {
                Image(systemName: "waveform.path.badge.minus")
                    .foregroundStyle(.orange)
                    .help(localization.text(rejection.localizationKey))
                    .accessibilityLabel(localization.text(rejection.localizationKey))
            }
            metric(localization.text(.clockOffset), String(format: "%.2f ms", studio.clockOffsetMilliseconds))
            metric(localization.text(.networkRTT), String(format: "%.2f ms", studio.networkRoundTripMilliseconds))
            metric(localization.text(.networkJitter), String(format: "%.2f ms", studio.networkJitterMilliseconds))
            metric(localization.text(.clockUncertainty), studio.clockUncertaintyMilliseconds.map { String(format: "%.2f ms", $0) } ?? "—")
            metric(localization.text(.depthConfidence), studio.depthConfidencePercent.map { String(format: "%.1f%%", $0) } ?? "—")
            metric(localization.text(.trackingReason), studio.trackingReason.map { localization.trackingReason($0) } ?? "—")
            metric(localization.text(.clockDrift), String(format: "%.1f ppm", studio.clockDriftPartsPerMillion))
        }
    }

    private var statusBar: some View {
        HStack {
            if let streamError = studio.streamError {
                Label(localization.text(streamError.localizationKey), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).lineLimit(1)
                    .help(localization.text(streamError.localizationKey))
            } else if let status = studio.streamStatus {
                Label(localization.text(status.state == .publishing ? .liveStreamPublishing : .liveStreamConnecting),
                    systemImage: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(status.state == .publishing ? .red : .secondary)
                    .help("\(localization.text(.liveStreamDropped)) · H.264: \(status.videoDrops) · AAC: \(status.audioDrops)")
            }
            if studio.recordingStorageLow {
                Label(localization.text(.recordingLowStorage), systemImage: "externaldrive.badge.exclamationmark")
                    .foregroundStyle(.orange)
            }
            if studio.isRecording && studio.recordingWriteDelayed {
                Image(systemName: "hourglass")
                    .foregroundStyle(.orange)
                    .help(localization.text(.recordingWriteDelay))
                    .accessibilityLabel(localization.text(.recordingWriteDelay))
            }
            if studio.isRecording, let seconds = studio.recordingSecondsRemaining {
                Label(Duration.seconds(seconds).formatted(.time(pattern: .hourMinuteSecond)), systemImage: "externaldrive")
                    .monospacedDigit()
                    .help(localization.text(.recordingRemaining))
                    .accessibilityLabel(localization.text(.recordingRemaining))
            }
            if studio.isRecording && studio.recordingDroppedFrames > 0 {
                Label("\(studio.recordingDroppedFrames)", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .help(localization.text(.recordingDrops))
                    .accessibilityLabel(localization.text(.recordingDrops))
            }
            if studio.isRecording || studio.isFinalizingRecording {
                Label(localization.text(studio.isRecording ? .recording : .finalizingTake), systemImage: "record.circle.fill")
                    .foregroundStyle(studio.isRecording ? Color.red : Color.secondary)
            }
            if let status = studio.streamStatus, status.protection != .normal {
                Label(localization.text(status.protection.localizationKey), systemImage: "antenna.radiowaves.left.and.right.slash")
                    .foregroundStyle(.orange)
                    .help(localization.text(.liveStream))
            } else if let issue = studio.preflight {
                Button { showsPreflight = true } label: {
                    Label(localization.text(issue.reason), systemImage: "exclamationmark.shield")
                        .lineLimit(1).foregroundStyle(.orange)
                }.buttonStyle(.plain).help(localization.text(issue.reason))
            } else {
                Label(localization.text(.preflightReady), systemImage: "checkmark.shield")
            }
            Spacer()
            if let url = studio.savedRecording, !studio.modeLocked {
                Button {
                    initialTakeDirectory = url
                    showsTakeReview = true
                } label: {
                    Label(localization.text(.takeSaved), systemImage: "checkmark.shield")
                }
                .help(url.path)
            }
            Text(localization.text(.metalFrameGraph))
                .foregroundStyle(.secondary)
        }
        .font(.footnote)
        .padding(.top, 10)
    }

    private var trackingQualityKey: LocalizationKey {
        switch studio.trackingQuality {
        case .nominal: .stateCurrent
        case .degraded: .stateDegraded
        case .estimated: .stateEstimated
        case .lost: .stateLost
        }
    }

    private var isProduction: Bool { !studio.canEditSetup }

    private func chooseCompositeLUT() {
        let panel = NSOpenPanel()
        panel.title = localization.text(.loadCompositeLUT)
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let type = UTType(filenameExtension: "cube") { panel.allowedContentTypes = [type] }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await studio.loadCompositeLUT(from: url) }
        }
    }

    private func chooseAsset(isScene: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = isScene ? [.json,UTType(filenameExtension: "gltf") ?? .json,
                                                UTType(filenameExtension: "glb") ?? .data] : [.json]
        panel.allowsOtherFileTypes = isScene
        panel.title = localization.text(isScene ? .loadScene : .loadCalibration)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                if isScene { await studio.loadScene(from: url) }
                else { await studio.loadCalibration(from: url) }
            }
        }
    }

    private func saveCalibration() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "CalibrationProfile.json"
        panel.title = localization.text(.saveCalibration)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            studio.saveCalibration(to: url)
        }
    }

    private func chooseCheckerboard() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        panel.title = localization.text(.solveCheckerboard)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await studio.solveCheckerboard(from: url) }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body.monospaced())
        }
    }

    private func chromaControl(
        _ title: String,
        value: Binding<Float>,
        range: ClosedRange<Float>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(value.wrappedValue, format: .number.precision(.fractionLength(2)))
                    .font(.caption.monospacedDigit())
            }
            Slider(value: value, in: range).accessibilityLabel(title)
        }
    }

    private var focalLengthControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(localization.text(.focalLength))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(studio.focalLengthMillimeters, format: .number.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit())
                Text("mm").font(.caption).foregroundStyle(.secondary)
            }
            Slider(value: $studio.focalLengthMillimeters, in: 14...120, step: 1)
        }
    }

    private var radialDistortionControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(localization.text(.radialDistortion))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(studio.radialDistortionK1, format: .number.precision(.fractionLength(3)))
                    .font(.caption.monospacedDigit())
            }
            Slider(value: $studio.radialDistortionK1, in: -0.5...0.5, step: 0.005)
        }
    }

    private func deviceStateText(_ state: DeviceConnectionState) -> String {
        switch state {
        case .connecting: localization.text(.connecting)
        case .connected: localization.text(.connected)
        case .disconnected: localization.text(.disconnected)
        case .failed(let message): message
        }
    }

    private func deviceStateColor(_ state: DeviceConnectionState) -> Color {
        switch state {
        case .connected: .green
        case .connecting: .orange
        case .disconnected, .failed: .red
        }
    }
}
