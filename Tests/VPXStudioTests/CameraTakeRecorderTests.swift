import XCTest
import AVFoundation
import Darwin
import Metal
import VPXCaptureProtocol
import simd
@testable import VPXStudio

final class CameraTakeRecorderTests: XCTestCase {
    @MainActor
    func testLiveProgramPublishesH264AndAACOverRTMP() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        guard let executable = RTMPPublisher.executable else { throw XCTSkip("FFmpeg unavailable") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let captured = directory.appendingPathComponent("received.mp4")
        let diagnostic = directory.appendingPathComponent("receiver.log")
        FileManager.default.createFile(atPath: diagnostic.path, contents: nil)
        let diagnostics = try FileHandle(forWritingTo: diagnostic)
        defer { try? diagnostics.close() }

        let url = "rtmp://127.0.0.1:\(try availableLoopbackPort())/live"
        let receiver = Process()
        receiver.executableURL = executable
        receiver.arguments = ["-nostdin", "-loglevel", "error", "-listen", "1", "-i", "\(url)/test-key",
            "-map", "0:v:0", "-map", "0:a:0", "-c", "copy", "-t", "2", captured.path]
        receiver.standardError = diagnostics
        try receiver.run()
        defer { if receiver.isRunning { receiver.terminate() } }
        try await Task.sleep(for: .milliseconds(250))

        let frames = LatestVideoFrameStore()
        let sourceID = UUID()
        frames.selectSource(sourceID)
        let pixelBuffer = try recordingBuffer(kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let pixels = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(pixels, 0, CVPixelBufferGetBytesPerRow(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        let clock = CMClockGetHostTimeClock()
        func feedFrame(_ sequence: UInt64) {
            let time = CMClockGetTime(clock)
            frames.put(VideoFrame(identifier: sequence, captureTime: time, hostReceiveTime: time,
                colorMetadata: .init(colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil),
                pixelBuffer: pixelBuffer, quality: .nominal), sourceID: sourceID)
        }
        feedFrame(0)
        var settings = StudioRenderSettings()
        settings.scene.meshes = []
        settings.inputEncoding = .sRGB
        let titleURL = directory.appendingPathComponent("title.png")
        try writeStudioGraphicFixture(to: titleURL, type: .png)
        let title = try StudioGraphic.load(titleURL, into: .title)
        let destination = try XCTUnwrap(LiveStreamDestination(server: url, streamKey: "test-key"))
        let stream = try LiveStreamSession(destination: destination, executable: executable,
            frames: frames, settings: settings)
        defer { stream.stop() }
        let pcm = try makePCM()
        stream.start()
        try await Task.sleep(for: .milliseconds(150))
        let audioStart = CMClockGetTime(clock)
        var reachedPublishing = false
        for index in 0..<100 {
            if !receiver.isRunning { break }
            let state = stream.status.state
            if state == .publishing { reachedPublishing = true }
            if case .failed = state { break }
            feedFrame(UInt64(index + 1))
            if index == 6 {
                settings.graphics.titles = [.init(image: title)]
                stream.update(settings)
            }
            stream.submitAudio(pcm, at: audioStart + CMTime(value: Int64(index), timescale: 10))
            try await Task.sleep(for: .milliseconds(100))
        }
        let log = (try? String(contentsOf: diagnostic, encoding: .utf8)) ?? ""
        XCTAssertTrue(reachedPublishing, "\(stream.status), receiver: \(log)")
        guard !receiver.isRunning else { return XCTFail("Receiver timed out: \(stream.status), \(log)") }
        XCTAssertEqual(receiver.terminationStatus, 0, log)
        let asset = AVURLAsset(url: captured)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let videoTrack = try XCTUnwrap(video.first)
        let audioTrack = try XCTUnwrap(audio.first)
        let size = try await videoTrack.load(.naturalSize)
        let videoFormat = try await videoTrack.load(.formatDescriptions)
        let audioFormat = try await audioTrack.load(.formatDescriptions)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(size, CGSize(width: 1280, height: 720))
        XCTAssertEqual(videoFormat.first.map(CMFormatDescriptionGetMediaSubType), kCMVideoCodecType_H264)
        XCTAssertEqual(audioFormat.first.map(CMFormatDescriptionGetMediaSubType), kAudioFormatMPEG4AAC)
        XCTAssertGreaterThanOrEqual(duration.seconds, 1.8)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let before = try await generator.image(at: CMTime(value: 3, timescale: 10)).image
        let after = try await generator.image(at: CMTime(value: 15, timescale: 10)).image
        let beforeColor = try streamSample(before)
        let afterColor = try streamSample(after)
        XCTAssertLessThan(beforeColor[0], 20)
        XCTAssertGreaterThan(afterColor[0], 140)
        XCTAssertLessThan(afterColor[1], 25)
    }

    private func streamSample(_ image: CGImage) throws -> [UInt8] {
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 2, y: image.height / 8, width: 1, height: 1)))
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let rgba = try XCTUnwrap(context.data)
        return Array(UnsafeBufferPointer(start: rgba.assumingMemoryBound(to: UInt8.self), count: 4))
    }

