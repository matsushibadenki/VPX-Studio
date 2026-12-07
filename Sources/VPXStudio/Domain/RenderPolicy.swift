import Foundation

enum LiveQualityProfile: String, CaseIterable, Codable {
    case liveFast, liveQuality, reviewCinema
    var framesPerSecond: Double { self == .reviewCinema ? 15 : 60 }
    var inputTimeoutSeconds: Double { self == .reviewCinema ? 2 : self == .liveQuality ? 0.25 : 0.5 }
    var poseTimeoutSeconds: Double { self == .reviewCinema ? 2 : self == .liveQuality ? 0.15 : 0.5 }
    var gpuBudgetMilliseconds: Double { 1000/framesPerSecond }
    var textureImportBudgetMilliseconds: Double { 2 }
    var conversionBudgetMilliseconds: Double { self == .reviewCinema ? 16 : 4 }
}

enum SDRInputEncoding: String, CaseIterable, Codable {
    case automatic, sRGB, rec709, linear
    @MainActor func displayName(_ localization: LocalizationStore) -> String {
        switch self {
        case .automatic: localization.text(.automaticInput)
        case .sRGB: "sRGB"
        case .rec709: "Rec.709"
        case .linear: localization.text(.linearInput)
        }
    }

    var shaderCode: UInt32 { switch self { case .automatic: 0; case .sRGB: 1; case .rec709: 2; case .linear: 3 } }
    func resolved(for metadata: VideoColorMetadata) -> Self? {
        if self != .automatic { return self }
        guard metadata.colorPrimaries == "ITU_R_709_2" else { return nil }
        switch metadata.transferFunction {
        case "sRGB": return .sRGB
        case "ITU_R_709_2": return .rec709
        case "Linear": return .linear
        default: return nil
        }
    }
}

enum CompositeDebugView: String, CaseIterable, Codable { case composite, scene, video, matte, depth, depthConfidence
    case lensCorrection, colorConversion, pose, trimap, cleanPlate, keyComparison
}
enum OutputProtection: String, Codable { case normal, inputLost, trackingLost, poseUnaligned, gpuOverload, unknownColor, unsupportedFormat }

struct ChromaKeySettings: Codable, Equatable, Sendable {
    static let defaultDespillStrength: Float = 1
    static let despillRange: ClosedRange<Float> = 0...1

    let enabled: Bool
    let greenThreshold: Float
    let greenSoftness: Float
    let despillStrength: Float

    var isValid: Bool {
        (0.02...0.45).contains(greenThreshold) &&
            (0.01...0.45).contains(greenSoftness) &&
            Self.despillRange.contains(despillStrength)
    }
}

struct RenderConfiguration: Codable {
    let sceneName: String
    let sceneID: UUID
    let calibration: CameraCalibration?
    let qualityProfile: LiveQualityProfile
    let inputEncoding: SDRInputEncoding
    let debugView: CompositeDebugView
    let focalLengthMillimeters: Float
    let radialDistortionK1: Float
    let cameraWorldFromCamera: [Float]
    let focusDistanceMeters: Float
    let chromaEnabled: Bool
    let greenThreshold: Float
    let greenSoftness: Float
    var despillStrength: Float?
    var temporalMatteEnabled: Bool?
    var temporalMatteStrength: Float?
    var depthPreviewFarMeters: Float?
    var personMatteEnabled: Bool?
    var depthOcclusionEnabled: Bool?

    var chromaKey: ChromaKeySettings {
        .init(enabled: chromaEnabled, greenThreshold: greenThreshold, greenSoftness: greenSoftness,
              despillStrength: despillStrength ?? ChromaKeySettings.defaultDespillStrength)
    }

    var canRestoreCompositeSettings: Bool {
        chromaKey.isValid && (temporalMatteStrength.map { (0...0.8).contains($0) } ?? true)
    }
}

extension OutputProtection {
    var localizationKey: LocalizationKey {
        switch self {
        case .normal: .stateCurrent
        case .inputLost: .videoInputStale
        case .trackingLost: .trackingProtection
        case .poseUnaligned: .poseAlignmentUnavailable
        case .gpuOverload: .gpuProtection
        case .unknownColor: .unknownInputColor
        case .unsupportedFormat: .unsupportedInputFormat
        }
    }
}

struct GPUDeadlineMonitor {
    private(set) var isProtected = false
    private var late = 0
    private var healthy = 0
    mutating func record(milliseconds: Double, budget: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        if milliseconds > budget {
            late += 1; healthy = 0
            if late >= 3 { isProtected = true }
        } else {
            late = 0; healthy += 1
            if healthy >= 10 { isProtected = false }
        }
    }
}

struct TrackingReferenceState {
    private(set) var revision: UInt64?
    private(set) var requiresReset = false
    mutating func observe(_ next: UInt64) {
        if let revision, revision != next { requiresReset = true }
        revision = next
    }
    mutating func reset() { requiresReset = false }
}
