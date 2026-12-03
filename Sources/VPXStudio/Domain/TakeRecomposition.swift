import AVFoundation
import VideoToolbox
import CoreGraphics
import CoreMedia
import MetalKit
import VPXCaptureProtocol

struct TakeRecompositionPreview: Sendable {
    struct Frame: Sendable {
        let seconds: Double
        let image: CGImage
    }
    let frames: [Frame]
}

enum RecompositionMovieFormat {
    case proRes422, hevcMain10, playback

    var codec: AVVideoCodecType {
        switch self {
        case .proRes422: .proRes422
        case .hevcMain10: .hevc
        case .playback: .h264
        }
    }
}

private enum RecompositionTrack: CaseIterable, Hashable {
    case original, matte, depth

    var asset: (path: String, role: TakeManifest.Asset.Role) {
        switch self {
        case .original: (TakeSourceFrame.path, .sourceFrames)
        case .matte: ("matte.f16le", .matte)
        case .depth: ("depth.bin", .depth)
        }
    }
}

extension TakeReviewService {
    /// Bounded offline preview from the selected frame. Each binary asset is hashed once.
    func recomposePreview(directory: URL, manifest: TakeManifest, startingAt index: Int) throws -> TakeRecompositionPreview {
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let rows = try loadFrameIndex(directory: directory, manifest: manifest)
        guard rows.indices.contains(index) else { throw StudioAssetError.invalid("Recomposition frame") }
        let firstTime = CMTime(value: rows[index].ptsValue, timescale: rows[index].ptsTimescale)
        var selected: [TakeAuxiliaryTracks.Row] = []
        var budget = 128 * 1024 * 1024
        for row in rows[index...].prefix(60) {
            let elapsed = CMTimeGetSeconds(CMTime(value: row.ptsValue, timescale: row.ptsTimescale) - firstTime)
            guard elapsed < 1, let original = row.originalVideo, let matte = row.matte,
                  original.range.length > 0, matte.length > 0, original.range.length <= budget,
                  matte.length <= budget - original.range.length else { break }
            budget -= original.range.length + matte.length
            selected.append(row)
        }
        func read(_ ranges: [TakeAuxiliaryTracks.Range], path: String, role: TakeManifest.Asset.Role) throws
            -> (data: Data, start: UInt64)? {
            guard let start = ranges.map(\.offset).min() else { return nil }
            var end = start
            for range in ranges {
                guard range.length > 0 else { throw StudioAssetError.invalid("Take asset range") }
                let upper = range.offset.addingReportingOverflow(UInt64(range.length))
                guard !upper.overflow else { throw StudioAssetError.invalid("Take asset range") }
                end = max(end, upper.partialValue)
            }
            guard end - start <= 128 * 1024 * 1024 else { throw StudioAssetError.invalid("Take preview byte budget") }
            return (try manifest.verifiedAssetData(relativePath: path, role: role, in: directory,
                                                   maximumSize: Int(end - start), byteRange: start..<end), start)
        }
        func slice(_ asset: (data: Data, start: UInt64)?, _ range: TakeAuxiliaryTracks.Range) throws -> Data {
            guard let asset, range.offset >= asset.start, range.offset - asset.start <= UInt64(asset.data.count),
                  range.length > 0 else { throw StudioAssetError.invalid("Take frame range") }
            let offset = Int(range.offset - asset.start)
            guard range.length <= asset.data.count - offset else { throw StudioAssetError.invalid("Take frame range") }
            return asset.data.subdata(in: offset..<(offset + range.length))
        }

        let originals = try read(selected.compactMap { $0.originalVideo?.range }, path: TakeSourceFrame.path, role: .sourceFrames)
        let mattes = try read(selected.compactMap(\.matte), path: "matte.f16le", role: .matte)
        let depthRanges = selected.compactMap(\.depth).flatMap { [$0.values, $0.confidence] }
        let depths = try read(depthRanges, path: "depth.bin", role: .depth)
        var frames: [TakeRecompositionPreview.Frame] = []
        try renderRecomposition(directory: directory, manifest: manifest, rows: selected, maximumDimension: 640,
            read: { track, range in
                switch track {
                case .original: try slice(originals, range)
                case .matte: try slice(mattes, range)
                case .depth: try slice(depths, range)
                }
            }, consume: { target, time in
                let width = target.width, height = target.height
                var bytes = Data(count: width * height * 4)
                bytes.withUnsafeMutableBytes {
                    target.getBytes($0.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                }
                guard let provider = CGDataProvider(data: bytes as CFData),
                      let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                          provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
                    throw StudioAssetError.invalid("Take preview image")
                }
                frames.append(.init(seconds: CMTimeGetSeconds(time - firstTime), image: image))
            })
        return .init(frames: frames)
    }