    private func availableLoopbackPort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { throw POSIXError(.EACCES) }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                guard Darwin.bind(descriptor, socketAddress, length) == 0 else { return Int32(-1) }
                return getsockname(descriptor, socketAddress, &length)
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return UInt16(bigEndian: address.sin_port)
    }

    @MainActor
    func testMain10TakeVerifiesEncodedDepthAndRejectsEightBitInput() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let studio = StudioModel()
        let sourceID = UUID()
        let plugin = TakeProvenance.Plugin(name: "Test capture plug-in", version: "1.2.3")
        try studio.realtimeCore.attach(PluginTestSource(id: sourceID, plugin: plugin))
        try studio.realtimeCore.attach(PluginTestSource(id: UUID(), plugin: .init(name: "Unused", version: "9")))
        let request = try studio.takeSnapshotRequest(recordingSourceID: sourceID)
        XCTAssertEqual(request.manifest.provenance?.plugins, [plugin])
        XCTAssertNil(try studio.takeSnapshotRequest().manifest.provenance?.plugins)
        let recorder = try CameraTakeRecorder(request: request, parent: parent,
            sourceID: sourceID, preserve10Bit: true)
        let store = LatestVideoFrameStore()
        store.selectSource(sourceID)
        store.observeLocalInputLoss(.droppedFrame, sourceID: sourceID)
        XCTAssertTrue(store.startRecording(recorder, sourceID: sourceID, tracksLocalInputLoss: true))
        store.observeLocalInputLoss(.droppedFrame, sourceID: UUID())
        store.observeLocalInputLoss(.droppedFrame, sourceID: sourceID)
        store.observeLocalInputLoss(.discontinuity, sourceID: sourceID)
        store.observeLocalInputLoss(.unknownReason, sourceID: sourceID)
        recorder.dropVideoFrame()
        let buffer = try recordingBuffer(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        for index in 0..<2 {
            recorder.submitVideo(buffer, at: CMTime(value: Int64(index), timescale: 30))
        }
        _ = store.stopRecording()
        store.observeLocalInputLoss(.droppedFrame, sourceID: sourceID)
        let url = try await recorder.finish()
        let review = try await TakeReviewService().inspect(directory: url)
        XCTAssertTrue(review.allVerified)
        XCTAssertEqual(review.manifest.provenance?.plugins, [plugin])
        let statsURL = url.appendingPathComponent("recording.json")
        let stats = try JSONDecoder().decode(CameraTakeRecorder.Statistics.self, from: Data(contentsOf: statsURL))
        XCTAssertEqual(stats.encodedBitDepth, 10)
        XCTAssertEqual(stats.frames, 2)
        let loss = TakeProvenance.Recording.LocalInputLoss(droppedFrames: 1, discontinuities: 1, unknownReasonEvents: 1)
        XCTAssertEqual(stats.localInputLoss, loss)
        XCTAssertEqual(stats.dropped, 1)
        XCTAssertEqual(review.manifest.provenance?.recording?.localInputLoss, loss)
        XCTAssertEqual(review.manifest.provenance?.recording?.recorderDrops, 1)

        let rejected = try CameraTakeRecorder(request: studio.takeSnapshotRequest(), parent: parent,
            sourceID: sourceID, preserve10Bit: true)
        rejected.submitVideo(try recordingBuffer(kCVPixelFormatType_32BGRA), at: .zero)
        do {
            _ = try await rejected.finish()
            XCTFail("An 8-bit input must not publish a Main10 Take")
        } catch CameraTakeRecorder.Failure.requires10BitInput {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path)
            .filter { $0.hasPrefix("VPX-Take-") }, [url.lastPathComponent])
    }

    private func recordingBuffer(_ format: OSType) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 128, 128, format, attributes, &buffer), kCVReturnSuccess)
        let result = try XCTUnwrap(buffer)
        if CVPixelBufferIsPlanar(result) {
            CVPixelBufferLockBaseAddress(result, [])
            defer { CVPixelBufferUnlockBaseAddress(result, []) }
            for plane in 0..<2 {
                let words = CVPixelBufferGetBytesPerRowOfPlane(result, plane) / 2
                let count = words * CVPixelBufferGetHeightOfPlane(result, plane)
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(result, plane))
                let samples = base.assumingMemoryBound(to: UInt16.self)
                for index in 0..<count {
                    samples[index] = UInt16(plane == 0 ? 480 + index % 11 : 512) << 6
                }
            }
        }
        return result
    }

    @MainActor
    func testCompositeMetalCopyAndPCMProduceOneSealedMovieWithBothTracks() async throws {
        try await verifyCompositeTake(preserve10Bit: false)
        try await verifyCompositeTake(preserve10Bit: true)
    }

    @MainActor
    private func verifyCompositeTake(preserve10Bit: Bool) async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let lutBytes = Data(("LUT_3D_SIZE 2\n" + String(repeating: "0.1 0.2 0.3\n", count: 8)).utf8)
        let sourceLUT = try CompositeLUT.parse(lutBytes, name: "Test.cube")
        let studio = StudioModel()
        let titleURL = parent.appendingPathComponent("title.png")
        try writeStudioGraphicFixture(to: titleURL, type: .png)
        await studio.loadGraphic(from: titleURL, into: .title)
        let titlePlacement = SIMD4<Float>(0.7, 0.8, 0.4, 0.5)
        let title = try XCTUnwrap(studio.graphicBuses.preview.titles.first)
        studio.editGraphic(title.id) { $0.layout = titlePlacement }
        let sourceID = UUID()
        let plateFrame = VideoFrame(identifier: 0, captureTime: .zero, hostReceiveTime: .zero,
            colorMetadata: .init(colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil),
            pixelBuffer: try recordingBuffer(kCVPixelFormatType_32BGRA), quality: .nominal)
        let plate = try CleanPlate(binding: .init(sourceID: sourceID, settings: studio.renderSettings,
            frame: plateFrame, encoding: .linear), frame: plateFrame)
        let recorder = try CameraTakeRecorder(request: studio.takeSnapshotRequest(),
            parent: parent, sourceID: sourceID, composite: true, preserve10Bit: preserve10Bit,
            sceneSnapshot: TakeSceneSnapshot(scene: studio.renderSettings.scene), compositeLUT: sourceLUT,
            cleanPlate: preserve10Bit ? nil : plate, graphics: studio.outputGraphics)
        let capture = CompositeCapture(device: device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: preserve10Bit ? .rgba16Float : .bgra8Unorm_srgb,
            width: 64, height: 64, mipmapped: false)
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.2, 0.4, 0.6, 1)
        try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass)).endEncoding()
        let hostTime = CMTime(value: 10, timescale: 1)
        let maskDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float,
            width: 64, height: 64, mipmapped: false)
        maskDescriptor.usage = .renderTarget
        let mask = try XCTUnwrap(device.makeTexture(descriptor: maskDescriptor))
        pass.colorAttachments[0].texture = mask
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0, 0, 1)
        try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass)).endEncoding()

        let depthBytes = Data([0, 0, 128, 63])
        let packet = try CaptureDepthPacket(header: .init(sequence: 7, captureTimeNanoseconds: 10,
            width: 1, height: 1, depthEncoding: "depth-float32-le", confidenceEncoding: "confidence-uint8"),
            depth: depthBytes, confidence: Data([2]))
        let depth = DepthPreviewInput(sourceID: sourceID, packet: packet, capturedHostSeconds: 10)
        let pose = TakeAuxiliaryFrame.Pose(.init(transform: matrix_identity_float4x4, mode: .measured, horizonMilliseconds: 0))
        let lut = CompositeLUT.Usage(reference: sourceLUT.reference, applied: true)
        let originalFormat = preserve10Bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let original = try recordingBuffer(originalFormat)
        let originalColor = VideoColorMetadata(colorPrimaries: "ITU_R_709_2", transferFunction: "ITU_R_709_2", yCbCrMatrix: nil)
        let chromaKey = ChromaKeySettings(enabled: true, greenThreshold: 0.1, greenSoftness: 0.25, despillStrength: 0.4)
        let auxiliary = TakeAuxiliaryFrame(sourceID: sourceID, inputSequence: 11, inputHostSeconds: 9.95,
            originalVideo: .init(buffer: original, color: originalColor), depth: depth, pose: pose,
            colorConversion: .init(requested: .automatic, applied: .rec709), lut: lut, depthOcclusion: .init(state: .missingDepth),
            depthSameARKitFrame: false, chromaKey: chromaKey)
        capture.encode(texture, on: command, to: recorder, at: hostTime, auxiliary: auxiliary, matte: mask)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            command.addCompletedHandler { _ in continuation.resume() }
            command.commit()
        }
        XCTAssertEqual(command.status, .completed)
        let pcm = try makePCM()
        recorder.submitAudio(pcm, at: CMTimeAdd(hostTime, CMTime(value: 1, timescale: 100)))
        let directory = try await recorder.finish()
        let review = try await TakeReviewService().inspect(directory: directory)
        XCTAssertTrue(review.allVerified)
        let url = try review.manifest.verifiedPlaybackURL(relativePath: "composite.mov", in: directory)
        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
        let audioTiming = try await TakeAudioTiming.inspect(asset)
        XCTAssertNotNil(audioTiming)
        let audition = try await TakeAudioAudition.build(video: asset, audio: asset, offsetMilliseconds: 0)
        let auditionTiming = try await TakeAudioTiming.inspect(audition.composition)
        XCTAssertNotNil(auditionTiming)
        XCTAssertEqual(audition.timing.startOffsetMilliseconds, 0, accuracy: 1)
        let exported = parent.appendingPathComponent("synchronized.mov")
        try await TakeAudioAudition.export(composition: audition.composition, to: exported)
        let exportedAsset = AVURLAsset(url: exported)
        let exportedVideo = try await exportedAsset.loadTracks(withMediaType: .video)
        let exportedAudio = try await exportedAsset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(exportedVideo.count, 1)
        XCTAssertEqual(exportedAudio.count, 1)
        let sourceFormats = try await video[0].load(.formatDescriptions)
        let exportedFormats = try await exportedVideo[0].load(.formatDescriptions)
        XCTAssertEqual(sourceFormats.map { CMFormatDescriptionGetMediaSubType($0) },
                       exportedFormats.map { CMFormatDescriptionGetMediaSubType($0) })
        do {
            try await TakeAudioAudition.export(composition: audition.composition, to: exported)
            XCTFail("Export must not replace an existing movie")
        } catch TakeAudioAudition.Failure.invalidDestination {}

        let stats = try JSONDecoder().decode(CameraTakeRecorder.Statistics.self,
            from: Data(contentsOf: directory.appendingPathComponent("recording.json")))
        XCTAssertEqual(stats.encodedBitDepth, preserve10Bit ? 10 : nil)
        let summary = try XCTUnwrap(review.manifest.provenance?.recording)
        XCTAssertEqual(summary.sourceID, stats.sourceID)
        XCTAssertEqual(summary.width, 64)
        XCTAssertEqual(summary.height, 64)
        XCTAssertEqual(summary.encodedBitDepth, stats.encodedBitDepth)
        XCTAssertEqual(summary.writerPixelFormat, stats.pixelFormat)
        XCTAssertEqual(summary.writtenFrames, 1)
        XCTAssertEqual(summary.recorderDrops, stats.dropped)
        var expectedCoverage = TakeProvenance.Recording.PoseCoverage()
        expectedCoverage.record(pose.mode)
        XCTAssertEqual(summary.pose, expectedCoverage)
        XCTAssertEqual(summary.lutUsage, [lut])
        XCTAssertEqual(summary.colorConversion, .init(requested: [.automatic], applied: [.rec709]))
        XCTAssertTrue(Set(review.manifest.assets.map(\.relativePath)).isSuperset(of: ["matte.f16le", "depth.bin", "frames.jsonl"]))
        let frameRows = try await TakeReviewService().loadFrameIndex(directory: directory, manifest: review.manifest)
        let restored = try await TakeReviewService().recompositionFrame(directory: directory, manifest: review.manifest, frameIndex: 0)
        let paired = try XCTUnwrap(restored)
        XCTAssertEqual(paired.row.inputSequence, 11)
        XCTAssertEqual(paired.row.depth?.sequence, 7)
        XCTAssertNotNil(paired.row.matte)
        XCTAssertNotNil(paired.row.pose)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(paired.source.buffer), originalFormat)
        XCTAssertEqual(paired.source.color, originalColor)
        XCTAssertEqual(frameRows.map(\.frameIndex), [0])
        XCTAssertEqual(frameRows.first?.inputSequence, 11)
        XCTAssertEqual(frameRows.first?.colorConversion?.requested, .automatic)
        XCTAssertEqual(frameRows.first?.colorConversion?.applied, .rec709)
        XCTAssertEqual(frameRows.first?.lut, lut)
        XCTAssertEqual(frameRows.first?.chromaKey, chromaKey)
        XCTAssertEqual(frameRows.first?.depthOcclusion?.state, .missingDepth)
        XCTAssertEqual(frameRows.first?.depthSameARKitFrame, false)
        XCTAssertEqual(try XCTUnwrap(frameRows.first?.depthOffsetMilliseconds), 50, accuracy: 0.001)
        let lutPath = CompositeLUT.takeAssetPath
        XCTAssertEqual(review.manifest.assets.first { $0.role == .lut }?.sha256, sourceLUT.reference.sha256)
        let service = TakeReviewService()
        let savedGraphics = try TakeGraphics.restore(in: directory, manifest: review.manifest)
        XCTAssertEqual(savedGraphics.titles.first?.layout, titlePlacement)
        XCTAssertEqual(savedGraphics.titles.first?.image.pixels, title.image.pixels)
        XCTAssertNotNil(review.manifest.assets.first { $0.role == .graphicTitle }?.sha256)
        let restoredLUT = try await service.restoreLUT(directory: directory, manifest: review.manifest, relativePath: lutPath)
        XCTAssertEqual(restoredLUT.reference, sourceLUT.reference)
        XCTAssertEqual(restoredLUT.originalBytes, lutBytes)
        let model = StudioModel()
        XCTAssertTrue(model.restoreTakeLUT(restoredLUT))
        XCTAssertEqual(model.renderSettings.compositeLUT?.reference, sourceLUT.reference)
        let recomposed = try await service.recomposePreview(directory: directory, manifest: review.manifest, startingAt: 0)
        XCTAssertEqual(recomposed.frames.map(\.seconds), [0])
        XCTAssertEqual(recomposed.frames.first?.image.width, 64)
        let comparison = try await service.compareFrame(directory: directory, manifest: review.manifest, frameIndex: 0)
        XCTAssertEqual(comparison.input?.width, 64)
        XCTAssertEqual(comparison.matte?.width, 64)
        XCTAssertEqual(comparison.composite.width, 64)
        XCTAssertEqual(comparison.cleanPlate?.width, preserve10Bit ? nil : 64)
        try Data([0]).write(to: directory.appendingPathComponent("title-1.png"))
        do {
            _ = try await service.recomposePreview(directory: directory, manifest: review.manifest, startingAt: 0)
            XCTFail("Recomposition must refuse a graphic modified after inspection")
        } catch TakeManifest.PlaybackError.modified {}
        if !preserve10Bit {
            try Data([0]).write(to: directory.appendingPathComponent(CleanPlate.path))
            do {
                _ = try await service.compareFrame(directory: directory, manifest: review.manifest, frameIndex: 0)
                XCTFail("A clean plate modified after inspection must not be displayed")
            } catch TakeManifest.PlaybackError.modified {}
        }
        try Data("altered LUT".utf8).write(to: directory.appendingPathComponent(lutPath))
        do {
            _ = try await service.restoreLUT(directory: directory, manifest: review.manifest, relativePath: lutPath)
            XCTFail("A LUT modified after inspection must not be restored")
        } catch TakeManifest.PlaybackError.modified {}
        let index = try Data(contentsOf: directory.appendingPathComponent("frames.jsonl"))
        let row = try JSONDecoder().decode(TakeAuxiliaryTracks.Row.self, from: index)
        let range = try await video[0].load(.timeRange)
        XCTAssertEqual(CMTime(value: row.ptsValue, timescale: row.ptsTimescale), range.start)
        XCTAssertEqual(row.inputSequence, 11)
        XCTAssertEqual(row.pose?.worldFromCamera, pose.worldFromCamera)
        XCTAssertEqual(row.depth?.sequence, 7)
        XCTAssertEqual(row.depth?.confidence.offset, 4)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("depth.bin")), depthBytes + Data([2]))
        let depthPreview = try await service.previewDepth(directory: directory, manifest: review.manifest, row: row)
        XCTAssertEqual(depthPreview.depth.width, 1)
        XCTAssertEqual(depthPreview.depth.height, 1)
        let confidencePixels = try XCTUnwrap(depthPreview.confidence.dataProvider?.data)
        XCTAssertEqual(confidencePixels as Data, Data([0, 255, 0, 255]))
        let depthPixels = try XCTUnwrap(depthPreview.depth.dataProvider?.data)
        XCTAssertEqual(depthPixels as Data, Data([230, 89, 26, 255]))
        try Data([0]).write(to: directory.appendingPathComponent("depth.bin"))
        do {
            _ = try await service.previewDepth(directory: directory, manifest: review.manifest, row: row)
            XCTFail("Depth modified after inspection must not be displayed")
        } catch TakeManifest.PlaybackError.modified {}
        let matteFile = directory.appendingPathComponent("matte.f16le")
        let matte = try Data(contentsOf: matteFile)
        XCTAssertEqual(row.matte?.length, 64 * 64 * 2)
        XCTAssertEqual(matte, Data(Array(repeating: [UInt8(0), 0x38], count: 64 * 64).joined()))
        let preview = try await service.previewMatte(directory: directory, manifest: review.manifest, row: row)
        XCTAssertEqual(preview.width, 64)
        XCTAssertEqual(preview.height, 64)
        let previewBytes = try XCTUnwrap(preview.dataProvider?.data)
        XCTAssertTrue((previewBytes as Data).allSatisfy { $0 == 128 })
        try Data([0]).write(to: matteFile)
        do {
            _ = try await service.previewMatte(directory: directory, manifest: review.manifest, row: row)
            XCTFail("A matte modified after inspection must not be displayed")
        } catch TakeManifest.PlaybackError.modified {}
        let modified = try await TakeReviewService().inspect(directory: directory)
        XCTAssertEqual(modified.results.first { $0.relativePath == "matte.f16le" }?.status, .modified)
    }

    private func makePCM() throws -> CMSampleBuffer {
        let count = 4800
        var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
            mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0,
            layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description), noErr)
        var data: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count * 2,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: count * 2,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &data), noErr)
        let block = try XCTUnwrap(data)
        XCTAssertEqual(CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: count * 2), noErr)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block,
            formatDescription: try XCTUnwrap(description), sampleCount: count, presentationTimeStamp: .zero,
            packetDescriptions: nil, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }

    @MainActor
    func testRecordsOnlySelectedSessionAndPublishesPlayableSealedTake() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let request = try StudioModel().takeSnapshotRequest()
        let source = UUID(), session = UUID()
        let scene = StudioScene.demo
        let recorder = try CameraTakeRecorder(request: request, parent: parent, sourceID: source,
            sceneSnapshot: TakeSceneSnapshot(scene: scene))
        let store = LatestVideoFrameStore()
        store.selectSource(source)
        store.beginSession(sourceID: source, sessionID: session)
        XCTAssertTrue(store.startRecording(recorder, sourceID: source))
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        func frame(_ i: Int64) -> VideoFrame {
            let time = CMTime(value: i, timescale: 30)
            return VideoFrame(identifier: UInt64(i), captureTime: time, hostReceiveTime: time,
                colorMetadata: .init(colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil),
                pixelBuffer: pixelBuffer, quality: .nominal)
        }
        let secondary = UUID()
        typealias BandwidthSample = CameraTakeRecorder.BandwidthHistory.Sample
        let primary = BandwidthSample(nodeID: source, name: "Primary", state: .streaming,
            quality: .standard, megabitsPerSecond: 12)
        let initial = BandwidthSample(nodeID: secondary, name: "Secondary", state: .streaming,
            quality: .standard, megabitsPerSecond: 16)
        let jitter = BandwidthSample(nodeID: secondary, name: "Secondary", state: .streaming,
            quality: .standard, megabitsPerSecond: 17)
        let reduced = BandwidthSample(nodeID: secondary, name: "Secondary", state: .streaming,
            quality: .reduced, megabitsPerSecond: 8)
        let slower = BandwidthSample(nodeID: secondary, name: "Secondary", state: .streaming,
            quality: .reduced, megabitsPerSecond: 5)
        let paused = BandwidthSample(nodeID: secondary, name: "Secondary", state: .paused,
            quality: .reduced, megabitsPerSecond: nil)
        let disconnected = BandwidthSample(nodeID: secondary, name: "Secondary", state: .disconnected,
            quality: nil, megabitsPerSecond: nil)
        store.observeRecordingBandwidth([primary, initial], now: 100)
        store.observeRecordingBandwidth([primary, jitter], now: 200)
        store.observeRecordingBandwidth([primary, reduced], now: 300)
        store.observeRecordingBandwidth([slower], now: 400)
        store.observeRecordingBandwidth([paused], now: 500)
        store.observeRecordingBandwidth([disconnected], now: 600)
        store.observeRecordingClock(sourceID: UUID(), freshness: .current, uncertaintyMilliseconds: 100)
        store.observeRecordingClock(sourceID: source, freshness: .current, uncertaintyMilliseconds: 4)
        store.observeRecordingClock(sourceID: source, freshness: .current, uncertaintyMilliseconds: 2)
        store.observeRecordingClock(sourceID: source, freshness: .stale, uncertaintyMilliseconds: 10)
        store.put(frame(1), sourceID: source, sessionID: UUID())
        store.put(frame(2), sourceID: source, sessionID: session)
        store.put(frame(5), sourceID: source, sessionID: session)
        store.beginSession(sourceID: source, sessionID: UUID())
        store.put(frame(4), sourceID: source)
        store.observeRecordingClock(sourceID: source, freshness: .unmeasured, uncertaintyMilliseconds: nil)
        _ = store.stopRecording()
        let url = try await recorder.finish()
        let review = try await TakeReviewService().inspect(directory: url)
        XCTAssertTrue(review.allVerified)
        XCTAssertEqual(review.manifest.provenance?.kind, .recording)
        XCTAssertEqual(review.manifest.provenance?.recording?.inputSequenceGaps, 2)
        let clock = try XCTUnwrap(review.manifest.provenance?.recording?.clock)
        XCTAssertEqual(clock, .init(current: 2, stale: 1, unmeasured: 1, peakUncertaintyMilliseconds: 4))
        let history = try XCTUnwrap(review.manifest.provenance?.recording?.bandwidthHistory)
        XCTAssertEqual(history.events.map(\.elapsedNanoseconds), [0, 0, 200, 300, 400, 500])
        XCTAssertEqual(history.events.map(\.sample), [primary, initial, reduced, slower, paused, disconnected])
        let sceneAsset = try XCTUnwrap(review.manifest.assets.first { $0.role == .scene })
        let archived = try JSONDecoder().decode(TakeSceneSnapshot.self,
            from: Data(contentsOf: url.appendingPathComponent(sceneAsset.relativePath)))
        let service = TakeReviewService()
        let restored = try await service.restoreScene(directory: url, manifest: review.manifest,
            relativePath: sceneAsset.relativePath)
        XCTAssertEqual(restored.id, scene.id)
        XCTAssertTrue(StudioModel().restoreTakeScene(restored))
        XCTAssertEqual(archived.id, scene.id)
        XCTAssertEqual(archived.meshes.map { $0.vertices.count }, scene.meshes.map { $0.vertices.count })
        XCTAssertEqual(archived.meshes.first?.vertices.first?.position, scene.meshes.first?.vertices.first?.position)

        let media = try review.manifest.verifiedPlaybackURL(relativePath: "camera.mov", in: url)
        let playable = try await AVURLAsset(url: media).load(.isPlayable)
        XCTAssertTrue(playable)
        let stats = try JSONDecoder().decode(CameraTakeRecorder.Statistics.self,
            from: Data(contentsOf: url.appendingPathComponent("recording.json")))
        XCTAssertEqual(stats.bandwidthHistory, history)
        XCTAssertEqual(stats.frames, 2)
        XCTAssertEqual(stats.sourceID, source)
        XCTAssertEqual(stats.clock, clock)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [url.lastPathComponent])
        try Data("altered scene".utf8).write(to: url.appendingPathComponent(sceneAsset.relativePath))
        do {
            _ = try await service.restoreScene(directory: url, manifest: review.manifest,
                relativePath: sceneAsset.relativePath)
            XCTFail("A scene changed after review must be rejected")
        } catch TakeManifest.PlaybackError.modified {}

    }

    @MainActor
    func testEmptyRecordingDoesNotPublishTake() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        var recorder: CameraTakeRecorder? = try CameraTakeRecorder(request: StudioModel().takeSnapshotRequest(),
            parent: parent, sourceID: UUID())
        do { _ = try await recorder?.finish(); XCTFail("Empty recording") }
        catch CameraTakeRecorder.Failure.noFrames {}
        recorder = nil
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: parent.path).allSatisfy { $0.hasPrefix(".") })
    }
}

private final class PluginTestSource: VideoSource {
    let descriptor: DeviceDescriptor
    let recordingPlugins: [TakeProvenance.Plugin]

    init(id: UUID, plugin: TakeProvenance.Plugin) {
        descriptor = .init(id: id, displayName: plugin.name, capabilities: [.video])
        recordingPlugins = [plugin]
    }

    func start() throws {}
    func stop() {}
}
