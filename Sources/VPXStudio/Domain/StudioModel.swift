@preconcurrency import AVFoundation
import Observation
import VPXCaptureProtocol
import simd

enum StudioMode: String, CaseIterable, Identifiable {
    case build
    case calibrate
    case rehearse
    case live
    case record
    case review

    var id: Self { self }

    var localizationKey: LocalizationKey {
        switch self {
        case .build: .build
        case .calibrate: .calibrate
        case .rehearse: .rehearse
        case .live: .live
        case .record: .record
        case .review: .review
        }
    }
}

enum StudioStatus {
    case preparingMetalRenderer
    case metalPreviewActive
    case previewStopped
    case cameraAccessNotGranted
    case liveCameraPreviewActive
    case error(String)

    @MainActor
    func text(_ localization: LocalizationStore) -> String {
        switch self {
        case .preparingMetalRenderer: localization.text(.preparingMetalRenderer)
        case .metalPreviewActive: localization.text(.metalPreviewActive)
        case .previewStopped: localization.text(.previewStopped)
        case .cameraAccessNotGranted: localization.text(.cameraAccessNotGranted)
        case .liveCameraPreviewActive: localization.text(.liveCameraPreviewActive)
        case .error(let message): message
        }
    }
}

@MainActor @Observable
final class StudioModel {
    private var currentMode: StudioMode = .build
    var mode: StudioMode {
        get { currentMode }
        set {
            guard currentMode != newValue, !modeLocked, newValue != .review else { return }
            if newValue == .live || newValue == .record {
                preflight = checkProduction()
                guard preflight == nil else { return }
                debugView = .composite
            } else if newValue != .rehearse && debugView == .keyComparison {
                debugView = .composite
            }
            currentMode = newValue
            if newValue != .live { streamError = nil }
        }
    }
    var selectedSourceName = ""
    private(set) var selectedSourceID: UUID?

    func selectSource(_ id: UUID) {
        guard canEditSetup else { return }
        guard let device = deviceRegistry.devices.first(where: { $0.id == id }),
              device.canSelectVideo else { return }
        cancelCheckerboardSolve()
        if isBenchmarkRunning, benchmarkSource?.descriptor.id != id {
            benchmarkSource?.stop()
            isBenchmarkRunning = false
            benchmarkResult?.status = .cancelled
            benchmarkResult?.completedAt = Date()
        }
        selectedSourceID = id
        selectedSourceName = device.descriptor.displayName
        selectedTrackingNodeID = device.descriptor.capabilities.contains(.pose) && (captureNodeSources[id] != nil || benchmarkSource?.descriptor.id == id) ? id : nil
        trackingQuality = .lost
        realtimeCore.latestVideoFrame.selectSource(id)
        if adaptivePauseOwners.contains(id) { requestNodeMedia(false, nodeID: id, automatic: true) }
    }
    var modeLocked: Bool { isRecording || isPreparingRecording || isStreamingOrStarting }
    var usesTracking: Bool { selectedTrackingNodeID != nil }
    var usesProgram: Bool { mode == .live || mode == .record }

    // UI samples at the diagnostics cadence. Each transition checks a fresh snapshot.
    private(set) var preflight: ProductionIssue? = .init(.noInput, .sources)
    var productionBlockerKey: LocalizationKey? { checkProduction()?.reason }

    func checkProduction(cameraOnly: Bool = false) -> ProductionIssue? {
        guard let id = selectedSourceID, deviceRegistry.devices.contains(where: { $0.id == id && $0.canSelectVideo }),
              !isBenchmarkRunning, benchmarkSource?.descriptor.id != id else { return .init(.preflightInput, .sources) }
        if mediaControls[id]?.readyForProduction == false { return .init(.nodeMediaProductionBlocked, .nodeMonitor) }
        if let quality = adaptiveControls[id],
           quality.quality != .standard || quality.requested != nil || quality.isUncertain {
            return .init(.adaptiveProductionBlocked, .nodeMonitor)
        }
        let snapshot = realtimeCore.latestVideoFrame.readSnapshot()
        guard snapshot.sourceID == id else { return .init(.noInput, .sources) }
        let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        if let issue = ProductionIssue.video(snapshot.frame, now: now, profile: qualityProfile,
                                             encoding: cameraOnly ? nil : inputEncoding) { return issue }
        if let issue = calibrationIssue(for: snapshot.frame) { return .init(issue.localizationKey, .calibration) }
        // An isolated camera Take does not depend on the preview GPU or compositing.
        if cameraOnly { return nil }
        if qualityProfile == .reviewCinema { return .init(.preflightProfile, .settings) }
        if let node = selectedTrackingNodeID {
            let time = DispatchTime.now().uptimeNanoseconds
            let clock = ClockFreshness.evaluate(lastAccepted: clockLastAccepted[node], now: time)
            let quality = (poseHealth[node] ?? PoseHealth()).effectiveQuality(
                now: time, clock: clock, timeoutSeconds: qualityProfile.poseTimeoutSeconds)
            let alignment = renderSettings.poseAlignment
            let aligned = alignment?.sourceID == id &&
                alignment?.resolve(videoCaptureTime: snapshot.frame?.telemetry.captured, now: now) != nil
            if let issue = ProductionIssue.tracking(clock: clock, quality: quality, aligned: aligned) { return issue }
        }
        return ProductionIssue.preview(realtimeCore.metrics.read(), sourceID: id, now: now)
    }

    var canEditSetup: Bool { !usesProgram && !modeLocked }
    var canChangeNodeRole: Bool { canEditSetup }

    func setNodeRole(_ role: DeviceRole, for id: UUID) {
        guard canChangeNodeRole, let source = captureNodeSources[id],
              deviceRegistry.setRole(role, for: id) else { return }
        source.setVideoAllowedByRole(role.allowsVideo)
        diagnosticEvents.observe(stream: .nodeRole, nodeID: id, state: role.rawValue,
                                 hostTime: DispatchTime.now().uptimeNanoseconds)
        if !role.allowsVideo { captureDepthBuffers.removeValue(forKey: id) }
        if !role.allowsTracking {
            nodeMotion.removeValue(forKey: id)
            poseHealth.removeValue(forKey: id)
            poseTimelines.removeValue(forKey: id)
            poseJitterBuffers.removeValue(forKey: id)
            poseMotionFilters.removeValue(forKey: id)
        }
        if selectedSourceID == id && !role.allowsVideo {
            cancelCheckerboardSolve()
            selectedSourceID = nil
            selectedSourceName = ""
            selectedTrackingNodeID = nil
            trackingQuality = .lost
            realtimeCore.latestVideoFrame.selectSource(nil)
        }
        if selectedSourceID == nil, let preferred = deviceRegistry.preferredVideoSource {
            selectSource(preferred)
        }
        nodeMonitoring = monitoringSnapshots(now: DispatchTime.now().uptimeNanoseconds)
    }
    var trackingQuality: StreamQuality = .lost
    var rendererStatus: StudioStatus = .preparingMetalRenderer
    var frameRate = 0.0
    var inputHealth: VideoInputHealth = .missing
    var pipelineMeasurements = PipelineMeasurements()
    var inputFormatMeasurements: [String: InputFormatPerformance] = [:]
    var gpuDeadlineMissCount: UInt64 = 0
    var poseCaptureAgeMilliseconds: Double?
    var latencyMilliseconds = 0.0
    var gpuFrameMilliseconds = 0.0
    var droppedFrameEstimate: UInt64 = 0
    var clockOffsetMilliseconds = 0.0
    var networkRoundTripMilliseconds = 0.0
    var networkJitterMilliseconds = 0.0
    var clockDriftPartsPerMillion = 0.0
    var inputColorMetadata = ""
    private(set) var isFinalizingRecording = false
    var recordingError: String?
    private(set) var recordingStorageLow = false
    private(set) var recordingWriteDelayed = false
    private(set) var recordingSecondsRemaining: Int?
    private(set) var recordingDroppedFrames = 0
    var recordingErrorKey: LocalizationKey? {
        if recordingError == LocalizationKey.preflightInterrupted.rawValue { return .preflightInterrupted }
        return recordingError == String(describing: CameraTakeRecorder.Failure.insufficientStorage) ? .recordingLowStorage : nil
    }

    private(set) var savedRecording: URL?

    private var liveStream: LiveStreamSession?
    private var liveMicrophone: TakeMicrophone?
    private var liveStreamRequest: UUID?
    private(set) var streamStatus: LiveStreamSession.Status?
    private(set) var streamError: LiveStreamFailure?
    var isStreamingOrStarting: Bool { liveStreamRequest != nil || liveStream != nil }
    var canStartLiveStream: Bool {
        guard mode == .live, !isStreamingOrStarting, !isBenchmarkRunning, productionBlockerKey == nil,
              let id = selectedSourceID, benchmarkSource?.descriptor.id != id else { return false }
        return deviceRegistry.devices.contains { $0.id == id && $0.state == .connected }
    }

    func startLiveStream(_ destination: LiveStreamDestination) {
        guard canStartLiveStream, let sourceID = selectedSourceID else { return }
        streamError = nil
        guard let executable = RTMPPublisher.executable else { streamError = .transportUnavailable; return }
        let request = UUID()
        liveStreamRequest = request
        streamStatus = .init(state: .connecting, videoDrops: 0, audioDrops: 0)
        Task {
            guard liveStreamRequest == request else { return }
            do {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard liveStreamRequest == request else { return }
                guard granted else { throw LiveStreamFailure.microphoneDenied }
                guard selectedSourceID == sourceID, productionBlockerKey == nil else { throw LiveStreamFailure.preflightFailed }
                let frames = realtimeCore.latestVideoFrame
                let initialSettings = renderSettings
                let session = try await Task.detached(priority: .userInitiated) {
                    try LiveStreamSession(destination: destination, executable: executable,
                        frames: frames, settings: initialSettings)
                }.value
                guard liveStreamRequest == request else { session.stop(); return }
                let microphone = TakeMicrophone { [weak session] buffer, time in session?.submitAudio(buffer, at: time) }
                liveStream = session
                liveMicrophone = microphone
                do { try await microphone.start() }
                catch { throw LiveStreamFailure.microphoneUnavailable }
                guard liveStreamRequest == request else { microphone.stop(); session.stop(); return }
                guard selectedSourceID == sourceID, productionBlockerKey == nil else { throw LiveStreamFailure.preflightFailed }
                session.update(renderSettings)
                session.start()
                liveStreamRequest = nil
            } catch {
                guard liveStreamRequest == request else { return }
                stopLiveStream()
                streamError = error as? LiveStreamFailure ?? .encoderFailed
            }
        }
    }

    func stopLiveStream() {
        liveStreamRequest = nil
        liveStream?.stop()
        liveStream = nil
        liveMicrophone?.stop()
        liveMicrophone = nil
        streamStatus = nil
    }

    private func refreshLiveStream() {
        guard let liveStream else { return }
        let status = liveStream.status
        if case .failed(let failure) = status.state {
            stopLiveStream()
            streamError = failure
        } else {
            liveStream.update(renderSettings)
            if streamStatus != status { streamStatus = status }
        }
    }

    private var microphone: TakeMicrophone?
    private var recordingStartID: UUID?
    var isPreparingRecording: Bool { recordingStartID != nil }