    /// Stage verified binary streams on disk and render one video frame at a time.
    func exportRecomposition(directory: URL, manifest: TakeManifest, to destination: URL,
                             format: RecompositionMovieFormat = .proRes422,
                             progress: @Sendable (Int, Int) -> Void = { _, _ in }) async throws {
        let parent = destination.deletingLastPathComponent()
        let scopedTake = directory.startAccessingSecurityScopedResource()
        let scopedParent = parent.startAccessingSecurityScopedResource()
        defer {
            if scopedTake { directory.stopAccessingSecurityScopedResource() }
            if scopedParent { parent.stopAccessingSecurityScopedResource() }
        }
        let exportRoot = parent.resolvingSymlinksInPath().standardizedFileURL.path
        let takeRoot = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let files = FileManager.default
        guard exportRoot != takeRoot, !exportRoot.hasPrefix(takeRoot + "/"),
              destination.pathExtension.lowercased() == "mov", !files.fileExists(atPath: destination.path) else {
            throw TakeAudioAudition.Failure.invalidDestination
        }
        let rows = try loadFrameIndex(directory: directory, manifest: manifest)
        guard let first = rows.first, let last = rows.last, let width = first.matteWidth, let height = first.matteHeight,
              (2...8192).contains(width), (2...8192).contains(height), width.isMultiple(of: 2), height.isMultiple(of: 2),
              rows.allSatisfy({ $0.originalVideo != nil && $0.matte != nil && $0.matteWidth == width && $0.matteHeight == height }) else {
            throw StudioAssetError.invalid("Missing or inconsistent Take export frames")
        }
        let staging = parent.appendingPathComponent(".vpx-recomposition-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }

        func stage(_ path: String, role: TakeManifest.Asset.Role) throws -> URL {
            let copy = staging.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(URL(fileURLWithPath: path).pathExtension)
            try manifest.copyVerifiedAsset(relativePath: path, role: role, in: directory, to: copy)
            return copy
        }

        let composite = try stage("composite.mov", role: .composite)
        let asset = AVURLAsset(url: composite)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw TakeAudioAudition.Failure.unsupportedTracks
        }
        let duration = try await video.load(.timeRange).end
        let lastTime = CMTime(value: last.ptsValue, timescale: last.ptsTimescale)
        guard duration.isNumeric, duration > lastTime else { throw TakeAudioAudition.Failure.invalidTiming }

        let needsDepth = rows.contains { $0.depthSameARKitFrame == true && $0.depth?.sequence == $0.inputSequence && $0.depth != nil }
        var tracks: [RecompositionTrack: FileHandle] = [:]
        defer { for handle in tracks.values { try? handle.close() } }
        for track in RecompositionTrack.allCases where track != .depth || needsDepth {
            let info = track.asset
            tracks[track] = try FileHandle(forReadingFrom: stage(info.path, role: info.role))
        }

        let picture = staging.appendingPathComponent("recomposed.mov")
        let scale = format == .playback ? min(1, 1280 / Double(max(width, height))) : 1
        let outputWidth = max(2, Int(Double(width) * scale) / 2 * 2)
        let outputHeight = max(2, Int(Double(height) * scale) / 2 * 2)
        let encoder = try RecompositionMovieWriter(url: picture, width: outputWidth, height: outputHeight,
            format: format)
        var rendered = 0
        var reportedPercent = -1
        defer { encoder.cancelIfWriting() }
        try renderRecomposition(directory: directory, manifest: manifest, rows: rows, maximumDimension: nil, movieSize: (outputWidth, outputHeight),
            tenBit: format == .hevcMain10,
            read: { track, range in
                guard let handle = tracks[track], (1...256 * 1024 * 1024).contains(range.length),
                      !range.offset.addingReportingOverflow(UInt64(range.length)).overflow else {
                    throw StudioAssetError.invalid("Take export byte range")
                }
                try handle.seek(toOffset: range.offset)
                guard let data = try handle.read(upToCount: range.length), data.count == range.length else {
                    throw StudioAssetError.invalid("Incomplete Take export frame")
                }
                return data
            }, consume: { texture, time in
                try encoder.append(texture, at: time)
                rendered += 1
                let percent = rendered * 100 / rows.count
                if percent != reportedPercent {
                    progress(rendered, rows.count)
                    reportedPercent = percent
                }
            })
        try await encoder.finish(at: duration)

        let sync = manifest.audioSync
        let sound = try sync.map { try stage($0.relativePath, role: .audio) } ?? composite
        let completed = staging.appendingPathComponent("finished.mov")
        let hasAudio = try await TakeAudioAudition.muxRecomposition(picture: picture, sound: sound,
            independentOffsetMilliseconds: sync?.offsetMilliseconds, to: completed)
        let output = hasAudio ? completed : picture
        if format == .hevcMain10 { try await CameraTakeRecorder.verify10BitMovie(at: output) }
        try Task.checkCancellation()
        guard try TakeManifest.load(from: directory) == manifest else { throw PlaybackError.reviewChanged }
        try files.moveItem(at: output, to: destination)
    }

