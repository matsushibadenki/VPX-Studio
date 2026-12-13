import MetalKit
import CoreMedia
import os

/// SwiftUI changes immutable settings; only the render thread owns the frame pipeline.
final class MetalRenderer: NSObject, MTKViewDelegate {
    private let capture: CompositeCapture
    private let personMatteWorker: PersonMatteWorker
    private let pipeline: MetalFramePipeline
    private let latestVideoFrame: LatestVideoFrameStore
    private let metrics: RealtimeMetricsStore
    private let settingsLock = NSLock()
    private var storedSettings = StudioRenderSettings()
    private let recordsComposite: Bool
    private let didPresentGraphics: (@Sendable (UUID) -> Void)?
    private let lastPresentedGraphicRevision = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private let log = Logger(subsystem: "jp.vpxstudio",category: "renderer")

    init?(pixelFormat: MTLPixelFormat, depthPixelFormat: MTLPixelFormat,
          latestVideoFrame: LatestVideoFrameStore, metrics: RealtimeMetricsStore, recordsComposite: Bool = true,
          didPresentGraphics: (@Sendable (UUID) -> Void)? = nil) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        do { pipeline = try MetalFramePipeline(device: device,pixelFormat: pixelFormat) }
        catch { Logger(subsystem: "jp.vpxstudio",category: "renderer").error("Pipeline: \(error.localizedDescription)"); return nil }
        capture = CompositeCapture(device: device)
        personMatteWorker = PersonMatteWorker(device: device)
        self.latestVideoFrame = latestVideoFrame; self.metrics = metrics
        self.recordsComposite = recordsComposite
        self.didPresentGraphics = didPresentGraphics
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    static func recordingSize(for size: CGSize) -> CGSize {
        let units = floor(min(size.width / 32, size.height / 18))
        return CGSize(width: units * 32, height: units * 18)
    }

    func draw(in view: MTKView) {
        let recorder = recordsComposite ? latestVideoFrame.compositeRecorder : nil
        // The writer and matte index require a constant raster throughout a Take.
        if recorder != nil, view.autoResizeDrawable {
            let size = Self.recordingSize(for: view.drawableSize)
            guard size.width > 0 else { return }
            view.autoResizeDrawable = false
            view.drawableSize = size
        } else if recorder == nil, !view.autoResizeDrawable {
            view.autoResizeDrawable = true
            view.drawableSize = view.convertToBacking(view.bounds).size
        }
        guard let drawable = view.currentDrawable else { return }
        let captureTime = CMClockGetTime(CMClockGetHostTimeClock())
        let now = CACurrentMediaTime(), snapshot = latestVideoFrame.readSnapshot()
        let frame = snapshot.frame
        var settings = settingsLock.withLock { storedSettings }
        if settings.personMatteEnabled, settings.chromaEnabled, let frame {
            settings.personMatte = personMatteWorker.mask(for: frame, source: snapshot.sourceID, now: now)
        }
        do {
            if recorder != nil && settings.debugView != .composite { return }
            let recordFrame: ((MTLCommandBuffer, MTLTexture, MTLTexture?, MTLFence, TakeAuxiliaryFrame) -> Void)?
            if let recorder {
                recordFrame = { command, output, matte, fence, auxiliary in
                    self.capture.encode(output, on: command, to: recorder, at: captureTime,
                        auxiliary: auxiliary, matte: matte, matteFence: fence)
                }
            } else {
                recordFrame = nil
            }
            let command = try pipeline.encode(frame: frame, target: drawable.texture, settings: settings, metrics: metrics,
                now: now, frameSourceID: snapshot.sourceID, capture10Bit: recorder?.preserve10Bit == true, capture: recordFrame)
            command.present(drawable)
            let protection = metrics.read().protection
            let canPresentPreview = protection == .normal || (protection == .inputLost && !settings.protectMissingInput)
            if canPresentPreview, let revision = settings.graphicPreviewRevision, let didPresentGraphics {
                drawable.addPresentedHandler { [lastPresentedGraphicRevision] drawable in
                    guard drawable.presentedTime > 0 else { return }
                    let changed = lastPresentedGraphicRevision.withLock { previous in
                        guard previous != revision else { return false }
                        previous = revision
                        return true
                    }
                    if changed { didPresentGraphics(revision) }
                }
            }
            let captured = protection == .normal ? frame?.telemetry.captured : nil
            drawable.addPresentedHandler { [metrics] drawable in
                metrics.recordPresentation(at: drawable.presentedTime,submitted: now,captureTime: captured)
            }
            metrics.recordFrameSubmitted(at: now,inputFrame: frame,timeoutSeconds: settings.profile.inputTimeoutSeconds,
                                         expectedFramesPerSecond: settings.profile.framesPerSecond, sourceID: snapshot.sourceID)
            command.commit()
        } catch { log.error("Frame encoding failed: \(error.localizedDescription)") }
    }

    func configure(_ settings: StudioRenderSettings) { settingsLock.withLock { storedSettings = settings } }

    func setChromaKey(enabled: Bool, greenThreshold: Float, greenSoftness: Float) {
        settingsLock.withLock {
            storedSettings.chromaEnabled = enabled
            storedSettings.greenThreshold = greenThreshold
            storedSettings.greenSoftness = greenSoftness
        }
    }
    func setFocalLength(_ millimeters: Float) { settingsLock.withLock { storedSettings.camera.setFocalLength(millimeters) } }
    func setRadialDistortion(_ coefficient: Float) { settingsLock.withLock { storedSettings.camera.lens.radialDistortionK1 = coefficient } }
}