    func startCompositeRecording(in directory: URL, preserve10Bit: Bool = false) {
        guard !isPreparingRecording, !isRecording, !isFinalizingRecording else { return }
        guard canStartCompositeRecording, let sourceID = selectedSourceID else { recordingError = LocalizationKey.preflightInterrupted.rawValue; return }
        let id = UUID()
        recordingStartID = id
        recordingStorageLow = false
        recordingDroppedFrames = 0
        recordingWriteDelayed = false
        recordingSecondsRemaining = nil
        recordingError = nil
        savedRecording = nil
        Task {
            guard recordingStartID == id else { return }
            defer { if recordingStartID == id { recordingStartID = nil } }
            do {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard recordingStartID == id else { return }
                guard granted else { throw TakeMicrophone.Failure.permissionDenied }
                guard canStartCompositeRecording, selectedSourceID == sourceID else {
                    recordingError = LocalizationKey.preflightInterrupted.rawValue
                    return
                }
                let graphics = outputGraphics
                let recorder = try CameraTakeRecorder(request: takeSnapshotRequest(recordingSourceID: sourceID), parent: directory,
                    sourceID: sourceID, composite: true, preserve10Bit: preserve10Bit,
                    sceneSnapshot: TakeSceneSnapshot(scene: scene), compositeLUT: compositeLUT, cleanPlate: cleanPlate,
                    graphics: graphics)
                let microphone = TakeMicrophone(recorder: recorder)
                try await microphone.start()
                guard recordingStartID == id, canStartCompositeRecording, selectedSourceID == sourceID,
                      realtimeCore.startRecording(recorder, sourceID: sourceID) else {
                    microphone.stop()
                    if recordingStartID == id { recordingError = LocalizationKey.preflightInterrupted.rawValue }
                    return
                }
                self.microphone = microphone
                recordingGraphics = graphics
                isRecording = true
                recordNodeBandwidth(now: DispatchTime.now().uptimeNanoseconds)
            } catch {
                if recordingStartID == id { recordingError = String(describing: error) }
            }
        }
    }

    var canStartCameraRecording: Bool {
        !isRecording && !isFinalizingRecording && checkProduction(cameraOnly: true) == nil
    }

    var canStartCompositeRecording: Bool {
        !isRecording && !isFinalizingRecording && productionBlockerKey == nil
    }

    func startCameraRecording(in directory: URL, preserve10Bit: Bool = false) {
        guard !isPreparingRecording, !isRecording, !isFinalizingRecording else { return }
        guard canStartCameraRecording, let id = selectedSourceID else { recordingError = LocalizationKey.preflightInterrupted.rawValue; return }
        recordingStorageLow = false
        recordingDroppedFrames = 0
        recordingWriteDelayed = false
        recordingSecondsRemaining = nil
        recordingError = nil; savedRecording = nil
        do {
            let recorder = try CameraTakeRecorder(request: takeSnapshotRequest(recordingSourceID: id), parent: directory, sourceID: id, preserve10Bit: preserve10Bit,
                sceneSnapshot: TakeSceneSnapshot(scene: scene))
            guard realtimeCore.startRecording(recorder, sourceID: id) else { return }
            isRecording = true
            if isRecording { recordNodeBandwidth(now: DispatchTime.now().uptimeNanoseconds) }
            else { _ = realtimeCore.latestVideoFrame.stopRecording() }
        } catch { recordingError = String(describing: error) }
    }

    func finishCameraRecording() {
        recordingStartID = nil
        microphone?.stop()
        microphone = nil
        guard let recorder = realtimeCore.latestVideoFrame.stopRecording() else { return }
        recordingGraphics = nil
        isRecording = false; isFinalizingRecording = true
        Task {
            defer { isFinalizingRecording = false }
            do { savedRecording = try await recorder.finish() }
            catch { recordingError = String(describing: error) }
        }
    }

    var isRecording = false {
        didSet {
            if isRecording && realtimeCore.latestVideoFrame.recordingHealth == nil { isRecording = false }
            if isRecording { debugView = .composite }
        }
    }
    var chromaKeyEnabled = false
    var chromaGreenThreshold: Float = 0.12
    var chromaGreenSoftness: Float = 0.20
    var chromaDespillStrength = ChromaKeySettings.defaultDespillStrength
    var depthOcclusionEnabled = false
    var personMatteEnabled = false
    var temporalMatteEnabled = false
    var temporalMatteStrength: Float = 0.5
    var temporalMatteMode: TemporalMattePolicy.Mode?
    var depthPreviewFarMeters: Float = 10
    var depthPreviewTelemetry: DepthPreviewTelemetry?
    var focalLengthMillimeters: Float = CameraRig.preview.lens.focalLengthMillimeters
    var radialDistortionK1: Float = CameraRig.preview.lens.radialDistortionK1
    var focusDistanceMeters: Float = 3
    var qualityProfile = LiveQualityProfile.liveFast
    var inputEncoding = SDRInputEncoding.automatic
    var debugView = CompositeDebugView.composite
    private(set) var cleanPlate: CleanPlate?
    private(set) var cleanPlateState: CleanPlate.State?

    var canCaptureCleanPlate: Bool {
        canRestoreTakeScene && selectedTrackingNodeID == nil && selectedSourceID != nil
    }

    func captureCleanPlate() {
        let snapshot = realtimeCore.latestVideoFrame.readSnapshot()
        guard canCaptureCleanPlate, let id = snapshot.sourceID, id == selectedSourceID,
              let frame = snapshot.frame, frame.quality == .nominal,
              let encoding = inputEncoding.resolved(for: frame.colorMetadata) else { return }
        let age = Double(DispatchTime.now().uptimeNanoseconds) / 1e9 - frame.hostReceiveTime.seconds
        guard age.isFinite, (0...qualityProfile.inputTimeoutSeconds).contains(age) else { return }
        do {
            let binding = CleanPlate.CameraBinding(sourceID: id, settings: renderSettings, frame: frame, encoding: encoding)
            cleanPlate = try CleanPlate(binding: binding, frame: frame)
            cleanPlateState = nil
        } catch {
            assetImportError = error.localizedDescription
        }
    }

    func clearCleanPlate() {
        guard canRestoreTakeScene else { return }
        cleanPlate = nil
        cleanPlateState = nil
        if debugView == .cleanPlate { debugView = .composite }
    }

    var cleanPlateSourceGeneration: UUID? {
        realtimeCore.latestVideoFrame.read()?.telemetry.sourceGeneration
    }

    func restoreCleanPlate(_ plate: CleanPlate) throws {
        let snapshot = realtimeCore.latestVideoFrame.readSnapshot()
        guard canCaptureCleanPlate, let id = snapshot.sourceID, id == selectedSourceID,
              let frame = snapshot.frame, let encoding = inputEncoding.resolved(for: frame.colorMetadata),
              plate.matches(frame, binding: .init(sourceID: id, settings: renderSettings, frame: frame, encoding: encoding)) else {
            throw StudioAssetError.invalid("Clean plate camera or calibration")
        }
        cleanPlate = plate
        cleanPlateState = nil
    }

    private(set) var compositeLUT: CompositeLUT?
    private(set) var isLoadingCompositeLUT = false
    private(set) var graphicBuses = StudioGraphicBuses()
    private(set) var loadingGraphic: StudioGraphicSlot?
    private var presentedGraphicRevision: UUID?
    private var recordingGraphics: StudioGraphicStack?
    var recordingGraphicsLocked: Bool { recordingGraphics != nil }
    var canEditGraphics: Bool { loadingGraphic == nil }
    var canTakeGraphics: Bool {
        loadingGraphic == nil && !isPreparingRecording && !recordingGraphicsLocked &&
            graphicBuses.hasChanges && presentedGraphicRevision == graphicBuses.previewRevision
    }

    var outputGraphics: StudioGraphicStack {
        if let recordingGraphics { return recordingGraphics }
        return usesProgram ? graphicBuses.program : graphicBuses.preview
    }

    var graphicsPreviewSettings: StudioRenderSettings {
        var settings = renderSettings
        settings.graphics = graphicBuses.preview
        settings.graphicPreviewRevision = graphicBuses.previewRevision
        settings.debugView = .composite
        return settings
    }

    func notePresentedGraphics(_ revision: UUID) {
        guard revision == graphicBuses.previewRevision, presentedGraphicRevision != revision else { return }
        presentedGraphicRevision = revision
    }

    func takeGraphics() {
        guard canTakeGraphics, let presentedGraphicRevision else { return }
        if graphicBuses.take(presentedGraphicRevision) { liveStream?.update(renderSettings) }
    }

    func loadGraphic(from url: URL, into slot: StudioGraphicSlot, replacing id: UUID? = nil) async {
        guard canEditGraphics else { return }
        if let id {
            let preview = graphicBuses.preview
            let exists = slot == .background ? preview.background?.id == id : preview.titles.contains { $0.id == id }
            guard exists else { return }
        } else if slot == .title {
            guard graphicBuses.preview.titles.count < StudioGraphicStack.maximumTitles else { return }
        }
        loadingGraphic = slot
        defer { loadingGraphic = nil }
        do {
            let image = try await Task.detached(priority: .userInitiated) { try StudioGraphic.load(url, into: slot) }.value
            var stack = graphicBuses.preview
            if let id {
                stack.edit(id) { $0.image = image }
            } else if slot == .background {
                stack.background = .init(image: image)
            } else {
                stack.titles.append(.init(image: image))
            }
            guard stack.fitsBudget else {
                graphicImportErrorKey = .graphicsMemoryLimit
                return
            }
            graphicBuses.setPreview(stack)
        } catch {
            graphicImportErrorKey = .graphicLoadFailed
        }
    }

    var graphicImportErrorKey: LocalizationKey?

    func editGraphic(_ id: UUID, _ edit: (inout StudioGraphicLayer) -> Void) {
        guard canEditGraphics, graphicBuses.preview[id] != nil else { return }
        var stack = graphicBuses.preview
        stack.edit(id, edit)
        guard let layer = stack[id], StudioGraphicLayer.validates(layer.layout) else { return }
        graphicBuses.setPreview(stack)
    }

    func removeGraphic(_ id: UUID) {
        guard canEditGraphics else { return }
        var stack = graphicBuses.preview
        if stack.background?.id == id { stack.background = nil }
        else { stack.titles.removeAll { $0.id == id } }
        graphicBuses.setPreview(stack)
    }

    func moveGraphic(_ id: UUID, by offset: Int) {
        var stack = graphicBuses.preview
        guard canEditGraphics, let index = stack.titles.firstIndex(where: { $0.id == id }),
              stack.titles.indices.contains(index + offset) else { return }
        stack.titles.swapAt(index, index + offset)
        graphicBuses.setPreview(stack)
    }

    func loadCompositeLUT(from url: URL) async {
        guard canEditSetup, !isLoadingCompositeLUT else { return }
        isLoadingCompositeLUT = true
        defer { isLoadingCompositeLUT = false }
        do {
            let lut = try await Task.detached { try CompositeLUT.load(url) }.value
            guard canEditSetup else { return }
            compositeLUT = lut
        } catch {
            assetImportError = error.localizedDescription
        }
    }

    @discardableResult
    func restoreTakeLUT(_ lut: CompositeLUT) -> Bool {
        guard canRestoreTakeScene, !isLoadingCompositeLUT else { return false }
        compositeLUT = lut
        return true
    }