    private func renderRecomposition(directory: URL, manifest: TakeManifest, rows: [TakeAuxiliaryTracks.Row],
                                     maximumDimension: Int?, movieSize: (width: Int, height: Int)? = nil, tenBit: Bool = false,
                                     read: (RecompositionTrack, TakeAuxiliaryTracks.Range) throws -> Data,
                                     consume: (any MTLTexture, CMTime) throws -> Void) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw StudioAssetError.invalid("Metal device") }
        let config = try restoreCompositeSettings(directory: directory, manifest: manifest)
        let scene = try restoreScene(directory: directory, manifest: manifest, relativePath: "scene.vpx.json")
        guard scene.id == config.sceneID else { throw StudioAssetError.invalid("Take scene mismatch") }
        guard let first = rows.first, let original = first.originalVideo,
              (1...8192).contains(original.width), (1...8192).contains(original.height),
              let outputWidth = first.matteWidth, let outputHeight = first.matteHeight,
              (1...8192).contains(outputWidth), (1...8192).contains(outputHeight) else {
            throw StudioAssetError.invalid("Take original frame and matte")
        }

        let usedLUT = rows.contains { $0.lut?.applied == true }
        let lut = usedLUT ? try restoreLUT(directory: directory, manifest: manifest, relativePath: CompositeLUT.takeAssetPath) : nil

        let pixelFormat: MTLPixelFormat = tenBit ? .rgba16Float : .bgra8Unorm_srgb
        let pipeline = try MetalFramePipeline(device: device, pixelFormat: pixelFormat)
        let scale = maximumDimension.map { min(1, Double($0) / Double(max(outputWidth, outputHeight))) } ?? 1
        let width = movieSize?.width ?? max(1, Int(Double(outputWidth) * scale))
        let height = movieSize?.height ?? max(1, Int(Double(outputHeight) * scale))
        let targetDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
            width: width, height: height, mipmapped: false)
        targetDescriptor.storageMode = tenBit ? .private : .shared
        targetDescriptor.usage = tenBit ? [.renderTarget, .shaderRead] : .renderTarget
        guard let target = device.makeTexture(descriptor: targetDescriptor) else { throw StudioAssetError.invalid("Take recomposition target") }
        let metrics = RealtimeMetricsStore()
        let sourceID = UUID()
        for row in rows {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let original = row.originalVideo, let matte = row.matte, let mw = row.matteWidth, let mh = row.matteHeight,
                      (1...8192).contains(mw), (1...8192).contains(mh), matte.length == mw * mh * 2 else {
                    throw StudioAssetError.invalid("Take matte dimensions")
                }
                let source = try TakeSourceFrame.decode(original, data: read(.original, original.range))
                let matteBytes = try read(.matte, matte)
                let maskDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: mw, height: mh, mipmapped: false)
                maskDescriptor.storageMode = .shared
                maskDescriptor.usage = .shaderRead
                guard let mask = device.makeTexture(descriptor: maskDescriptor) else { throw StudioAssetError.invalid("Take matte texture") }
                matteBytes.withUnsafeBytes {
                    mask.replace(region: MTLRegionMake2D(0, 0, mw, mh), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: mw * 2)
                }

                var settings = StudioRenderSettings()
                settings.scene = scene
                settings.profile = .reviewCinema
                settings.camera.calibration = config.calibration
                try settings.camera.calibration?.validate()
                settings.camera.worldFromCamera = scene.cameraWorldTransform
                settings.camera.setFocalLength(config.focalLengthMillimeters)
                settings.camera.lens.focusDistanceMeters = config.focusDistanceMeters
                settings.camera.lens.radialDistortionK1 = config.radialDistortionK1
                settings.inputEncoding = row.colorConversion?.applied ?? config.inputEncoding
                settings.chromaEnabled = config.chromaEnabled
                settings.depthOcclusionEnabled = config.depthOcclusionEnabled ?? false
                settings.compositeLUT = row.lut?.applied == true ? lut : nil
                let time = CMTime(value: row.ptsValue, timescale: row.ptsTimescale)
                let seconds = CMTimeGetSeconds(time)
                if let pose = row.pose {
                    guard pose.worldFromCamera.count == 16 else { throw StudioAssetError.invalid("Take pose") }
                    let v = pose.worldFromCamera
                    let transform = simd_float4x4(columns: (SIMD4(v[0],v[1],v[2],v[3]), SIMD4(v[4],v[5],v[6],v[7]),
                        SIMD4(v[8],v[9],v[10],v[11]), SIMD4(v[12],v[13],v[14],v[15])))
                    try StageRegistration.validateRigid(transform)
                    var history = PoseTimeline()
                    history.append(time: seconds, transform: transform, nominal: true)
                    settings.poseAlignment = .init(sourceID: sourceID, history: history, stageFromNodeWorld: matrix_identity_float4x4, maximumAge: 0.15)
                }
                var stamp: UInt64?
                if row.depthSameARKitFrame == true, let depth = row.depth,
                   let sequence = row.inputSequence, sequence == depth.sequence {
                    // The row records verified sensor identity; use the playback clock for reconstruction.
                    stamp = 1
                    let packet = try CaptureDepthPacket(header: .init(sequence: sequence, captureTimeNanoseconds: 1,
                        width: depth.width, height: depth.height, depthEncoding: "depth-float32-le", confidenceEncoding: "confidence-uint8"),
                        depth: read(.depth, depth.values), confidence: read(.depth, depth.confidence))
                    settings.depthPreview = .init(sourceID: sourceID, packet: packet, capturedHostSeconds: seconds)
                }
                let frame = VideoFrame(identifier: row.inputSequence ?? UInt64(row.frameIndex), captureTime: time,
                    hostReceiveTime: time, colorMetadata: source.color, pixelBuffer: source.buffer, quality: .nominal,
                    telemetry: .init(captured: seconds), arKitCaptureNanoseconds: stamp)
                let command = try pipeline.encode(frame: frame, target: target, settings: settings, metrics: metrics,
                                                  now: seconds, frameSourceID: sourceID, savedMatte: mask, enforceRealtimeGPUDeadline: false)
                command.commit()
                command.waitUntilCompleted()
                guard command.status == .completed, metrics.read().protection == .normal else {
                    throw StudioAssetError.invalid("Take recomposition render")
                }
                try consume(target, time)
            }
        }
    }
}

