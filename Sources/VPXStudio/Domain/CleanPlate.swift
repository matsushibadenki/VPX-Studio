import CoreMedia
import CoreVideo
import Foundation
import VPXCaptureProtocol

/// A raw reference from the selected camera, normalized with the same Metal pass as live video.
struct CleanPlate: Sendable {
    static let path = "clean-plate.vpx"
    static let maximumAssetSize = 8192 * 8192 * 4 + 65_536

    enum State: UInt32, Codable, Sendable {
        case backgroundMismatch = 0
        case matched = 1
        case configurationMismatch
        case unavailable

        var localizationKey: LocalizationKey {
            switch self {
            case .backgroundMismatch: .cleanPlateBackgroundMismatch
            case .matched: .cleanPlateMatched
            case .configurationMismatch: .cleanPlateConfigurationMismatch
            case .unavailable: .cleanPlateUnavailable
            }
        }
    }

    struct CameraBinding: Codable, Equatable, Sendable {
        let sourceID: UUID
        let calibrationID: UUID?
        let calibrationRevision: Int?
        let calibration: CameraCalibration?
        let focalLength: Float
        let focusDistance: Float
        let radialDistortion: Float
        let capturedLens: CaptureLensMetadata?
        let encoding: SDRInputEncoding

        init(sourceID: UUID, settings: StudioRenderSettings, frame: VideoFrame, encoding: SDRInputEncoding) {
            self.sourceID = sourceID
            calibrationID = settings.cleanPlateCalibrationID
            calibrationRevision = settings.cleanPlateCalibrationRevision
            calibration = settings.camera.calibration
            focalLength = settings.camera.lens.focalLengthMillimeters
            focusDistance = settings.camera.lens.focusDistanceMeters
            radialDistortion = settings.camera.lens.radialDistortionK1
            capturedLens = frame.capturedLens
            self.encoding = encoding
        }
    }

    private struct Header: Codable {
        let version: Int
        let id: UUID
        let binding: CameraBinding
        let pixels: TakeSourceFrame.Index
    }

    let id: UUID
    let binding: CameraBinding
    let source: TakeSourceFrame
    let generation: UUID?

    init(binding: CameraBinding, frame: VideoFrame) throws {
        _ = try TakeSourceFrame.layout(width: CVPixelBufferGetWidth(frame.pixelBuffer),
            height: CVPixelBufferGetHeight(frame.pixelBuffer), format: CVPixelBufferGetPixelFormatType(frame.pixelBuffer))
        id = UUID()
        self.binding = binding
        source = TakeSourceFrame(buffer: frame.pixelBuffer, color: frame.colorMetadata)
        generation = frame.telemetry.sourceGeneration
    }

    private init(header: Header, source: TakeSourceFrame, generation: UUID?) {
        id = header.id
        binding = header.binding
        self.source = source
        self.generation = generation
    }

    func matches(_ frame: VideoFrame, binding: CameraBinding) -> Bool {
        self.binding == binding && generation == frame.telemetry.sourceGeneration &&
            source.color == frame.colorMetadata &&
            CVPixelBufferGetPixelFormatType(source.buffer) == CVPixelBufferGetPixelFormatType(frame.pixelBuffer) &&
            CVPixelBufferGetWidth(source.buffer) == CVPixelBufferGetWidth(frame.pixelBuffer) &&
            CVPixelBufferGetHeight(source.buffer) == CVPixelBufferGetHeight(frame.pixelBuffer)
    }

    func saved(to url: URL) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var pixels = Data()
        let index = try source.encoded { data in
            pixels = data
            return .init(offset: 0, length: data.count)
        }
        try handle.write(contentsOf: JSONEncoder().encode(Header(version: 1, id: id, binding: binding, pixels: index)))
        try handle.write(contentsOf: Data([0x0a]))
        try handle.write(contentsOf: pixels)
        try handle.close()
    }

    static func decode(_ data: Data, generation: UUID?) throws -> Self {
        guard let newline = data.prefix(65_536).firstIndex(of: 0x0a) else {
            throw StudioAssetError.invalid("Clean plate header")
        }
        let header = try JSONDecoder().decode(Header.self, from: data.prefix(upTo: newline))
        let pixels = data.suffix(from: data.index(after: newline))
        guard header.version == 1, header.pixels.range.offset == 0, header.pixels.range.length == pixels.count else {
            throw StudioAssetError.invalid("Clean plate format")
        }
        try header.binding.calibration?.validate()
        return try Self(header: header, source: TakeSourceFrame.decode(header.pixels, data: pixels), generation: generation)
    }
}
