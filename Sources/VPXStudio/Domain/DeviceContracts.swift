import VPXCaptureProtocol
import CoreMedia
import CoreVideo
import Foundation
import simd

enum StreamQuality: String, Codable, CaseIterable {
    case nominal
    case degraded
    case estimated
    case lost
}

enum DeviceCapability: String, Codable, Hashable {
    case video
    case pose
    case lens
    case depth
    case timecode
    case imu
    case timeSync

    // Control capabilities are declared by each adapter for its connected equipment.
    // Gimbal axes and motion modes are independent. A move requires both.
    case cameraRecordingControl
    case cameraExposureControl
    case cameraFocusControl
    case cameraZoomControl
    case gimbalPanControl
    case gimbalTiltControl
    case gimbalRollControl
    case gimbalAngleControl
    case gimbalSpeedControl
    case gimbalStopControl
    case deviceControlStatus
}

struct DeviceDescriptor: Identifiable, Hashable {
    let id: UUID
    let displayName: String
    let capabilities: Set<DeviceCapability>
}

struct ClockSample {
    let sourceTime: CMTime
    let hostTime: CMTime
    let uncertaintyMilliseconds: Double
}

struct VideoColorMetadata: Codable, Equatable, Sendable {
    let colorPrimaries: String?
    let transferFunction: String?
    let yCbCrMatrix: String?

    var summary: String {
        [colorPrimaries, transferFunction, yCbCrMatrix]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    static func read(from pixelBuffer: CVPixelBuffer) -> VideoColorMetadata {
        func attachment(_ key: CFString) -> String? {
            CVBufferCopyAttachment(pixelBuffer, key, nil) as? String
        }

        return VideoColorMetadata(
            colorPrimaries: attachment(kCVImageBufferColorPrimariesKey),
            transferFunction: attachment(kCVImageBufferTransferFunctionKey),
            yCbCrMatrix: attachment(kCVImageBufferYCbCrMatrixKey)
        )
    }
}

struct VideoFrame {
    let identifier: UInt64
    let captureTime: CMTime
    /// Host monotonic time at which the adapter received this frame.
    let hostReceiveTime: CMTime
    let colorMetadata: VideoColorMetadata
    let pixelBuffer: CVPixelBuffer
    let quality: StreamQuality
    var telemetry = FrameTelemetry()
    var capturedLens: CaptureLensMetadata?
    var arKitCaptureNanoseconds: UInt64?
}

struct PoseSample {
    let timestamp: CMTime
    let transform: simd_float4x4
    let linearVelocity: SIMD3<Float>
    let angularVelocity: SIMD3<Float>
    let quality: StreamQuality
}

struct LensSample {
    let timestamp: CMTime
    let focalLengthMillimeters: Float
    let focusDistanceMeters: Float
    let apertureFStop: Float
    let quality: StreamQuality
}

struct DepthFrame {
    let captureTime: CMTime
    let pixelBuffer: CVPixelBuffer
    let quality: StreamQuality
}

protocol VideoSource: AnyObject {
    /// Plug-ins used to deliver this source's frames. Built-in adapters may use an empty list.
    var recordingPlugins: [TakeProvenance.Plugin] { get }
    var descriptor: DeviceDescriptor { get }
    func start() throws
    func stop()
}

extension VideoSource {
    var recordingPlugins: [TakeProvenance.Plugin] { [] }
}

protocol PoseSource: AnyObject {
    var descriptor: DeviceDescriptor { get }
    func start() throws
    func stop()
}