    @discardableResult
    func restoreTakeCompositeSettings(_ settings: RenderConfiguration) -> Bool {
        guard canRestoreTakeScene, settings.canRestoreCompositeSettings else { return false }
        inputEncoding = settings.inputEncoding
        chromaKeyEnabled = settings.chromaEnabled
        chromaGreenThreshold = settings.greenThreshold
        chromaGreenSoftness = settings.greenSoftness
        chromaDespillStrength = settings.chromaKey.despillStrength
        temporalMatteEnabled = settings.temporalMatteEnabled ?? false
        temporalMatteStrength = settings.temporalMatteStrength ?? 0.5
        personMatteEnabled = settings.personMatteEnabled ?? false
        depthOcclusionEnabled = settings.depthOcclusionEnabled ?? false
        debugView = .composite
        return true
    }

    func clearCompositeLUT() {
        guard canEditSetup, !isLoadingCompositeLUT else { return }
        compositeLUT = nil
    }
    private(set) var scene = StudioScene.demo
    private(set) var cameraCalibration: CameraCalibration?
    private(set) var calibrationProfile: CalibrationProfile?
    private var calibrationReferenceInvalidated = false
    private var invalidatedCalibrationRevisions: [UUID: Int] = [:]
    private func invalidateCalibrationReference() {
        calibrationReferenceInvalidated = true
        if let profile = calibrationProfile {
            invalidatedCalibrationRevisions[profile.id] = max(invalidatedCalibrationRevisions[profile.id] ?? 0, profile.revision)
        }
    }
    var calibrationIssue: CalibrationProfile.Issue? { calibrationIssue(for: realtimeCore.latestVideoFrame.read()) }

    private func calibrationIssue(for frame: VideoFrame?) -> CalibrationProfile.Issue? {
        guard let profile = calibrationProfile else { return .missing }
        let issue = profile.issue(now: Date(), sourceID: selectedSourceID,
            width: frame.map { CVPixelBufferGetWidth($0.pixelBuffer) },
            height: frame.map { CVPixelBufferGetHeight($0.pixelBuffer) },
            referenceChanged: calibrationReferenceInvalidated || (selectedTrackingNodeID.flatMap { trackingReferences[$0]?.requiresReset } ?? false),
            focusDistanceMeters: focusDistanceMeters,focalLengthMillimeters: focalLengthMillimeters,
            capturedLens: frame?.capturedLens)
        if let issue { return issue }
        if let nodeID = selectedTrackingNodeID {
            guard let registration = profile.stageRegistration else { return .stageRegistrationMissing }
            guard registration.matches(nodeID: nodeID, connectionID: captureConnections[nodeID],
                referenceSpaceRevision: trackingReferences[nodeID]?.revision), registration.anchoredAt <= Date() else { return .referenceChanged }
        }
        return nil
    }
    var assetImportError: String?
    private(set) var isSolvingCheckerboard = false
    private(set) var checkerboardError: CheckerboardError?
    private var checkerboardGeneration = UUID()
    private var checkerboardTask: Task<(CheckerboardObservation,CheckerboardSolution), Error>?
    private func cancelCheckerboardSolve() {
        checkerboardTask?.cancel(); checkerboardTask = nil
        checkerboardGeneration = UUID(); isSolvingCheckerboard = false; checkerboardError = nil
    }
    var canSolveCheckerboard: Bool {
        canEditSetup && !isSolvingCheckerboard &&
            selectedSourceID != nil && cameraCalibration != nil
    }
    var outputProtection = OutputProtection.normal
    private var trackingTransforms: [UUID: simd_float4x4] = [:]
    private var trackingOrigins: [UUID: simd_float4x4] = [:]
    private var trackingReferences: [UUID: TrackingReferenceState] = [:]
    private var poseMotionFilters: [UUID: PoseMotionFilter] = [:]
    private var poseTimelines: [UUID: PoseTimeline] = [:]
    var poseAlignmentTelemetry: PoseAlignmentTelemetry?
    var poseRejectedCount: UInt64 = 0
    var poseRejection: PoseMotionFilter.Rejection?

    func resetTrackingOrigin() {
        guard canEditSetup, let id = selectedTrackingNodeID else { return }
        cancelCheckerboardSolve()
        if calibrationProfile != nil { invalidateCalibrationReference() }
        trackingReferences[id]?.reset()
        poseMotionFilters.removeValue(forKey: id)
        poseTimelines.removeValue(forKey: id)
        trackingOrigins.removeValue(forKey: id); trackingTransforms.removeValue(forKey: id)
        poseHealth.removeValue(forKey: id); poseJitterBuffers.removeValue(forKey: id)
        trackingQuality = .lost
    }

    var renderSettings: StudioRenderSettings {
        var settings = StudioRenderSettings()
        settings.scene = scene
        settings.camera.setFocalLength(focalLengthMillimeters)
        settings.camera.lens.focusDistanceMeters = focusDistanceMeters
        settings.camera.lens.radialDistortionK1 = radialDistortionK1
        settings.camera.calibration = cameraCalibration
        settings.camera.worldFromCamera = cameraCalibration?.transform ?? scene.cameraWorldTransform
        if let id = selectedTrackingNodeID, let pose = trackingTransforms[id], let origin = trackingOrigins[id] {
            let baseWorldFromCamera = settings.camera.worldFromCamera
            var stageFromNode = baseWorldFromCamera * simd_inverse(origin)
            if let registration = calibrationProfile?.stageRegistration,
               registration.matches(nodeID: id, connectionID: captureConnections[id], referenceSpaceRevision: trackingReferences[id]?.revision),
               !calibrationReferenceInvalidated, trackingReferences[id]?.requiresReset == false {
                settings.camera.worldFromCamera = registration.transform * pose
                stageFromNode = registration.transform
            } else {
                settings.camera.worldFromCamera *= simd_inverse(origin)*pose
            }
            if let timeline = poseTimelines[id] {
                settings.poseAlignment = PoseCameraAlignment(sourceID: id,history: timeline,stageFromNodeWorld: stageFromNode,
                    maximumAge: qualityProfile.poseTimeoutSeconds)
            }
            // Calibration intrinsics remain active while extrinsics follow relative tracking.
            if var calibration = settings.camera.calibration {
                let m = settings.camera.worldFromCamera
                calibration.worldFromCamera = (0..<4).flatMap { [m[$0].x,m[$0].y,m[$0].z,m[$0].w] }
                settings.camera.calibration = calibration
            }
        }
        settings.profile = qualityProfile; settings.inputEncoding = inputEncoding; settings.debugView = debugView
        settings.depthOcclusionEnabled = depthOcclusionEnabled
        settings.personMatteEnabled = personMatteEnabled
        settings.chromaEnabled = chromaKeyEnabled
        settings.greenThreshold = chromaGreenThreshold
        settings.greenSoftness = chromaGreenSoftness
        settings.despillStrength = chromaDespillStrength
        settings.temporalMatteEnabled = temporalMatteEnabled; settings.temporalMatteStrength = temporalMatteStrength
        settings.depthPreviewFarMeters = depthPreviewFarMeters
        settings.compositeLUT = compositeLUT
        settings.graphics = outputGraphics
        settings.cleanPlate = cleanPlate
        settings.cleanPlateCalibrationID = calibrationProfile?.id
        settings.cleanPlateCalibrationRevision = calibrationProfile?.revision
        settings.cleanPlateFixedCamera = selectedTrackingNodeID == nil
        if let id = selectedSourceID,
           ClockFreshness.evaluate(lastAccepted: clockLastAccepted[id],now: DispatchTime.now().uptimeNanoseconds) == .current,
           let buffer = captureDepthBuffers[id], let packet = buffer.latest, let time = buffer.captureHostNanoseconds {
            settings.depthPreview = DepthPreviewInput(sourceID: id,packet: packet,capturedHostSeconds: time/1_000_000_000)
        }
        let production = mode == .live || mode == .record
        settings.requirePoseAlignment = (production || isRecording) && selectedTrackingNodeID != nil
        settings.trackingLost = (production || isRecording) &&
            (calibrationIssue != nil || (selectedTrackingNodeID != nil && trackingQuality == .lost))
        settings.protectMissingInput = production || isRecording
        return settings
    }

    var canRestoreTakeScene: Bool {
        mode != .live && mode != .record && !isRecording && !isPreparingRecording && !isFinalizingRecording
    }

    @discardableResult
    func restoreTakeScene(_ restored: StudioScene) -> Bool {
        guard canRestoreTakeScene else { return false }
        var restored = restored
        restored.id = UUID()
        scene = restored
        resetTrackingOrigin()
        return true
    }

    func loadScene(from url: URL) async {
        guard canEditSetup else { return }
        do {
            let loaded = try await Task.detached {
                if url.pathExtension.lowercased() == "glb" || url.lastPathComponent.hasSuffix(".threex.json") { return try ThreeXScene.load(url) }
                return try GLTFSceneLoader.load(url)
            }.value
            guard canEditSetup else { return }
            scene = loaded
            resetTrackingOrigin()
        }
        catch { assetImportError = error.localizedDescription }
    }

    func loadCalibration(from url: URL) async {
        guard canEditSetup else { return }
        cancelCheckerboardSolve()
        do {
            let (loaded, profile) = try await Task.detached { try CalibrationProfile.loadCameraOrProfile(url) }.value
            guard canEditSetup else { return }
            try applyCalibration(loaded, profile: profile)
        }
        catch { assetImportError = error.localizedDescription }
    }

    func restoreTakeCalibration(_ profile: CalibrationProfile) throws {
        guard canRestoreTakeScene, selectedSourceID == profile.cameraID else {
            throw StudioAssetError.invalid("Take calibration camera or operating mode")
        }
        cancelCheckerboardSolve()
        try applyCalibration(profile.camera, profile: profile)
    }

    private func applyCalibration(_ loaded: CameraCalibration, profile: CalibrationProfile?) throws {
        if profile?.stageRegistration == nil { resetTrackingOrigin() }
        if let profile, profile.revision <= (invalidatedCalibrationRevisions[profile.id] ?? 0) {
            throw StudioAssetError.invalid("calibration reference changed; provide a revalidated revision")
        }
        cameraCalibration = loaded
        calibrationProfile = profile
        focalLengthMillimeters = loaded.referenceFocalLengthMillimeters
        radialDistortionK1 = loaded.k1
        if let focus = profile?.checkerboardMeasurement?.focusDistanceMeters { focusDistanceMeters = focus }
        calibrationReferenceInvalidated = false
    }

    func clearCalibration() {
        guard canEditSetup else { return }
        cancelCheckerboardSolve()
        resetTrackingOrigin()
        cameraCalibration = nil
        calibrationProfile = nil
    }

