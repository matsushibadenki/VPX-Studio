import AVFoundation
import MetalKit

struct TakeFrameComparison: Sendable {
    let input: CGImage?
    let cleanPlate: CGImage?
    let matte: CGImage?
    let composite: CGImage
    let cleanPlateState: CleanPlate.State?
}

extension TakeReviewService {
    func compareFrame(directory: URL, manifest: TakeManifest, frameIndex: Int) async throws -> TakeFrameComparison {
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let rows = try loadFrameIndex(directory: directory, manifest: manifest)
        guard rows.indices.contains(frameIndex) else { throw StudioAssetError.invalid("Take comparison frame") }
        let row = rows[frameIndex]
        let movie = try preparePlayback(directory: directory, manifest: manifest, relativePath: "composite.mov")
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.appliesPreferredTrackTransform = true
        // The auxiliary index keeps the original PTS. The MOV timescale can round it.
        let tolerance = CMTime(value: 1, timescale: 1_000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let time = CMTime(value: row.ptsValue, timescale: row.ptsTimescale)
        let recorded = try await generator.image(at: time)
        guard recorded.actualTime.isNumeric, abs((recorded.actualTime - time).seconds) <= tolerance.seconds else {
            throw StudioAssetError.invalid("Take composite frame time")
        }
        try Task.checkCancellation()

        let plate: CleanPlate?
        if manifest.assets.contains(where: { $0.role == .cleanPlate }) {
            plate = try restoreCleanPlate(directory: directory, manifest: manifest, generation: nil)
        } else {
            plate = nil
        }
        let source = try loadOriginalFrame(directory: directory, manifest: manifest, row: row)
        let matte = try row.matte.map { _ in try previewMatte(directory: directory, manifest: manifest, row: row) }
        var inputImage: CGImage?
        var plateImage: CGImage?
        if source != nil || plate != nil {
            guard let device = MTLCreateSystemDefaultDevice() else { throw StudioAssetError.invalid("Metal device") }
            let pipeline = try MetalFramePipeline(device: device, pixelFormat: .bgra8Unorm_srgb)
            let width = recorded.image.width
            let height = recorded.image.height
            if let source {
                let config = try restoreCompositeSettings(directory: directory, manifest: manifest)
                var camera = CameraRig.preview
                camera.calibration = config.calibration
                try camera.calibration?.validate()
                camera.lens.radialDistortionK1 = config.radialDistortionK1
                inputImage = try comparisonImage(source, camera: camera,
                    encoding: row.colorConversion?.applied ?? config.inputEncoding, pipeline: pipeline,
                    width: width, height: height)
            }
            if let plate {
                var camera = CameraRig.preview
                camera.calibration = plate.binding.calibration
                camera.lens.radialDistortionK1 = plate.binding.radialDistortion
                plateImage = try comparisonImage(plate.source, camera: camera, encoding: plate.binding.encoding,
                    pipeline: pipeline, width: width, height: height)
            }
        }
        try Task.checkCancellation()
        return .init(input: inputImage, cleanPlate: plateImage, matte: matte, composite: recorded.image,
                     cleanPlateState: row.cleanPlateState)
    }

    private func comparisonImage(_ source: TakeSourceFrame, camera: CameraRig, encoding: SDRInputEncoding,
                                 pipeline: MetalFramePipeline, width: Int, height: Int) throws -> CGImage {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        guard let target = pipeline.device.makeTexture(descriptor: descriptor) else {
            throw StudioAssetError.invalid("Take comparison target")
        }
        var settings = StudioRenderSettings()
        settings.debugView = .video
        settings.camera = camera
        settings.inputEncoding = encoding
        let frame = VideoFrame(identifier: 0, captureTime: .zero, hostReceiveTime: .zero,
            colorMetadata: source.color, pixelBuffer: source.buffer, quality: .nominal)
        let metrics = RealtimeMetricsStore()
        let command = try pipeline.encode(frame: frame, target: target, settings: settings, metrics: metrics,
                                          now: 0, enforceRealtimeGPUDeadline: false)
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed, metrics.read().protection == .normal else {
            throw StudioAssetError.invalid("Take comparison input")
        }
        return try takePreviewImage(target)
    }
}

func takePreviewImage(_ target: MTLTexture) throws -> CGImage {
    let width = target.width
    let height = target.height
    var bytes = Data(count: width * height * 4)
    bytes.withUnsafeMutableBytes {
        target.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                        from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    }
    guard let provider = CGDataProvider(data: bytes as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
              bytesPerRow: width * 4, space: space,
              bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
              provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
        throw StudioAssetError.invalid("Take preview image")
    }
    return image
}
