import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

enum StudioGraphicSlot: Sendable {
    case title, background

    var contentTypes: [UTType] {
        switch self {
        case .title: [.svg, .png]
        case .background: [.jpeg, .png]
        }
    }

}

struct StudioGraphic: Sendable {
    let name: String
    let width: Int
    let height: Int
    let rowBytes: Int
    /// Top-left origin, linear sRGB, premultiplied RGBA half floats.
    let pixels: Data
    let encodedImage: Data
    let isJPEG: Bool
    private let gpu = GraphicTextureCache()

    /// Preview and Program refer to the same immutable texture on each device.
    func texture(on device: MTLDevice) throws -> MTLTexture {
        try gpu.texture(for: self, device: device)
    }

    static func load(_ url: URL, into slot: StudioGraphicSlot) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.lowercased()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data: Data
        let permittedTypes: Set<String>
        switch (slot, ext) {
        case (.title, "svg"):
            data = try LumaPaintSVG.rasterize(file)
            permittedTypes = [UTType.png.identifier]
        case (_, "png"):
            data = try read(file, limit: 32 * 1024 * 1024)
            permittedTypes = [UTType.png.identifier]
        case (.background, "jpg"), (.background, "jpeg"):
            data = try read(file, limit: 32 * 1024 * 1024)
            permittedTypes = [UTType.jpeg.identifier]
        default: throw StudioAssetError.unsupported("Graphic format")
        }
        return try decode(data, name: url.lastPathComponent, permittedTypes: permittedTypes)
    }

    private static func read(_ file: FileHandle, limit: Int) throws -> Data {
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard !data.isEmpty, data.count <= limit else { throw StudioAssetError.invalid("Graphic file size") }
        return data
    }

    static func restore(_ entry: TakeManifest.Asset, in directory: URL, manifest: TakeManifest) throws -> Self {
        let data = try manifest.verifiedAssetData(relativePath: entry.relativePath, role: entry.role,
            in: directory, maximumSize: 64 * 1024 * 1024)
        let type = entry.relativePath.hasSuffix(".jpg") ? UTType.jpeg : .png
        return try decode(data, name: entry.displayName ?? entry.relativePath, permittedTypes: [type.identifier])
    }

    private static func decode(_ data: Data, name: String, permittedTypes: Set<String>) throws -> Self {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String?, permittedTypes.contains(type),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height), width * height <= 50_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 3840
              ] as CFDictionary),
              let linear = CGColorSpace(name: CGColorSpace.linearSRGB) else {
            throw StudioAssetError.invalid("Graphic image")
        }
        let rowBytes = (image.width * 8 + 63) & ~63
        let info = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue |
            CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 16, bytesPerRow: rowBytes, space: linear, bitmapInfo: info),
            let address = context.data else { throw StudioAssetError.invalid("Graphic color conversion") }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Self(name: name, width: image.width, height: image.height, rowBytes: context.bytesPerRow,
            pixels: Data(bytes: address, count: context.bytesPerRow * image.height), encodedImage: data,
            isJPEG: type == UTType.jpeg.identifier)
    }
}

private final class GraphicTextureCache: @unchecked Sendable {
    private let lock = NSLock()
    private var textures: [UInt64: MTLTexture] = [:]

    func texture(for image: StudioGraphic, device: MTLDevice) throws -> MTLTexture {
        try lock.withLock {
            if let cached = textures[device.registryID] { return cached }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                width: image.width, height: image.height, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let result = device.makeTexture(descriptor: descriptor) else {
                throw StudioAssetError.invalid("Studio graphic texture")
            }
            image.pixels.withUnsafeBytes { pixels in
                result.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                    withBytes: pixels.baseAddress!, bytesPerRow: image.rowBytes)
            }
            textures[device.registryID] = result
            return result
        }
    }
}

enum LumaPaintSVG {
    static var executable: URL? {
        let name = "vpx-lumapaint-svg"
        let bundle = Bundle.main
        let files = FileManager.default
        if let bundled = bundle.url(forAuxiliaryExecutable: name), files.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        guard bundle.bundleURL.pathExtension != "app" else { return nil }
        let source = URL(fileURLWithPath: #filePath)
        let root = source.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let development = root.appending(path: ".build/lumapaint-svg/release/\(name)")
        return files.isExecutableFile(atPath: development.path) ? development : nil
    }

    static func rasterize(_ file: FileHandle) throws -> Data {
        guard let executable else { throw StudioAssetError.unsupported("LumaPaint SVG helper") }
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.standardInput = file
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Pathological vector assets must not leave the import control stuck.
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
        defer {
            timeout.cancel()
            if process.isRunning { process.terminate(); process.waitUntilExit() }
        }
        let limit = 64 * 1024 * 1024
        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= limit - data.count else { throw StudioAssetError.invalid("SVG raster size") }
            data.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { throw StudioAssetError.invalid("SVG raster") }
        return data
    }
}