private final class RecompositionMovieWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor

    private var packer: CompositeCapture?
    private var packingQueue: MTLCommandQueue?
    private let tenBit: Bool

    init(url: URL, width: Int, height: Int, format: RecompositionMovieFormat) throws {
        tenBit = format == .hevcMain10
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: format.codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
        if tenBit {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel]
        }
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw CameraTakeRecorder.Failure.writerFailed }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw CameraTakeRecorder.Failure.writerFailed }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CameraTakeRecorder.Failure.writerFailed }
        writer.startSession(atSourceTime: .zero)
    }

    func append(_ texture: any MTLTexture, at time: CMTime) throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while !input.isReadyForMoreMediaData {
            try Task.checkCancellation()
            guard writer.status == .writing, clock.now < deadline else {
                throw writer.error ?? CameraTakeRecorder.Failure.writerFailed
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard let pool = adaptor.pixelBufferPool else { throw CameraTakeRecorder.Failure.writerFailed }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer else { throw CameraTakeRecorder.Failure.writerFailed }
        if tenBit {
            if packer == nil {
                packer = CompositeCapture(device: texture.device)
                packingQueue = texture.device.makeCommandQueue()
            }
            guard let command = packingQueue?.makeCommandBuffer(),
                  let planes = packer?.encodeMain10(texture, into: buffer, on: command) else {
                throw CameraTakeRecorder.Failure.invalid10BitOutput
            }
            withExtendedLifetime(planes) {
                command.commit()
                command.waitUntilCompleted()
            }
            guard command.status == .completed else { throw CameraTakeRecorder.Failure.invalid10BitOutput }
        } else {
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                throw CameraTakeRecorder.Failure.writerFailed
            }
            guard let address = CVPixelBufferGetBaseAddress(buffer) else {
                CVPixelBufferUnlockBaseAddress(buffer, [])
                throw CameraTakeRecorder.Failure.writerFailed
            }
            texture.getBytes(address, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
            CVPixelBufferUnlockBaseAddress(buffer, [])
        }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, tenBit ? kCVImageBufferTransferFunction_ITU_R_709_2 : kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        guard adaptor.append(buffer, withPresentationTime: time) else {
            throw writer.error ?? CameraTakeRecorder.Failure.writerFailed
        }
    }

    func finish(at end: CMTime, isolation: isolated (any Actor)? = #isolation) async throws {
        writer.endSession(atSourceTime: end)
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CameraTakeRecorder.Failure.writerFailed }
    }

    func cancelIfWriting() {
        if writer.status == .writing { writer.cancelWriting() }
    }
}