    func solveCheckerboard(from url: URL) async {
        guard canSolveCheckerboard, let original = cameraCalibration, let sourceID = selectedSourceID else { return }
        let originalProfile = calibrationProfile
        let generation = UUID(); checkerboardGeneration = generation
        isSolvingCheckerboard = true; checkerboardError = nil
        defer { if checkerboardGeneration == generation { isSolvingCheckerboard = false; checkerboardTask = nil } }
        do {
            let task = Task.detached {
                let observation = try CheckerboardObservation.load(url)
                guard observation.cameraID == sourceID,
                      originalProfile.map({ $0.lensID == observation.lensID }) ?? true else { throw CheckerboardError.intrinsicsMismatch }
                if let reference = observation.intrinsicsReference {
                    guard originalProfile?.id == reference.id, originalProfile?.revision == reference.revision else {
                        throw CheckerboardError.intrinsicsMismatch
                    }
                }
                if let originalProfile {
                    guard originalProfile.validatedAt <= Date(), Date() < originalProfile.expiresAt else { throw CheckerboardError.intrinsicsExpired }
                }
                let solution = try CheckerboardSolver.solve(observation,intrinsics: original,now: Date())
                return (observation,solution)
            }
            checkerboardTask = task
            let (observation, solution) = try await task.value
            guard checkerboardGeneration == generation, canEditSetup,
                  selectedSourceID == sourceID, cameraCalibration == original, calibrationProfile == originalProfile else { return }
            guard observation.cameraID == sourceID else { throw CheckerboardError.intrinsicsMismatch }
            let oldRevision = max(calibrationProfile?.revision ?? 0,
                calibrationProfile.flatMap { invalidatedCalibrationRevisions[$0.id] } ?? 0)
            guard oldRevision < Int.max else { throw CheckerboardError.invalidObservation }
            let expiry = min(observation.expiresAt, originalProfile?.expiresAt ?? observation.expiresAt)
            guard Date() < expiry else { throw CheckerboardError.intrinsicsExpired }
            var profile = CalibrationProfile(schemaVersion: originalProfile?.schemaVersion ?? 1,
                id: originalProfile?.id ?? UUID(),revision: oldRevision+1,
                camera: solution.camera,cameraID: sourceID,lensID: observation.lensID,
                validatedAt: observation.measuredAt,expiresAt: expiry,
                reprojectionRMSEPixels: solution.rmsePixels,sampleCount: observation.imagePoints.count)
            profile.intrinsicsMeasurement = originalProfile?.intrinsicsMeasurement
            profile.capturedLens = originalProfile?.capturedLens
            // Solving new extrinsics invalidates the uncertainty of the previous pose.
            profile.parameterEvidence = originalProfile?.parameterEvidence?.filter {
                $0.parameter != .stageTranslationMeters && $0.parameter != .stageRotationDegrees
            }
            profile.checkerboardMeasurement = solution.measurement
            try profile.validate()
            resetTrackingOrigin()
            cameraCalibration = profile.camera; calibrationProfile = profile
            if let focus = observation.focusDistanceMeters { focusDistanceMeters = focus }
            calibrationReferenceInvalidated = false
        } catch is CancellationError { return }
        catch let error as CheckerboardError { if checkerboardGeneration == generation { checkerboardError = error } }
        catch { if checkerboardGeneration == generation { checkerboardError = .invalidObservation } }
    }

    private var stageAnchorSnapshot: (node: UUID, connection: UUID, revision: UInt64, pose: simd_float4x4)? {
        guard canEditSetup, !isSolvingCheckerboard,
              let profile = calibrationProfile, let node = selectedTrackingNodeID,
              profile.cameraID == node, profile.revision < Int.max,
              (invalidatedCalibrationRevisions[profile.id] ?? 0) < Int.max,
              let connection = captureConnections[node], let reference = trackingReferences[node], !reference.requiresReset,
              poseMotionFilters[node]?.lastRejection == nil,
              captureQualityEvents[node]?.quality == .nominal,
              let revision = reference.revision, let pose = trackingTransforms[node],
              let frame = realtimeCore.latestVideoFrame.read(), frame.quality == .nominal else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        guard profile.issue(now: Date(), sourceID: node, width: CVPixelBufferGetWidth(frame.pixelBuffer),
                height: CVPixelBufferGetHeight(frame.pixelBuffer), referenceChanged: false,
                focusDistanceMeters: focusDistanceMeters,focalLengthMillimeters: focalLengthMillimeters,
                capturedLens: frame.capturedLens) == nil,
              poseHealth[node]?.effectiveQuality(now: now,
                clock: .evaluate(lastAccepted: clockLastAccepted[node], now: now), timeoutSeconds: 0.15) == .nominal,
              StageAnchorTiming.accepts(videoHostSeconds: frame.telemetry.captured,
                poseHostNanoseconds: poseHealth[node]?.capturedHostNanoseconds, now: now) else { return nil }
        return (node, connection, revision, pose)
    }

    var canRegisterStage: Bool { stageAnchorSnapshot != nil }

    /// Operator confirms that the camera is currently at the measured stage pose
    /// stored in CameraCalibration. This is not automatic marker calibration.
    func registerStage() {
        guard let snapshot = stageAnchorSnapshot, var profile = calibrationProfile else { return }
        do {
            profile.stageRegistration = try StageRegistration.anchor(nodeID: snapshot.node, connectionID: snapshot.connection,
                referenceSpaceRevision: snapshot.revision, stageFromCamera: profile.camera.transform,
                nodeWorldFromCamera: snapshot.pose, now: Date())
            profile.revision = max(profile.revision, invalidatedCalibrationRevisions[profile.id] ?? 0) + 1
            try profile.validate()
            calibrationProfile = profile
            calibrationReferenceInvalidated = false
        } catch { assetImportError = error.localizedDescription }
    }

    func saveCalibration(to url: URL) {
        guard canEditSetup, !isSolvingCheckerboard, let profile = calibrationProfile else { return }
        do { try profile.save(to: url) }
        catch { assetImportError = error.localizedDescription }
    }

    let realtimeCore = RealtimeCore()
    let deviceRegistry = DeviceRegistry()
    let projectConfiguration = ProjectConfiguration.standard
    private(set) var activeCapturePairingCredential: CapturePairingCredential?
    private var captureNodeHost: CaptureNodeBonjourHost?
    private var captureDepthBuffers: [UUID: CaptureDepthBuffer] = [:]
    private var captureQualityEvents: [UUID: CaptureQualityEvent] = [:]
    private var nodeMotion: [UUID: NodeMotionSnapshot] = [:]
    private var nodeStatusHealth: [UUID: NodeStatusHealth] = [:]
    private(set) var nodeMonitoring: [NodeMonitoringSnapshot] = []
    private var mediaControls: [UUID: NodeMediaControl] = [:]
    private var captureControlChannels: [UUID: CaptureSecureChannel] = [:]

    var adaptiveVideoEnabled = false
    var adaptiveBandwidthBudgetMbps = 80.0
    private var adaptivePolicy = NodeVideoAdaptation()
    private var adaptiveControls: [UUID: NodeVideoQualityControl] = [:]
    private var adaptiveLoads: [UUID: NodeVideoLoad] = [:]
    private var adaptivePauseOwners: Set<UUID> = []
    private var manualMediaOverrides: Set<UUID> = []

    func canSetNodeMediaSuspended(_ suspended: Bool, nodeID: UUID) -> Bool {
        !suspended || nodeID != selectedSourceID || canChangeNodeRole
    }

    func setNodeMediaSuspended(_ suspended: Bool, nodeID: UUID) {
        requestNodeMedia(suspended, nodeID: nodeID, automatic: false)
    }

    private func requestNodeMedia(_ suspended: Bool, nodeID: UUID, automatic: Bool) {
        guard canSetNodeMediaSuspended(suspended, nodeID: nodeID),
              let channel = captureControlChannels[nodeID],
              captureConnections[nodeID] == channel.connectionID else { return }
        var control = mediaControls[nodeID] ?? NodeMediaControl()
        guard let command = control.request(suspend: suspended, now: DispatchTime.now().uptimeNanoseconds) else { return }
        if !automatic {
            adaptivePauseOwners.remove(nodeID)
            manualMediaOverrides.insert(nodeID)
        }
        do {
            try channel.sendControl(CaptureMessageEnvelope(kind: .control, payload: command))
            if automatic && suspended { adaptivePauseOwners.insert(nodeID) }
        } catch { control.fail() }
        mediaControls[nodeID] = control
        nodeMonitoring = monitoringSnapshots(now: DispatchTime.now().uptimeNanoseconds)
    }

    private func captureAdmissionBudget(now: UInt64) -> NodeAdmissionPolicy.Budget? {
        guard adaptiveVideoEnabled else { return nil }
        let budget = adaptiveBandwidthBudgetMbps.isFinite ? max(1, adaptiveBandwidthBudgetMbps) : 80
        var loadsByConnection: [UUID: NodeVideoLoad] = [:]
        var provisionalQuality: [UUID: CaptureVideoQuality] = [:]
        for (nodeID, connection) in captureConnections {
            let control = adaptiveControls[nodeID]
            let current = control?.quality ?? .standard
            let requested = control?.requested ?? current
            provisionalQuality[connection] = control?.isUncertain == true ? .standard :
                (requested.bitRate(for: .uhd60HEVC) > current.bitRate(for: .uhd60HEVC) ? requested : current)
            let recentlyChanged: Bool
            if let acknowledgedAt = control?.acknowledgedAt {
                recentlyChanged = now >= acknowledgedAt && now - acknowledgedAt < 2_000_000_000
            } else {
                recentlyChanged = false
            }
            if mediaControls[nodeID]?.readyForProduction == true, control?.requested == nil,
               control?.isUncertain != true, !recentlyChanged {
                loadsByConnection[connection] = adaptiveLoads[nodeID]
            }
        }
        return .init(bandwidthMbps: budget, sampledAt: now, loadsByConnection: loadsByConnection,
                     provisionalQualityByConnection: provisionalQuality)
    }

    private func updateAdaptiveVideo(now: UInt64) {
        let devices = deviceRegistry.devices.filter { $0.canSelectVideo && captureConnections[$0.id] != nil }
        adaptiveLoads = [:]
        for device in devices {
            adaptiveLoads[device.id] = captureNodeSources[device.id]?.loadSnapshot(now: now)
            adaptiveControls[device.id]?.expire(now: now)
        }
        let activeDevices = devices.filter { mediaControls[$0.id]?.suspended == false && adaptiveLoads[$0.id] != nil }
        let anchor = activeDevices.first { $0.id == selectedSourceID }?.id ??
            activeDevices.first { $0.role == .primaryCamera }?.id ?? activeDevices.first?.id
        let candidates = devices.map { device in
            let id = device.id
            let selected = id == selectedSourceID
            let quality = adaptiveControls[id] ?? NodeVideoQualityControl()
            let autoPaused = adaptivePauseOwners.contains(id)
            let media = mediaControls[id]
            let mayChange = (!selected || canChangeNodeRole) && (!adaptiveVideoEnabled || !manualMediaOverrides.contains(id)) &&
                media?.pending == nil && quality.requested == nil &&
                (media?.suspended == false || (autoPaused && media?.failed != true))
            return NodeVideoAdaptation.Node(id: id,
                priority: selected ? 2 : device.role == .primaryCamera ? 1 : 0,
                load: media?.suspended == false ? adaptiveLoads[id] : nil, quality: quality.quality,
                supportsQuality: captureNodeSources[id]?.supportsAdaptiveVideo == true && !quality.unavailable,
                automaticallyPaused: autoPaused && media?.suspended == true, canChange: mayChange,
                canPause: !selected && id != anchor)
        }
        let admissionBudget = captureAdmissionBudget(now: now)
        captureNodeHost?.updateAdmissionBudget(admissionBudget)
        let budget = admissionBudget?.bandwidthMbps ?? 80
        guard let action = adaptivePolicy.evaluate(now: now, enabled: adaptiveVideoEnabled,
            budgetMbps: budget, nodes: candidates) else { return }
        switch action {
        case .pause(let id): requestNodeMedia(true, nodeID: id, automatic: true)
        case .resume(let id): requestNodeMedia(false, nodeID: id, automatic: true)
        case .quality(let id, let quality):
            guard let channel = captureControlChannels[id], captureConnections[id] == channel.connectionID else { return }
            var control = adaptiveControls[id] ?? NodeVideoQualityControl()
            guard let command = control.request(quality, now: now) else { return }
            do { try channel.sendControl(CaptureMessageEnvelope(kind: .control, payload: command)) }
            catch { control.fail() }
            adaptiveControls[id] = control
        }
    }

