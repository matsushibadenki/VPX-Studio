import AVFoundation
import MetalKit
import UniformTypeIdentifiers

/// Owns the fixed-resolution streaming render and encodes media on a serial queue.
final class LiveStreamSession: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    static let width = 1280
    static let height = 720
    private let queue = DispatchQueue(label: "studio.vpx.live-stream-render", qos: .userInitiated)
    private let settingsLock = NSLock()
    private var settings: StudioRenderSettings
    private var failure: LiveStreamFailure?
    private var stopped = false
    private var videoDrops = 0
    private var audioDrops = 0
    private let audioSlots = DispatchSemaphore(value: 8)
    private let frames: LatestVideoFrameStore
    private let pipeline: MetalFramePipeline
    private let program: MTLTexture
    private let personMatteWorker: PersonMatteWorker
    private let metrics = RealtimeMetricsStore()
    private var textureCache: CVMetalTextureCache?
    private let writer = AVAssetWriter(contentType: .mpeg4Movie)
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let publisher: RTMPPublisher
    private var timer: DispatchSourceTimer?
    private var startTime: CMTime?
    private var lastAudio: CMTime?

    struct Status: Equatable {
        var state: RTMPPublisher.State
        var videoDrops: Int
        var audioDrops: Int
        var protection: OutputProtection = .normal
    }

    var status: Status {
        settingsLock.withLock {
            Status(state: failure.map(RTMPPublisher.State.failed) ?? publisher.state, videoDrops: videoDrops, audioDrops: audioDrops, protection: metrics.read().protection)
        }
    }

    init(destination: LiveStreamDestination, executable: URL, frames: LatestVideoFrameStore,
         settings: StudioRenderSettings) throws {
        self.frames = frames
        self.settings = settings
        guard let device = MTLCreateSystemDefaultDevice() else { throw LiveStreamFailure.encoderFailed }
        pipeline = try MetalFramePipeline(device: device, pixelFormat: .bgra8Unorm_srgb)
        personMatteWorker = PersonMatteWorker(device: device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: Self.width, height: Self.height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        guard let program = device.makeTexture(descriptor: descriptor) else { throw LiveStreamFailure.encoderFailed }
        self.program = program
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache) == kCVReturnSuccess else {
            throw LiveStreamFailure.encoderFailed
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Self.width, AVVideoHeightKey: Self.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoAllowFrameReorderingKey: false
            ]
        ])
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000
        ])
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Self.width, kCVPixelBufferHeightKey as String: Self.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        video.expectsMediaDataInRealTime = true
        audio.expectsMediaDataInRealTime = true
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.initialSegmentStartTime = .zero
        writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 1)
        guard writer.canAdd(video), writer.canAdd(audio) else { throw LiveStreamFailure.encoderFailed }
        writer.add(video)
        writer.add(audio)
        publisher = try RTMPPublisher(destination: destination, executable: executable)
        super.init()
        writer.delegate = self
    }

    func update(_ settings: StudioRenderSettings) {
        settingsLock.withLock { self.settings = settings }
    }

    func start() {
        queue.async { [self] in
            guard !settingsLock.withLock({ stopped }), startTime == nil else { return }
            guard writer.startWriting() else { fail(); return }
            writer.startSession(atSourceTime: .zero)
            startTime = CMClockGetTime(CMClockGetHostTimeClock())
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.render() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        let shouldStop = settingsLock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldStop else { return }
        publisher.stop()
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            if writer.status == .writing { writer.cancelWriting() }
        }
    }

    func submitAudio(_ buffer: CMSampleBuffer, at time: CMTime) {
        guard audioSlots.wait(timeout: .now()) == .success else {
            settingsLock.withLock { audioDrops += 1 }
            return
        }
        let sample = AudioSample(buffer: buffer, time: time)
        queue.async { [self] in
            defer { audioSlots.signal() }
            guard let startTime, !settingsLock.withLock({ stopped }), writer.status == .writing else { return }
            let pts = sample.time - startTime
            guard pts.isNumeric, pts >= .zero, lastAudio.map({ pts > $0 }) ?? true else { return }
            guard audio.isReadyForMoreMediaData else {
                settingsLock.withLock { audioDrops += 1 }
                return
            }
            do {
                let shift = pts - sample.buffer.presentationTimeStamp
                let timing = try sample.buffer.sampleTimingInfos().map {
                    CMSampleTimingInfo(duration: $0.duration, presentationTimeStamp: $0.presentationTimeStamp + shift,
                        decodeTimeStamp: $0.decodeTimeStamp.isNumeric ? $0.decodeTimeStamp + shift : .invalid)
                }
                let adjusted = try CMSampleBuffer(copying: sample.buffer, withNewTiming: timing)
                guard audio.append(adjusted) else { fail(); return }
                lastAudio = pts
            } catch { fail() }
        }
    }

    private struct AudioSample: @unchecked Sendable {
        let buffer: CMSampleBuffer
        let time: CMTime
    }

    private func render() {
        guard let startTime, !settingsLock.withLock({ stopped }) else { return }
        if case .failed = publisher.state { timer?.cancel(); return }
        guard writer.status == .writing else { fail(); return }
        guard video.isReadyForMoreMediaData else { settingsLock.withLock { videoDrops += 1 }; return }
        autoreleasepool {
            do {
                let time = CMClockGetTime(CMClockGetHostTimeClock())
                let now = time.seconds
                let snapshot = frames.readSnapshot()
                var settings = settingsLock.withLock { self.settings }
                settings.debugView = .composite
                settings.protectMissingInput = true
                if settings.personMatteEnabled, settings.chromaEnabled, let frame = snapshot.frame {
                    settings.personMatte = personMatteWorker.mask(for: frame, source: snapshot.sourceID, now: now)
                }
                let command = try pipeline.encode(frame: snapshot.frame, target: program, settings: settings,
                    metrics: metrics, now: now, frameSourceID: snapshot.sourceID)
                // Commit even when allocation or copying fails. The pipeline tracks command completion.
                var buffer: CVPixelBuffer?
                var reference: CVMetalTexture?
                if let textureCache, let pool = pixels.pixelBufferPool,
                   CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer,
                   CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, .bgra8Unorm,
                    Self.width, Self.height, 0, &reference) == kCVReturnSuccess,
                   let reference, let destination = CVMetalTextureGetTexture(reference),
                   let blit = command.makeBlitCommandEncoder() {
                    blit.copy(from: program, to: destination)
                    blit.endEncoding()
                    command.commit()
                    withExtendedLifetime(reference) { command.waitUntilCompleted() }
                    guard command.status == .completed else { fail(); return }
                    guard !settingsLock.withLock({ stopped }) else { return }
                    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
                    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                    guard pixels.append(buffer, withPresentationTime: time - startTime) else { fail(); return }
                } else {
                    command.commit()
                    command.waitUntilCompleted()
                    fail()
                }
            } catch { fail() }
        }
    }

    private func fail() {
        settingsLock.withLock { failure = .encoderFailed }
        stop()
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType) {
        publisher.enqueue(data)
    }
}
