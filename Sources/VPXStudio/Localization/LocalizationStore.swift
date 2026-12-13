import Foundation
import VPXCaptureProtocol
import Observation

enum LocalizationKey: String {
    case preflight, preflightInput, preflightStale, preflightProfile, preflightClock, preflightTracking, preflightAlignment
    case preflightPreview, preflightInterrupted, modeLocked, programDraftHelp, projectTarget, preflightReady
    case studioGraphics, graphicTitle, graphicBackground, removeGraphic, graphicHorizontal, graphicVertical, graphicSize
    case graphicSVGHelperUnavailable
    case graphicsPreview, graphicsProgram, graphicsDraft, graphicsProgramCurrent, graphicsTake, graphicsTakeLocked, graphicsTakeHelp
    case graphicOpacity, showGraphic, hideGraphic, raiseGraphic, lowerGraphic, replaceGraphic, graphicsMemoryLimit, graphicLoadFailed
    case calibrationLensMetadataUnavailable, calibrationCapturedLensMismatch
    case takeIndexedFrame, takeFrameIndexError
    case restoreTakeScene, restoreTakeCalibration, takeAssetRestoreFailed
    case recordingStorage, recordingLowStorage, recordingDrops, recordingWriteDelay, recordingRemaining
    case recordComposite10Bit
    case recordCamera10Bit
    case recordCompositeAudio
    case recordCamera, finalizingTake, recordingFailed, takeSaved
    case playTakeAsset, takePreparingPlayback, takePlaybackFailed
    case takeLocalInputDrops, takeLocalDiscontinuities, takeLocalUnknownLoss
    case takeClockSamples, takeClockCurrent, takeClockStale, takeClockUnmeasured, takeClockPeak
    case restoreTakeCompositeSettings
    case takeLUTAsset, restoreTakeLUT
    case loadCompositeLUT, clearCompositeLUT, takeLUTApplied, takeLUTNotApplied
    case takeColorPolicy, takeColorApplied
    case takePlugins, takePluginsNone, takePluginsUnknown
    case takeWrittenFrames, takeRecorderDrops, takeInputSequenceGaps, takeInputSequenceGapsHelp
    case saveTakeSnapshot, takeConfigurationSnapshot, takeDevices, takeProvenanceUnknown
    case takeIntegrity, openTake, recheckTake, takeChecking, takeReadFailed, takeIntegrityFailed
    case takeVerified, takeUnverified, takeMissing, takeModified, takeUnreadable
    case takeAssetRole, takeAssetPath, takeAssetStatus, takeCamera, takeAudio
    case nodeMediaProductionBlocked, pauseNodeMedia, resumeNodeMedia, nodeMediaPending, nodeMediaFailed, nodeMediaPaused
    case admissionBandwidthBudget, admissionDecoderBudget, admissionTransportBacklog
    case admissionLimits, admissionNodeLimit, admissionVideoLimit, admissionIdentityChanged, admissionCapabilitiesChanged
    case nodeMonitor, nodeFrameAge, nodeBattery, nodeThermal, nodeCapture, nodeSending, nodeIdle
    case nodeThermalNominal, nodeThermalFair, nodeThermalSerious, nodeThermalCritical
    case calibrationLensMismatch
    case calibrationExtrinsicsMissing, checkerboardIntrinsicRMSE, checkerboardViewCount
    case checkerboardIntrinsicsExpired
    case solveCheckerboard, checkerboardHelp, checkerboardSolving, checkerboardInvalid, checkerboardIntrinsicsMismatch, checkerboardDegenerate, checkerboardResidualRejected, checkerboardMaximumResidual, checkerboardMeasured
    case takeExportSyncedMovie, takeExportSyncedMovieFailed
    case captureCleanPlate, captureCleanPlateHelp, clearCleanPlate, restoreCleanPlate, cleanPlateAsset
    case cleanPlateComparison, cleanPlateComparisonHelp
    case keyComparison, keyComparisonFailed, takeRecordedComposite
    case cleanPlateMatched, cleanPlateBackgroundMismatch, cleanPlateConfigurationMismatch, cleanPlateUnavailable
    case takePlayFullRecomposition, takeFullRecompositionHelp
    case takeExportRecomposition, takeExportRecompositionHelp, takeCancelRecompositionExport
    case takePreviewRecomposition, takePreviewRecompositionHelp, takeRecompositionFailed
    case takeOriginalFrames
    case takeRecompositionAssets, takeRecompositionAssetsHelp
    case takeImportAudio, takeSaveAudioSync
    case takeAuditionAudio, takeOriginalAudio, takeAuditionOffset
    case takeAudioTiming, takeAudioStartOffset, takeAudioEndOffset, takeAudioOverlap
    case takeDepthSourceFrame, takeDepthOffset, takeDepthNearbyFrame, takeDepthFrameMatchUnknown
    case takePreviewAuxiliary, takePreviewAuxiliaryFailed, takeCloseAuxiliary, takeDepthScale
    case takeOcclusionRateHelp, takeOcclusionJump, takeOcclusionJumpHelp
    case takeOcclusionDisabled, takeOcclusionMissing, takeOcclusionMismatch, takeOcclusionUnavailable
    case takeOcclusionApplied, takeOcclusionLowConfidence, takeOcclusionNoChange
    case depthOcclusion, depthOcclusionHelp
    case personMatte, personMatteHelp
    case trimapPass, trimapHelp
    case lensComparisonPass, lensComparisonHelp, colorComparisonPass, colorComparisonHelp
    case depthSameARKitFrame
    case depthPass, depthConfidencePass, depthPreviewHelp, depthPreviewFar, depthPreviewMissing, depthPreviewAge
    case temporalMatte, temporalMatteHelp, temporalMatteStrength, temporalMatteDisabled, temporalMatteReset, temporalMatteBlend, temporalMatteReuse
    case posePreviewPass, posePreviewUnavailable, posePreviewFrame
    case poseAlignment, poseAlignmentUnavailable, poseMeasured, poseInterpolated, posePredicted, posePredictionHorizon, posePredictionPositionError, posePredictionRotationError
    case registerStage, registerStageHelp, stageRegistrationMissing, saveCalibration, stageAnchoredAt
    case poseRejected, poseMalformed, poseUnavailable, poseReordered, poseMotionRejected, poseReacquiring
    case copyCameraID
    case calibrationParameterEvidenceMissing, calibrationParameterEstimated, calibrationParameterUncertainty
    case calibrationReady, calibrationMissing, calibrationEstimated, calibrationExpired, calibrationFuture, calibrationResidual, calibrationCameraMismatch, calibrationFormatMismatch, calibrationReferenceChanged, calibrationRMSE, calibrationValidated
    case depthConfidence, clockUncertainty, trackingReason
    case qualityNormal, qualityInitializing, qualityExcessiveMotion, qualityInsufficientFeatures, qualityRelocalizing, qualityInterrupted, qualityInterruptionEnded, qualityFailed, qualityDisconnected, qualityMotionUnavailable
    case videoInputStale
    case exportDiagnostics, diagnosticsExportFailed
    case archiveDiagnostics, stopArchive
    case runBenchmark
    case loadScene, loadCalibration, assetImportFailed, focusDistance, qualityProfile, liveFast, liveQuality, reviewCinema
    case clearCalibration
    case resetTrackingOrigin
    case inputEncoding, automaticInput, linearInput, debugPass, compositePass, scenePass, videoPass, mattePass
    case outputProtection, trackingProtection, gpuProtection, unknownInputColor, unsupportedInputFormat
    case formatMeasurements, importBudget, conversionBudget, conversionDuration, budgetMisses
    case pipelineMeasurements, captureReceive, receiveDecode, decodeDuration, renderWait, textureImport
    case captureEncode, networkTransport
    case presentationDelay, capturePresent, poseCaptureAge, residentMemory, knownCopies, bufferReuse, surfaceReuse
    case diagnosticsHistory, noEvents, close, discardedEvents, clock
    case stateCurrent, stateStale, stateUnmeasured, stateLost, stateDegraded, stateEstimated
    case build, calibrate, rehearse, live, record, review
    case mode, stop, sources, iphoneCaptureNode, professionalVideoInput, externalTracking
    case connectLocalCamera, chromaKey, monitor, renderer, tracking, frameRate, latency, gpuFrameTime, droppedFrames, focalLength, inputColor, radialDistortion, videoProfile, stageSpace, clockOffset, networkRTT, networkJitter, clockDrift
    case liveStream, startLiveStream, stopLiveStream, liveStreamServer, liveStreamKey
    case liveStreamPublishing, liveStreamConnecting, liveStreamDropped, liveStreamRequiresLive
    case liveStreamPlainRTMP, liveStreamInvalidDestination, liveStreamTransportUnavailable
    case liveStreamTransportFailed, liveStreamStalled, liveStreamEncoderFailed
    case liveStreamMicrophoneUnavailable, liveStreamMicrophoneDenied
    case ready, recording, metalFrameGraph, greenThreshold, edgeSoftness
    case despillStrength, despillStrengthHelp
    case takeBandwidthHistory, takeBandwidthOmitted, takeBandwidthStreaming
    case adaptiveVideo, adaptiveBandwidthBudget, adaptiveVideoRate, adaptiveDecodeWork, adaptiveVideoQuality
    case adaptiveProductionBlocked, adaptiveVideoStandard, adaptiveVideoReduced, adaptiveVideoMinimum, adaptiveVideoUnavailable
    case nodeRole, secondaryCamera, trackerOnly, monitorOnly
    case language, appearance, system, light, dark, noInput, noConnectedDevices, connecting, connected, disconnected, primaryCamera
    case startIPhonePairing, pairIPhone, scanQRCode, verificationCode, pairingInstructions, stopPairing
    case preparingMetalRenderer, metalPreviewActive, previewStopped, cameraAccessNotGranted, liveCameraPreviewActive
}