    private(set) var admissionEvents: [NodeAdmissionEvent] = []
    let admissionLimits = NodeAdmissionPolicy.Limits.standard
    private var captureConnections: [UUID: UUID] = [:]
    var depthConfidencePercent: Double?
    var clockUncertaintyMilliseconds: Double?
    var trackingReason: CaptureQualityEvent.Reason?
    private var captureNodeSources: [UUID: CaptureNodeHEVCVideoSource] = [:]
    private var clockSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var clockSynchronizers: [UUID: CaptureClockSynchronizer] = [:]
    private var clockStatistics: [UUID: CaptureClockStatistics] = [:]
    private var clockLastAccepted: [UUID: UInt64] = [:]
    private var poseHealth: [UUID: PoseHealth] = [:]
    private var selectedTrackingNodeID: UUID?
    private var diagnosticEvents = DiagnosticsEventHistory()
    private var benchmarkSource: BenchmarkVideoSource?
    private(set) var benchmarkResult: BenchmarkResult?
    private(set) var isBenchmarkRunning = false

    func startBenchmark() {
        guard canEditSetup, !isBenchmarkRunning else { return }
        do {
            if let previous = benchmarkSource {
                realtimeCore.detach(previous.descriptor.id)
                deviceRegistry.remove(previous.descriptor.id)
                poseHealth.removeValue(forKey: previous.descriptor.id)
                trackingOrigins.removeValue(forKey: previous.descriptor.id)
                trackingTransforms.removeValue(forKey: previous.descriptor.id)
            }
            let source = try BenchmarkVideoSource()
            let id = source.descriptor.id
            source.onFrame = { [weak core = realtimeCore] frame in core?.ingest(frame, from: id) }
            source.onPose = { [weak self] pose, hostTime in
                Task { @MainActor [weak self] in
                    guard let self, self.isBenchmarkRunning, self.benchmarkSource?.descriptor.id == id else { return }
                    self.benchmarkResult?.deliveredFrames += 1
                    self.benchmarkResult?.replayedPoses += 1
                    self.benchmarkResult?.lastPose = pose
                    self.poseHealth[id] = PoseHealth(lastAcceptedNanoseconds: hostTime, quality: .nominal,
                                                    capturedHostNanoseconds: Double(hostTime))
                    var transform = matrix_identity_float4x4
                    transform.columns.3 = SIMD4(pose.translationMeters[0],pose.translationMeters[1],pose.translationMeters[2],1)
                    self.trackingTransforms[id] = transform
                    if self.trackingOrigins[id] == nil { self.trackingOrigins[id] = transform }
                }
            }
            source.onComplete = { [weak self] in
                Task { @MainActor [weak self] in
                    guard self?.isBenchmarkRunning == true, self?.benchmarkSource?.descriptor.id == id else { return }
                    self?.isBenchmarkRunning = false
                    self?.benchmarkResult?.completedAt = Date()
                    self?.benchmarkResult?.status = .completed
                    if let self { self.benchmarkResult?.measurements.append(self.realtimeCore.metrics.read()) }
                }
            }
            source.onFailure = { [weak self] error in
                Task { @MainActor [weak self] in
                    guard self?.isBenchmarkRunning == true, self?.benchmarkSource?.descriptor.id == id else { return }
                    self?.rendererStatus = .error(error.localizedDescription)
                    self?.isBenchmarkRunning = false
                    self?.benchmarkResult?.status = .failed
                }
            }
            benchmarkSource = source
            benchmarkResult = BenchmarkResult(fixture: source.fixture, startedAt: Date())
            benchmarkResult?.initialMeasurements = realtimeCore.metrics.read()
            isBenchmarkRunning = true
            deviceRegistry.register(source.descriptor, role: .secondaryCamera)
            deviceRegistry.updateState(for: id, to: .connected)
            selectSource(id)
            try realtimeCore.attach(source)
        } catch {
            isBenchmarkRunning = false
            rendererStatus = .error(error.localizedDescription)
        }
    }
    private var diagnosticsArchive: DiagnosticsArchive?
    private var archiveWriteInProgress = false
    private var archiveStarting = false
    private var archiveGeneration = UUID()
    private(set) var isArchivingDiagnostics = false
    var diagnosticsArchiveError: String?

    func startDiagnosticsArchive(to url: URL) async {
        guard diagnosticsArchive == nil, !archiveStarting else { return }
        archiveStarting = true
        let generation = archiveGeneration
        defer { archiveStarting = false }
        do {
            let archive = try DiagnosticsArchive(url: url)
            try await archive.append(diagnosticEvents.events)
            guard generation == archiveGeneration else {
                try await archive.close()
                return
            }
            diagnosticsArchive = archive
            isArchivingDiagnostics = true
        } catch { diagnosticsArchiveError = error.localizedDescription }
    }

    func stopDiagnosticsArchive() async {
        archiveGeneration = UUID()
        guard let archive = diagnosticsArchive else { return }
        diagnosticsArchive = nil
        isArchivingDiagnostics = false
        do {
            try await archive.append(diagnosticEvents.events)
            try await archive.close()
        } catch { diagnosticsArchiveError = error.localizedDescription }
    }

    private func flushDiagnosticsArchive() {
        guard let archive = diagnosticsArchive, !archiveWriteInProgress else { return }
        archiveWriteInProgress = true
        let events = diagnosticEvents.events
        Task {
            do { try await archive.append(events) }
            catch {
                diagnosticsArchiveError = error.localizedDescription
                if diagnosticsArchive === archive {
                    diagnosticsArchive = nil
                    isArchivingDiagnostics = false
                }
                try? await archive.close()
            }
            archiveWriteInProgress = false
        }
    }
    var diagnosticHistory: [DiagnosticsEventHistory.Event] { diagnosticEvents.events }
    var discardedDiagnosticEventCount: UInt64 { diagnosticEvents.discardedEventCount }
    private var poseJitterBuffers: [UUID: CapturePoseJitterBuffer] = [:]

    var activeCapturePairingCode: String? {
        activeCapturePairingCredential?.verificationCode
    }

    func startPreview() {
        realtimeCore.start()
        rendererStatus = .metalPreviewActive
    }

    func stopPreview() {
        stopLiveStream()
        finishCameraRecording()
        cancelCheckerboardSolve()
        if isBenchmarkRunning {
            isBenchmarkRunning = false
            benchmarkResult?.status = .cancelled
            benchmarkResult?.completedAt = Date()
        }
        Task { await stopDiagnosticsArchive() }
        realtimeCore.stop()
        rendererStatus = .previewStopped
    }

