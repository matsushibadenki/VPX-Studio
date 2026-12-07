import CoreMedia
import CoreVideo
import Metal
import XCTest
@testable import VPXStudio

final class KeyComparisonTests: XCTestCase {
    private static let width = 96
    private static let height = 64

    func testSyntheticHairAndVeilEdgeErrorAndFlicker() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let pipeline = try MetalFramePipeline(device: device, pixelFormat: .bgra8Unorm)
        let width = Self.width, height = Self.height
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.renderTarget]
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let source = UUID()
        var settings = StudioRenderSettings()
        settings.inputEncoding = .linear
        settings.chromaEnabled = true
        settings.debugView = .matte
        settings.cleanPlateFixedCamera = true
        settings.profile = .reviewCinema

        let reference = (0..<width * height).map { pixel -> Float in
            let x = pixel % width, y = pixel / width
            if (10..<33).contains(x), (16..<49).contains(y) {
                // Three thin tapered strands with different subpixel coverages.
                let curl = (y / 6) % 3
                switch (x + curl) % 7 {
                case 0: return 0.30
                case 1: return 0.68
                case 2: return 0.46
                default: return 0
                }
            }
            if (52..<76).contains(x), (16..<49).contains(y) {
                // A translucent fabric with a two-pixel falloff along its border.
                let inset = min(x - 52, 75 - x, y - 16, 48 - y)
                return min(0.60, 0.24 + Float(inset) * 0.12)
            }
            return 0
        }
        let empty = try makeFrame(sequence: 0, alpha: Array(repeating: 0, count: width * height))
        let plate = try CleanPlate(binding: .init(sourceID: source, settings: settings, frame: empty, encoding: .linear),
                                   frame: empty)

        func render(_ frame: VideoFrame, settings: StudioRenderSettings,
                    expectedPlateState: CleanPlate.State? = nil) throws -> [UInt8] {
            let metrics = RealtimeMetricsStore()
            let command = try pipeline.encode(frame: frame, target: target, settings: settings,
                metrics: metrics, now: frame.hostReceiveTime.seconds, frameSourceID: source,
                enforceRealtimeGPUDeadline: false)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let snapshot = metrics.read()
            XCTAssertEqual(snapshot.protection, .normal)
            if let expectedPlateState {
                XCTAssertEqual(snapshot.cleanPlateState, expectedPlateState)
            }
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            bytes.withUnsafeMutableBytes {
                target.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                    from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            return bytes
        }

        let hair = reference.indices.filter { $0 % width < 36 && reference[$0] > 0 }
        let fabric = reference.indices.filter { $0 % width > 50 && reference[$0] > 0 && reference[$0] < 0.60 }
        let samples = hair + fabric
        var results: [(hair: Double, fabric: Double, flicker: Double)] = []
        for usePlate in [false, true] {
            settings.cleanPlate = usePlate ? plate : nil
            var errors: [[Double]] = []
            for index in 0..<12 {
                let shift = index / 3
                let shifted = reference.indices.map { pixel in
                    pixel % width < shift ? Float(0) : reference[pixel - shift]
                }
                let frame = try makeFrame(sequence: UInt64(index + 1), alpha: shifted,
                                          greenOffset: [-0.016, 0, 0.016][index % 3])
                let output = try render(frame, settings: settings, expectedPlateState: usePlate ? .matched : nil)
                // Align the known translation before counting temporal variation.
                errors.append(samples.map { pixel in Double(output[(pixel + shift) * 4]) / 255 - Double(reference[pixel]) })
            }
            func mae(_ region: Range<Int>) -> Double {
                let absoluteErrors = errors.flatMap { $0[region].map(abs) }
                return absoluteErrors.reduce(0, +) / Double(absoluteErrors.count)
            }
            let variation = zip(errors, errors.dropFirst()).flatMap { pair in
                zip(pair.0, pair.1).map { abs($0 - $1) }
            }
            let result = (mae(0..<hair.count), mae(hair.count..<samples.count),
                          variation.reduce(0, +) / Double(variation.count))
            results.append(result)
            print(String(format: "Synthetic key (plate=%@): hair MAE %.4f, fabric MAE %.4f, alpha flicker %.4f",
                         usePlate.description, result.0, result.1, result.2))
        }
        XCTAssertLessThan(results[1].hair, results[0].hair)
        XCTAssertLessThan(results[1].fabric, results[0].fabric)
        XCTAssertLessThan(results[1].flicker, results[0].flicker)
        // The pre-compensation run on this fixture measured 0.1587, 0.1507 and 0.0437.
        XCTAssertLessThanOrEqual(results[1].hair, 0.1587 + 0.001)
        XCTAssertLessThanOrEqual(results[1].fabric, 0.1507 + 0.001)
        XCTAssertLessThanOrEqual(results[1].flicker, 0.0437 * 0.95)

        let changedBackground = try makeFrame(sequence: 19, alpha: reference, greenOffset: 0.10)
        let rejected = try render(changedBackground, settings: settings, expectedPlateState: .backgroundMismatch)
        settings.cleanPlate = nil
        XCTAssertEqual(try render(changedBackground, settings: settings), rejected)
        settings.cleanPlate = plate

        // The grid uses the same output path for the alpha and composite quadrants.
        let frame = try makeFrame(sequence: 20, alpha: reference)
        settings.debugView = .keyComparison
        let grid = try render(frame, settings: settings)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            let offset = (y * width + x) * 4
            return Array(grid[offset..<(offset + 3)])
        }
        XCTAssertGreaterThan(pixel(2, 2)[1], 100) // Input background.
        XCTAssertGreaterThan(pixel(width / 2 + 2, 2)[1], 100) // Clean plate.
        XCTAssertEqual(pixel(2, height / 2 + 2), [0, 0, 0]) // Background alpha.
        XCTAssertNotEqual(pixel(width / 2 + 2, height / 2 + 2), pixel(2, 2)) // CG composite.

        settings.cleanPlateFixedCamera = false
        let mismatched = try render(frame, settings: settings)
        let plateOffset = (width * 2 + width / 2 + 2) * 4
        XCTAssertEqual(mismatched[plateOffset + 1], grid[plateOffset + 1])
    }

    private func makeFrame(sequence: UInt64, alpha: [Float], greenOffset: Float = 0) throws -> VideoFrame {
        let width = Self.width, height = Self.height
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width {
                let a = alpha[y * width + x]
                let redBlue = UInt32(((0.10 * (1 - a) + 0.32 * a) * 255).rounded())
                let green = UInt32((((0.54 + greenOffset) * (1 - a) + 0.32 * a) * 255).rounded())
                row[x] = 0xFF000000 | (redBlue << 16) | (green << 8) | redBlue
            }
        }
        let time = CMTime(value: Int64(sequence), timescale: 60)
        return VideoFrame(identifier: sequence, captureTime: time, hostReceiveTime: time,
            colorMetadata: .init(colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil),
            pixelBuffer: pixels, quality: .nominal, telemetry: .init(captured: time.seconds))
    }
}