struct LanguageOption: Identifiable {
    let id: String
    let name: String
}

private struct LocalizationCatalog: Decodable {
    struct Language: Decodable, Identifiable {
        let id: String
        let name: String
        let translations: [String: String]
    }

    let languages: [Language]
}

/// Runtime-localizable catalog. Adding a language only requires adding one
/// language object to LocalizationCatalog.json; source code does not need a new enum case.
@MainActor @Observable
final class LocalizationStore {
    private let catalog: LocalizationCatalog

    var selectedLanguageID: String {
        didSet { UserDefaults.standard.set(selectedLanguageID, forKey: "language") }
    }

    var languages: [LanguageOption] {
        catalog.languages.map { LanguageOption(id: $0.id, name: $0.name) }
    }

    init() {
        catalog = Self.loadCatalog()
        let saved = UserDefaults.standard.string(forKey: "language") ?? ""
        selectedLanguageID = catalog.languages.contains(where: { $0.id == saved })
            ? saved
            : (Locale.current.language.languageCode?.identifier == "ja" ? "ja" : "en")
        if !catalog.languages.contains(where: { $0.id == selectedLanguageID }) {
            selectedLanguageID = catalog.languages.first?.id ?? "en"
        }
    }

    func text(_ key: LocalizationKey) -> String {
        let selected = catalog.languages.first(where: { $0.id == selectedLanguageID })
        let english = catalog.languages.first(where: { $0.id == "en" })
        return selected?.translations[key.rawValue]
            ?? english?.translations[key.rawValue]
            ?? key.rawValue
    }

    func trackingReason(_ reason: CaptureQualityEvent.Reason) -> String {
        let key: LocalizationKey = switch reason {
        case .normal: .qualityNormal
        case .initializing: .qualityInitializing
        case .excessiveMotion: .qualityExcessiveMotion
        case .insufficientFeatures: .qualityInsufficientFeatures
        case .relocalizing: .qualityRelocalizing
        case .interrupted: .qualityInterrupted
        case .interruptionEnded: .qualityInterruptionEnded
        case .failed: .qualityFailed
        case .disconnected: .qualityDisconnected
        case .motionUnavailable: .qualityMotionUnavailable
        }
        return text(key)
    }

    private static func loadCatalog() -> LocalizationCatalog {
        guard let url = Bundle.module.url(forResource: "LocalizationCatalog", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(LocalizationCatalog.self, from: data) else {
            return LocalizationCatalog(languages: [])
        }
        return catalog
    }
}