    /// Starts a single active pairing session and advertises the Host via Bonjour.
    /// The credential is intended for QR transfer; `activeCapturePairingCode` is
    /// the short value the operator compares on both devices before confirming.
    func startCaptureNodeHost() {
        guard captureNodeHost == nil else { return }
        do {
            let credential = try CapturePairingCredential.create()
            let host = CaptureNodeBonjourHost(credential: credential, limits: admissionLimits,
                budget: captureAdmissionBudget(now: DispatchTime.now().uptimeNanoseconds))
            admissionEvents.removeAll()
            host.onMediaControlResult = { [weak self, weak host] nodeID, connectionID, result in
                Task { @MainActor [weak self, weak host] in
                    guard let self, let host, captureNodeHost === host,
                          captureConnections[nodeID] == connectionID else { return }
                    let now = DispatchTime.now().uptimeNanoseconds
                    if result.videoQuality != nil {
                        guard var quality = adaptiveControls[nodeID] else { return }
                        let handled = quality.complete(result, now: now)
                        adaptiveControls[nodeID] = quality
                        if handled, result.accepted == true {
                            diagnosticEvents.observe(stream: .videoQuality, nodeID: nodeID, state: quality.quality.rawValue, hostTime: now)
                        }
                        recordNodeBandwidth(now: now)
                        nodeMonitoring = monitoringSnapshots(now: now)
                        return
                    }
                    guard var control = mediaControls[nodeID] else { return }
                    let accepted = control.complete(result, now: now)
                    mediaControls[nodeID] = control
                    guard accepted else { return }
                    captureNodeSources[nodeID]?.setMediaSuspended(result.suspended)
                    adaptiveLoads.removeValue(forKey: nodeID)
                    captureDepthBuffers.removeValue(forKey: nodeID)
                    realtimeCore.latestVideoFrame.setSuspended(result.suspended, sourceID: nodeID, sessionID: connectionID)
                    if adaptivePauseOwners.contains(nodeID) {
                        diagnosticEvents.observe(stream: .videoQuality, nodeID: nodeID,
                            state: result.suspended ? "adaptivePaused" : (adaptiveControls[nodeID]?.quality ?? .standard).rawValue,
                            hostTime: now)
                    }
                    if !result.suspended {
                        adaptivePauseOwners.remove(nodeID)
                        try? captureControlChannels[nodeID]?.sendControl(CaptureMessageEnvelope(kind: .control,
                            payload: CaptureNodeControlCommand(action: .requestKeyFrame)))
                    }
                    if result.suspended, adaptivePauseOwners.contains(nodeID), selectedSourceID == nodeID {
                        requestNodeMedia(false, nodeID: nodeID, automatic: true)
                    }
                    recordNodeBandwidth(now: now)
                    nodeMonitoring = monitoringSnapshots(now: now)
                }
            }
            host.onAdmissionRejected = { [weak self, weak host] hello, reason in
                Task { @MainActor [weak self, weak host] in
                    guard let self, let host, captureNodeHost === host else { return }
                    admissionEvents.append(NodeAdmissionEvent(nodeID: hello.nodeID,
                        name: String(hello.displayName.prefix(128)), reason: reason, occurredAt: Date()))
                    if admissionEvents.count > 32 { admissionEvents.removeFirst(admissionEvents.count - 32) }
                }
            }
            host.onHello = { [weak self, weak host] hello, channel, initialQuality in
                Task { @MainActor [weak self, weak host] in
                    guard let self, let host, captureNodeHost === host else { return }
                    attachCaptureNode(hello: hello, channel: channel, initialQuality: initialQuality)
                }
            }
            host.onFailure = { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.rendererStatus = .error(error.localizedDescription)
                }
            }
            host.onTelemetry = { [weak self] nodeID, connectionID, payload in
                Task { @MainActor [weak self] in
                    guard let self, captureConnections[nodeID] == connectionID else { return }
                    switch payload {
                    case .motion(let sample):
                        guard deviceRegistry.devices.first(where: { $0.id == nodeID })?.role.allowsTracking == true else { return }
                        let now = DispatchTime.now().uptimeNanoseconds
                        guard sample.isValid,
                              nodeMotion[nodeID].map({ sample.captureTimeNanoseconds > $0.sample.captureTimeNanoseconds }) ?? true,
                              ClockFreshness.evaluate(lastAccepted: clockLastAccepted[nodeID], now: now) == .current,
                              let stats = clockStatistics[nodeID],
                              let time = HostClockMapping.hostTime(nodeNanoseconds: sample.captureTimeNanoseconds,
                                offset: stats.nodeClockOffsetNanoseconds, driftPPM: stats.driftPartsPerMillion,
                                referenceHost: stats.referenceHostNanoseconds),
                              (-50_000_000...500_000_000).contains(Double(now) - time) else { return }
                        nodeMotion[nodeID] = NodeMotionSnapshot(sample: sample, capturedHostNanoseconds: time)
                    case .nodeStatus(let packet):
                        let now = DispatchTime.now().uptimeNanoseconds
                        guard let stats = clockStatistics[nodeID],
                              let captured = HostClockMapping.hostTime(nodeNanoseconds: packet.captureTimeNanoseconds,
                                offset: stats.nodeClockOffsetNanoseconds, driftPPM: stats.driftPartsPerMillion,
                                referenceHost: stats.referenceHostNanoseconds) else { return }
                        var health = nodeStatusHealth[nodeID] ?? NodeStatusHealth()
                        health.accept(packet, capturedHost: captured, now: now,
                            clock: .evaluate(lastAccepted: clockLastAccepted[nodeID], now: now))
                        nodeStatusHealth[nodeID] = health
                    case .pose(let pose):
                        guard deviceRegistry.devices.first(where: { $0.id == nodeID })?.role.allowsTracking == true else { return }
                        recordPose(pose, from: nodeID)
                    case .diagnostic(let event):
                        guard deviceRegistry.devices.first(where: { $0.id == nodeID })?.role.allowsTracking == true else { return }
                        guard captureQualityEvents[nodeID].map({ event.sequence > $0.sequence }) ?? true else { return }
                        captureQualityEvents[nodeID]=event
                        var reference=trackingReferences[nodeID] ?? TrackingReferenceState()
                        reference.observe(event.referenceSpaceRevision); trackingReferences[nodeID]=reference
                        if reference.requiresReset, calibrationProfile?.cameraID == nodeID { invalidateCalibrationReference() }
                        if event.quality == .lost || event.reason == .relocalizing {
                            poseMotionFilters[nodeID]?.interruptReacquisition()
                            poseJitterBuffers.removeValue(forKey: nodeID); poseHealth.removeValue(forKey: nodeID); poseTimelines.removeValue(forKey: nodeID)
                            if selectedTrackingNodeID == nodeID { trackingQuality = .lost }
                        }
                    }
                }
            }
            host.onDisconnected = { [weak self] nodeID, connectionID in
                Task { @MainActor [weak self] in
                    guard let self, captureConnections[nodeID] == connectionID else { return }
                    clockSyncTasks[nodeID]?.cancel(); clockSyncTasks.removeValue(forKey: nodeID)
                    clockLastAccepted.removeValue(forKey: nodeID); clockStatistics.removeValue(forKey: nodeID)
                    poseJitterBuffers.removeValue(forKey: nodeID); poseHealth.removeValue(forKey: nodeID); poseTimelines.removeValue(forKey: nodeID)
                    captureDepthBuffers.removeValue(forKey: nodeID); captureConnections.removeValue(forKey: nodeID)
                    nodeMotion.removeValue(forKey: nodeID)
                    nodeStatusHealth.removeValue(forKey: nodeID)
                    mediaControls.removeValue(forKey: nodeID); captureControlChannels.removeValue(forKey: nodeID)
                    adaptiveControls.removeValue(forKey: nodeID); adaptiveLoads.removeValue(forKey: nodeID)
                    adaptivePauseOwners.remove(nodeID); manualMediaOverrides.remove(nodeID)
                    let previous=captureQualityEvents[nodeID]
                    // No Node timestamp exists for a Host-observed disconnect.
                    captureQualityEvents[nodeID]=CaptureQualityEvent(sequence: previous?.sequence ?? 0,
                        captureTimeNanoseconds: 0, quality: .lost, reason: .disconnected,
                        referenceSpaceRevision: previous?.referenceSpaceRevision ?? 0)
                    diagnosticEvents.observe(stream: .tracking, nodeID: nodeID, state: StreamQuality.lost.rawValue,
                        hostTime: DispatchTime.now().uptimeNanoseconds)
                    recordNodeBandwidth(now: DispatchTime.now().uptimeNanoseconds)
                    if selectedSourceID == nodeID {
                        stopLiveStream()
                        finishCameraRecording()
                    }
                    realtimeCore.latestVideoFrame.endSession(sourceID: nodeID, sessionID: connectionID)
                    realtimeCore.detach(nodeID)
                    deviceRegistry.updateState(for: nodeID, to: .disconnected)
                    if selectedTrackingNodeID == nodeID { trackingQuality = .lost }
                }
            }
            try host.start()
            activeCapturePairingCredential = credential
            captureNodeHost = host
        } catch {
            rendererStatus = .error(error.localizedDescription)
        }
    }

    func stopCaptureNodeHost() {
        recordNodeBandwidth(now: DispatchTime.now().uptimeNanoseconds, hostStopping: true)
        if let selectedSourceID, captureNodeSources[selectedSourceID] != nil {
            finishCameraRecording()
            stopLiveStream()
            realtimeCore.latestVideoFrame.selectSource(nil)
            self.selectedSourceID = nil
            selectedSourceName = ""
        }
        let now = DispatchTime.now().uptimeNanoseconds
        for id in captureNodeSources.keys {
            deviceRegistry.updateState(for: id, to: .disconnected)
            diagnosticEvents.observe(stream: .clock, nodeID: id, state: ClockFreshness.unmeasured.rawValue, hostTime: now)
            diagnosticEvents.observe(stream: .tracking, nodeID: id, state: StreamQuality.lost.rawValue, hostTime: now)
            diagnosticEvents.observe(stream: .thermal, nodeID: id, state: "unmeasured", hostTime: now)
        }
        captureNodeHost?.stop()
        captureNodeHost = nil
        activeCapturePairingCredential = nil
        clockSyncTasks.values.forEach { $0.cancel() }
        clockSyncTasks.removeAll()
        clockSynchronizers.removeAll()
        clockStatistics.removeAll()
        clockLastAccepted.removeAll()
        captureDepthBuffers.removeAll(); captureQualityEvents.removeAll()
        nodeMotion.removeAll()
        nodeStatusHealth.removeAll(); nodeMonitoring.removeAll()
        mediaControls.removeAll(); captureControlChannels.removeAll()
        adaptiveControls.removeAll(); adaptiveLoads.removeAll()
        adaptivePauseOwners.removeAll(); manualMediaOverrides.removeAll()
        adaptivePolicy = NodeVideoAdaptation()
        for (id, connectionID) in captureConnections {
            realtimeCore.latestVideoFrame.endSession(sourceID: id, sessionID: connectionID)
        }
        captureConnections.removeAll()
        poseHealth.removeAll()
        poseMotionFilters.removeAll()
        poseTimelines.removeAll()
        trackingTransforms.removeAll(); trackingOrigins.removeAll(); trackingReferences.removeAll()
        selectedTrackingNodeID = nil
        trackingQuality = .lost
        poseJitterBuffers.removeAll()
        for id in captureNodeSources.keys { realtimeCore.detach(id) }
        captureNodeSources.removeAll()
    }

    func connectLocalCamera() {
        Task { [weak self] in
            guard let self else { return }
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                self.rendererStatus = .cameraAccessNotGranted
                return
            }
            do {
                let source = try MacCameraVideoSource()
                if self.deviceRegistry.containsConnectedVideoDevice(named: source.descriptor.displayName) {
                    if let existing = self.deviceRegistry.devices.first(where: {
                        $0.descriptor.displayName == source.descriptor.displayName && $0.state == .connected
                    }) { self.selectSource(existing.id) }
                    self.rendererStatus = .liveCameraPreviewActive
                    return
                }
                self.deviceRegistry.register(source.descriptor, role: .primaryCamera)
                let sourceID = source.descriptor.id
                source.onFrame = { [weak realtimeCore = self.realtimeCore] frame in
                    realtimeCore?.ingest(frame, from: sourceID)
                }
                source.onInputLoss = { [weak realtimeCore = self.realtimeCore] event in
                    realtimeCore?.latestVideoFrame.observeLocalInputLoss(event, sourceID: sourceID)
                }
                try self.realtimeCore.attach(source)
                self.deviceRegistry.updateState(for: source.descriptor.id, to: .connected)
                if self.selectedSourceID == nil { self.selectSource(sourceID) }
                self.rendererStatus = .liveCameraPreviewActive
            } catch {
                self.rendererStatus = .error(error.localizedDescription)
            }
        }
    }

    func refreshMetrics() {
        let now = DispatchTime.now().uptimeNanoseconds
        if isRecording, let id = selectedSourceID {
            realtimeCore.latestVideoFrame.observeRecordingClock(sourceID: id,
                freshness: .evaluate(lastAccepted: clockLastAccepted[id], now: now),
                uncertaintyMilliseconds: clockStatistics[id].map { ($0.roundTripNanoseconds / 2 + $0.jitterNanoseconds) / 1_000_000 })
        }
        if let health = realtimeCore.latestVideoFrame.recordingHealth {
            diagnosticEvents.observe(stream: .recordingDrops, nodeID: selectedSourceID,
                state: health.dropped > recordingDroppedFrames ? "recordingDrops" : "nominal", hostTime: now)
            diagnosticEvents.observe(stream: .recordingStorage, nodeID: selectedSourceID,
                state: health.lowStorage ? "recordingLowStorage" : health.writeDelayed ? "recordingWriteDelay" : "nominal",
                hostTime: now)
            recordingDroppedFrames = health.dropped
            recordingWriteDelayed = health.writeDelayed
            recordingSecondsRemaining = health.secondsRemaining
            if health.lowStorage {
                recordingStorageLow = true
                finishCameraRecording()
            }
        }
        if realtimeCore.latestVideoFrame.recordingFailed { finishCameraRecording() }
        realtimeCore.metrics.sampleMemory()
        for id in Array(mediaControls.keys) { mediaControls[id]?.expire(now: now) }
        updateAdaptiveVideo(now: now)
        recordNodeBandwidth(now: now)
        nodeMonitoring = monitoringSnapshots(now: now)
        if let id = selectedTrackingNodeID {
            poseRejectedCount = poseMotionFilters[id]?.rejectedCount ?? 0
            poseRejection = poseMotionFilters[id]?.lastRejection
            if ClockFreshness.evaluate(lastAccepted: clockLastAccepted[id], now: now) == .current,
               captureDepthBuffers[id]?.current(hostNow: now) != nil {
                depthConfidencePercent=captureDepthBuffers[id].map { $0.highConfidenceFraction*100 }
            } else { depthConfidencePercent=nil }
            clockUncertaintyMilliseconds=clockStatistics[id].map { ($0.roundTripNanoseconds/2+$0.jitterNanoseconds)/1_000_000 }
            trackingReason=captureQualityEvents[id]?.reason
            trackingQuality = (poseHealth[id] ?? PoseHealth()).effectiveQuality(
                now: now, clock: benchmarkSource?.descriptor.id == id ? .current : .evaluate(lastAccepted: clockLastAccepted[id], now: now),
                timeoutSeconds: qualityProfile.poseTimeoutSeconds)
            poseCaptureAgeMilliseconds = poseHealth[id]?.captureAgeMilliseconds(now: now)
        } else {
            poseRejectedCount = 0; poseRejection = nil
            trackingQuality = .lost
            poseCaptureAgeMilliseconds = nil
            depthConfidencePercent=nil; clockUncertaintyMilliseconds=nil; trackingReason=nil
        }
        let metrics = realtimeCore.metrics.read()
        refreshLiveStream()
        preflight = checkProduction()
        poseAlignmentTelemetry = metrics.poseAlignment
        temporalMatteMode = metrics.temporalMatteMode
        cleanPlateState = metrics.cleanPlateID == cleanPlate?.id ? metrics.cleanPlateState : nil
        depthPreviewTelemetry = metrics.depthPreview
        pipelineMeasurements = metrics.pipeline
        inputFormatMeasurements = metrics.inputFormats
        gpuDeadlineMissCount = metrics.gpuDeadlineMisses
        outputProtection = metrics.protection
        if isBenchmarkRunning { benchmarkResult?.measurements.append(metrics) }
        inputHealth = metrics.inputHealth
        frameRate = metrics.frameRate
        latencyMilliseconds = metrics.inputAgeMilliseconds
        gpuFrameMilliseconds = metrics.gpuFrameMilliseconds
        droppedFrameEstimate = metrics.droppedFrameEstimate
        inputColorMetadata = realtimeCore.latestVideoFrame.read()?.colorMetadata.summary ?? ""
        diagnosticEvents.observe(stream: .videoInput, state: inputHealth.rawValue, hostTime: now)
        diagnosticEvents.observe(stream: .gpu, state: metrics.gpuProtected ? "gpuOverload" : "normal", hostTime: now)
        diagnosticEvents.observe(stream: .protection, state: metrics.protection.rawValue, hostTime: now)
        for id in captureNodeSources.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            let clock = ClockFreshness.evaluate(lastAccepted: clockLastAccepted[id], now: now)
            diagnosticEvents.observe(stream: .clock, nodeID: id, state: clock.rawValue, hostTime: now)
            let quality = (poseHealth[id] ?? PoseHealth()).effectiveQuality(now: now, clock: clock,timeoutSeconds: qualityProfile.poseTimeoutSeconds)
            diagnosticEvents.observe(stream: .tracking, nodeID: id, state: quality.rawValue, hostTime: now)
            let thermal = nodeStatusHealth[id]?.current(now: now, clock: clock)?.thermalState
            diagnosticEvents.observe(stream: .thermal, nodeID: id, state: thermal?.rawValue ?? "unmeasured", hostTime: now)
        }
        flushDiagnosticsArchive()
    }

    private func recordNodeBandwidth(now: UInt64, hostStopping: Bool = false) {
        guard isRecording else { return }
        typealias Sample = CameraTakeRecorder.BandwidthHistory.Sample
        let samples: [Sample] = deviceRegistry.devices
            .filter { $0.role.allowsVideo && $0.descriptor.capabilities.contains(.video) && captureNodeSources[$0.id] != nil }
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { device in
                let id = device.id
                let state: Sample.State
                if hostStopping || captureConnections[id] == nil {
                    state = .disconnected
                } else {
                    switch mediaControls[id]?.suspended {
                    case true?: state = .paused
                    case false?: state = .streaming
                    case nil: state = .unknown
                    }
                }
                let control = adaptiveControls[id]
                return Sample(nodeID: id, name: captureNodeSources[id]?.descriptor.displayName ?? id.uuidString,
                    state: state, quality: state != .disconnected && control?.isUncertain == false ? control?.quality : nil,
                    megabitsPerSecond: state == .streaming ? adaptiveLoads[id]?.megabitsPerSecond : nil)
            }
        realtimeCore.latestVideoFrame.observeRecordingBandwidth(samples, now: now)
    }

    private func monitoringSnapshots(now: UInt64) -> [NodeMonitoringSnapshot] {
        captureNodeSources.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { id in
            guard let source = captureNodeSources[id] else { return nil }
            let clock = ClockFreshness.evaluate(lastAccepted: clockLastAccepted[id], now: now)
            let video = source.monitoringSnapshot()
            let age = clock == .current ? video.captureAgeMilliseconds(now: Double(now) / 1_000_000_000) : nil
            var motion = nodeMotion[id]
            if clock != .current || motion.map({ Double(now) - $0.capturedHostNanoseconds > 500_000_000 }) == true {
                motion = nil
            }
            if let captured = video.captured, let motionTime = motion?.capturedHostNanoseconds {
                motion?.videoOffsetMilliseconds = (motionTime / 1e9 - captured) * 1_000
            }
            return NodeMonitoringSnapshot(id: id, name: source.descriptor.displayName,
                connected: captureConnections[id] != nil, selected: selectedSourceID == id, clock: clock,
                frameAgeMilliseconds: age, decodeMilliseconds: age.map { $0 <= 500 } == true ? video.decodeMilliseconds : nil,
                poseQuality: (poseHealth[id] ?? PoseHealth()).effectiveQuality(now: now, clock: clock, timeoutSeconds: qualityProfile.poseTimeoutSeconds),
                poseAgeMilliseconds: poseHealth[id]?.captureAgeMilliseconds(now: now),
                roundTripMilliseconds: clockStatistics[id].map { $0.roundTripNanoseconds / 1_000_000 },
                jitterMilliseconds: clockStatistics[id].map { $0.jitterNanoseconds / 1_000_000 },
                trackingReason: captureQualityEvents[id]?.reason.rawValue,
                status: nodeStatusHealth[id]?.current(now: now, clock: clock), lensFrame: age.map { $0 <= 500 } == true ? video.lensFrame : nil, motion: motion, mediaControl: mediaControls[id],
                videoLoad: adaptiveLoads[id], videoQuality: adaptiveControls[id],
                automaticallyPaused: adaptivePauseOwners.contains(id) && mediaControls[id]?.suspended == true)
        }
    }

    func takeSnapshotRequest(recordingSourceID: UUID? = nil) throws -> TakeSnapshotRequest {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let profile = calibrationProfile
        try profile?.validate()
        let calibration = try profile.map { try encoder.encode($0) }
        var assets: [TakeManifest.Asset] = [.init(role: .diagnostics, relativePath: "diagnostics.json")]
        if calibration != nil { assets.append(.init(role: .calibration, relativePath: "calibration.json")) }
        let devices = deviceRegistry.devices.map { device in
            let connection: String = switch device.state {
            case .connected: "connected"
            case .connecting: "connecting"
            case .disconnected: "disconnected"
            case .failed: "failed"
            }
            return TakeProvenance.Device(id: device.id, name: device.descriptor.displayName,
                capabilities: device.descriptor.capabilities.map(\.rawValue).sorted(),
                role: device.role.rawValue, connection: connection)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        let provenance = TakeProvenance(kind: .configurationSnapshot, software: .current, devices: devices,
            calibration: profile.map { .init(id: $0.id, revision: $0.revision, cameraID: $0.cameraID, relativePath: "calibration.json") },
            plugins: recordingSourceID.map { realtimeCore.recordingPlugins(for: $0) })
        let manifest = TakeManifest(id: UUID(), name: "VPX Snapshot", createdAt: Date(), configuration: projectConfiguration,
            assets: assets, provenance: provenance)
        try manifest.validate()
        return TakeSnapshotRequest(manifest: manifest, diagnostics: try encoder.encode(diagnosticsReport()), calibration: calibration)
    }

    func diagnosticsReport() -> DiagnosticsReport {
        let now = DispatchTime.now().uptimeNanoseconds
        let cameraTransform = renderSettings.camera.worldFromCamera
        return DiagnosticsReport(
            schemaVersion: DiagnosticsReport.currentSchemaVersion, capturedAt: Date(), configuration: projectConfiguration,
            sourceName: selectedSourceName, metrics: realtimeCore.metrics.read(),
            clockOffsetMilliseconds: clockOffsetMilliseconds,
            networkRoundTripMilliseconds: networkRoundTripMilliseconds,
            networkJitterMilliseconds: networkJitterMilliseconds,
            clockDriftPartsPerMillion: clockDriftPartsPerMillion,
            nodes: captureNodeSources.keys.sorted(by: { $0.uuidString < $1.uuidString }).map { id in
                let stats = clockStatistics[id]
                let last = clockLastAccepted[id]
                return .init(nodeID: id,
                    freshness: .evaluate(lastAccepted: last, now: now),
                    sampleAgeMilliseconds: last.flatMap { now >= $0 ? Double(now - $0) / 1_000_000 : nil },
                    offsetMilliseconds: stats.map { $0.nodeClockOffsetNanoseconds / 1_000_000 },
                    roundTripMilliseconds: stats.map { $0.roundTripNanoseconds / 1_000_000 },
                    jitterMilliseconds: stats.map { $0.jitterNanoseconds / 1_000_000 },
                    driftPartsPerMillion: stats?.driftPartsPerMillion,
                    poseQuality: (poseHealth[id] ?? PoseHealth()).effectiveQuality(
                        now: now, clock: .evaluate(lastAccepted: last, now: now),timeoutSeconds: qualityProfile.poseTimeoutSeconds),
                    poseAgeMilliseconds: poseHealth[id]?.lastAcceptedNanoseconds.flatMap {
                        now >= $0 ? Double(now - $0) / 1_000_000 : nil
                    },
                    poseCaptureAgeMilliseconds: poseHealth[id]?.captureAgeMilliseconds(now: now),
                    clockUncertaintyMilliseconds: stats.map { ($0.roundTripNanoseconds/2+$0.jitterNanoseconds)/1_000_000 },
                    trackingReason: captureQualityEvents[id]?.reason.rawValue,
                    depthHighConfidenceFraction: captureDepthBuffers[id].flatMap {
                        var buffer=$0
                        return buffer.current(hostNow: now) == nil ? nil : buffer.highConfidenceFraction
                    },
                    poseRejectedCount: poseMotionFilters[id]?.rejectedCount,
                    poseRejection: poseMotionFilters[id]?.lastRejection?.rawValue)
            },
            events: diagnosticEvents.events,
            discardedEventCount: diagnosticEvents.discardedEventCount,
            benchmark: benchmarkResult,
            renderConfiguration: RenderConfiguration(sceneName: scene.name,sceneID: scene.id,calibration: cameraCalibration,
                qualityProfile: qualityProfile,inputEncoding: inputEncoding,debugView: debugView,
                focalLengthMillimeters: focalLengthMillimeters,
                radialDistortionK1: radialDistortionK1,
                cameraWorldFromCamera: (0..<4).flatMap { [cameraTransform[$0].x,cameraTransform[$0].y,cameraTransform[$0].z,cameraTransform[$0].w] },
                focusDistanceMeters: focusDistanceMeters,
                chromaEnabled: chromaKeyEnabled,greenThreshold: chromaGreenThreshold,greenSoftness: chromaGreenSoftness,
                despillStrength: chromaDespillStrength,
                temporalMatteEnabled: temporalMatteEnabled,temporalMatteStrength: temporalMatteStrength,
                depthPreviewFarMeters: depthPreviewFarMeters, personMatteEnabled: personMatteEnabled,
                depthOcclusionEnabled: depthOcclusionEnabled),
            calibrationProfile: calibrationProfile, calibrationIssue: calibrationIssue,
            nodeMonitoring: monitoringSnapshots(now: now),
            admissionLimits: admissionLimits, admissionEvents: admissionEvents
        )
    }

    private func attachCaptureNode(hello: CaptureNodeHello, channel: CaptureSecureChannel,
                                   initialQuality: CaptureVideoQuality?) {
        if selectedSourceID == hello.nodeID, captureConnections[hello.nodeID] != nil { finishCameraRecording() }
        nodeMotion.removeValue(forKey: hello.nodeID)
        nodeStatusHealth.removeValue(forKey: hello.nodeID)
        let connectionID=channel.connectionID
        mediaControls[hello.nodeID] = NodeMediaControl()
        adaptiveControls[hello.nodeID] = initialQuality.map { NodeVideoQualityControl(initialQuality: $0) }
        adaptiveLoads.removeValue(forKey: hello.nodeID)
        adaptivePauseOwners.remove(hello.nodeID); manualMediaOverrides.remove(hello.nodeID)
        captureControlChannels[hello.nodeID] = channel
        captureConnections[hello.nodeID]=connectionID
        captureDepthBuffers.removeValue(forKey: hello.nodeID); captureQualityEvents.removeValue(forKey: hello.nodeID)
        // A new connection owns a new decoder and jitter buffer. Invalidate
        // the mailbox token before draining the previous decoder's callbacks.
        realtimeCore.latestVideoFrame.beginSession(sourceID: hello.nodeID, sessionID: connectionID)
        realtimeCore.detach(hello.nodeID)
        let source = CaptureNodeHEVCVideoSource(hello: hello)
        source.onFrame = { [weak core = realtimeCore] frame in
            core?.ingest(frame, from: hello.nodeID, sessionID: connectionID)
        }
        source.onFailure = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, captureConnections[hello.nodeID] == connectionID else { return }
                deviceRegistry.updateState(for: hello.nodeID, to: .failed(error.localizedDescription))
            }
        }
        do {
            try realtimeCore.attach(source)
            let defaultRole: DeviceRole = deviceRegistry.devices.contains { $0.role == .primaryCamera && $0.canSelectVideo }
                ? .secondaryCamera : .primaryCamera
            deviceRegistry.register(source.descriptor, role: defaultRole)
            captureNodeSources[hello.nodeID] = source
        } catch {
            realtimeCore.latestVideoFrame.endSession(sourceID: hello.nodeID, sessionID: connectionID)
            channel.cancel()
            deviceRegistry.register(source.descriptor, role: .primaryCamera)
            deviceRegistry.updateState(for: hello.nodeID, to: .failed(error.localizedDescription))
            return
        }

        channel.onVideoFrame = { [weak source, weak channel] frame in
            guard hello.capabilities.contains(.video) else { channel?.cancel(); return }
            do {
                try source?.receive(frame)
            } catch {
                source?.onFailure?(error)
            }
        }
        source.onKeyFrameNeeded = { [weak channel] in
            try? channel?.sendControl(CaptureMessageEnvelope(kind: .control,
                payload: CaptureNodeControlCommand(action: .requestKeyFrame)))
        }
        source.setVideoAllowedByRole(deviceRegistry.devices.first(where: { $0.id == hello.nodeID })?.role.allowsVideo == true)
        channel.onDepthPacket = { [weak self] packet in
            Task { @MainActor [weak self] in
                guard let self, captureConnections[hello.nodeID] == connectionID, hello.capabilities.contains(.depth),
                      deviceRegistry.devices.first(where: { $0.id == hello.nodeID })?.role.allowsVideo == true,
                      mediaControls[hello.nodeID]?.suspended != true,
                      let clock=clockStatistics[hello.nodeID],
                      ClockFreshness.evaluate(lastAccepted: clockLastAccepted[hello.nodeID], now: DispatchTime.now().uptimeNanoseconds) == .current else { return }
                var buffer=captureDepthBuffers[hello.nodeID] ?? CaptureDepthBuffer()
                buffer.receive(packet, clock: clock, hostNow: DispatchTime.now().uptimeNanoseconds)
                captureDepthBuffers[hello.nodeID]=buffer
            }
        }
        channel.onClockReply = { [weak self] reply in
            let hostReceiveNanoseconds = DispatchTime.now().uptimeNanoseconds
            let exchange = CaptureClockExchange(
                hostSendNanoseconds: reply.hostSendNanoseconds,
                nodeReceiveNanoseconds: reply.nodeReceiveNanoseconds,
                nodeSendNanoseconds: reply.nodeSendNanoseconds,
                hostReceiveNanoseconds: hostReceiveNanoseconds
            )
            Task { @MainActor [weak self] in
                guard self?.captureConnections[hello.nodeID] == connectionID else { return }
                self?.recordClockExchange(exchange, for: hello.nodeID)
            }
        }
        startClockSync(for: hello.nodeID, channel: channel)
        deviceRegistry.updateState(for: hello.nodeID, to: .connected)
        if selectedSourceID == nil, let preferred = deviceRegistry.preferredVideoSource { selectSource(preferred) }
    }

    private static func streamQuality(for quality: CaptureTrackingQuality) -> StreamQuality {
        switch quality {
        case .nominal: .nominal
        case .degraded, .limited: .degraded
        case .lost: .lost
        }
    }

    private func startClockSync(for nodeID: UUID, channel: CaptureSecureChannel) {
        if calibrationProfile?.cameraID == nodeID { invalidateCalibrationReference() }
        clockSyncTasks[nodeID]?.cancel()
        let now = DispatchTime.now().uptimeNanoseconds
        diagnosticEvents.observe(stream: .clock, nodeID: nodeID, state: ClockFreshness.unmeasured.rawValue, hostTime: now)
        diagnosticEvents.observe(stream: .tracking, nodeID: nodeID, state: StreamQuality.lost.rawValue, hostTime: now)
        captureNodeSources[nodeID]?.resetClockModel()
        clockLastAccepted.removeValue(forKey: nodeID)
        clockStatistics.removeValue(forKey: nodeID)
        clockSynchronizers.removeValue(forKey: nodeID)
        poseMotionFilters.removeValue(forKey: nodeID)
        poseTimelines.removeValue(forKey: nodeID)
        poseJitterBuffers.removeValue(forKey: nodeID)
        poseHealth.removeValue(forKey: nodeID); poseTimelines.removeValue(forKey: nodeID)
        trackingTransforms.removeValue(forKey: nodeID); trackingOrigins.removeValue(forKey: nodeID); trackingReferences.removeValue(forKey: nodeID)
        clockSyncTasks[nodeID] = Task { [weak channel] in
            while !Task.isCancelled {
                let probe = CaptureClockProbe(
                    hostSendNanoseconds: DispatchTime.now().uptimeNanoseconds
                )
                try? channel?.sendClockProbe(probe)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func recordClockExchange(_ exchange: CaptureClockExchange, for nodeID: UUID) {
        var synchronizer = clockSynchronizers[nodeID] ?? CaptureClockSynchronizer()
        guard let result = try? synchronizer.record(exchange) else { return }
        clockSynchronizers[nodeID] = synchronizer
        guard result.wasAccepted else { return }
        guard CaptureSynchronizationPolicy().accepts(result.statistics) else {
            poseTimelines.removeValue(forKey: nodeID)
            poseMotionFilters[nodeID]?.interruptReacquisition()
            clockLastAccepted.removeValue(forKey: nodeID)
            captureNodeSources[nodeID]?.resetClockModel()
            poseJitterBuffers.removeValue(forKey: nodeID); captureDepthBuffers.removeValue(forKey: nodeID)
            if selectedTrackingNodeID == nodeID { trackingQuality = .lost }
            return
        }
        clockLastAccepted[nodeID] = exchange.hostReceiveNanoseconds
        clockOffsetMilliseconds = result.statistics.nodeClockOffsetNanoseconds / 1_000_000
        networkRoundTripMilliseconds = result.statistics.roundTripNanoseconds / 1_000_000
        networkJitterMilliseconds = result.statistics.jitterNanoseconds / 1_000_000
        clockDriftPartsPerMillion = result.statistics.driftPartsPerMillion
        clockStatistics[nodeID] = result.statistics
        captureNodeSources[nodeID]?.updateClockModel(result.statistics)
    }

    private func recordPose(_ pose: CapturePosePacket, from nodeID: UUID) {
        if let event=captureQualityEvents[nodeID], event.quality == .lost || event.reason == .relocalizing {
            return
        }
        var reference = trackingReferences[nodeID] ?? TrackingReferenceState()
        reference.observe(pose.referenceSpaceRevision)
        trackingReferences[nodeID] = reference
        if reference.requiresReset {
            if calibrationProfile?.cameraID == nodeID { invalidateCalibrationReference() }
            poseJitterBuffers.removeValue(forKey: nodeID); poseHealth.removeValue(forKey: nodeID); poseTimelines.removeValue(forKey: nodeID)
            if selectedTrackingNodeID == nodeID { trackingQuality = .lost }
            return
        }
        guard ClockFreshness.evaluate(lastAccepted: clockLastAccepted[nodeID], now: DispatchTime.now().uptimeNanoseconds) == .current,
              let statistics = clockStatistics[nodeID] else {
            poseMotionFilters[nodeID]?.interruptReacquisition()
            poseJitterBuffers.removeValue(forKey: nodeID)
            poseHealth.removeValue(forKey: nodeID); poseTimelines.removeValue(forKey: nodeID)
            if selectedTrackingNodeID == nodeID { trackingQuality = .lost }
            return
        }
        var buffer = poseJitterBuffers[nodeID] ?? CapturePoseJitterBuffer(maximumAgeNanoseconds: qualityProfile.poseTimeoutSeconds*1_000_000_000)
        if buffer.maximumAgeNanoseconds != qualityProfile.poseTimeoutSeconds*1_000_000_000 {
            buffer = CapturePoseJitterBuffer(maximumAgeNanoseconds: qualityProfile.poseTimeoutSeconds*1_000_000_000)
        }
        buffer.enqueue(
            pose,
            nodeClockOffsetNanoseconds: statistics.nodeClockOffsetNanoseconds,
            clockDriftPartsPerMillion: statistics.driftPartsPerMillion,
            referenceHostNanoseconds: statistics.referenceHostNanoseconds
        )
        if let ready = buffer.dequeueLatestReady(hostNowNanoseconds: DispatchTime.now().uptimeNanoseconds) {
            var filter = poseMotionFilters[nodeID] ?? PoseMotionFilter()
            let measurement = filter.accept(ready)
            poseMotionFilters[nodeID] = filter
            guard let measurement else {
                poseJitterBuffers[nodeID] = buffer
                return
            }
            let t = ready.translationMeters, r = ready.rotationQuaternion
            let rotationLength = r.count == 4 ? simd_length(SIMD4(r[0],r[1],r[2],r[3])) : 0
            let validPose = t.count == 3 && r.count == 4 && (t+r).allSatisfy(\.isFinite) && rotationLength.isFinite && rotationLength > 0.001
            let quality = validPose ? Self.streamQuality(for: ready.quality) : .lost
            poseHealth[nodeID] = PoseHealth(lastAcceptedNanoseconds: DispatchTime.now().uptimeNanoseconds, quality: quality,
                capturedHostNanoseconds: HostClockMapping.hostTime(nodeNanoseconds: ready.captureTimeNanoseconds,
                    offset: statistics.nodeClockOffsetNanoseconds, driftPPM: statistics.driftPartsPerMillion,
                    referenceHost: statistics.referenceHostNanoseconds))
            if selectedTrackingNodeID == nodeID { trackingQuality = quality }
            if quality != .lost, validPose {
                let transform = measurement.transform
                if let time = poseHealth[nodeID]?.capturedHostNanoseconds {
                    var timeline = poseTimelines[nodeID] ?? PoseTimeline()
                    timeline.append(time: time/1_000_000_000,transform: transform,nominal: quality == .nominal)
                    poseTimelines[nodeID] = timeline
                }
                trackingTransforms[nodeID] = transform
                if trackingOrigins[nodeID] == nil { trackingOrigins[nodeID] = transform }
            }
        }
        poseJitterBuffers[nodeID] = buffer
    }
}
