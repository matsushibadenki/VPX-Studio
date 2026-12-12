import Foundation

struct StudioGraphicLayer: Identifiable, Sendable {
    let id = UUID()
    var image: StudioGraphic
    var visible = true
    var layout = SIMD4<Float>(0.5, 0.5, 1, 1) // Center X/Y, scale, opacity.

    static func validates(_ layout: SIMD4<Float>) -> Bool {
        (0...1).contains(layout.x) && (0...1).contains(layout.y) &&
            (0.05...1).contains(layout.z) && (0...1).contains(layout.w)
    }

    var isDisplayed: Bool { visible && layout.w > 0 }
}

/// Backdrop, then the Metal scene and keyed camera, then the titles in back-to-front order.
struct StudioGraphicStack: Sendable {
    static let maximumTitles = 4
    static let maximumPixels = 24 * 1024 * 1024
    var background: StudioGraphicLayer?
    var titles: [StudioGraphicLayer] = []

    var fitsBudget: Bool {
        guard titles.count <= Self.maximumTitles else { return false }
        let layers = titles + (background.map { [$0] } ?? [])
        return layers.reduce(0) { $0 + $1.image.width * $1.image.height } <= Self.maximumPixels
    }

    subscript(id: UUID) -> StudioGraphicLayer? {
        if background?.id == id { return background }
        return titles.first { $0.id == id }
    }

    mutating func edit(_ id: UUID, _ apply: (inout StudioGraphicLayer) -> Void) {
        if let index = titles.firstIndex(where: { $0.id == id }) {
            apply(&titles[index])
        } else if var layer = background, layer.id == id {
            apply(&layer)
            background = layer
        }
    }
}

/// Value snapshots ensure an edit to Preview cannot change Program's layers or order.
struct StudioGraphicBuses {
    private(set) var preview = StudioGraphicStack()
    private(set) var program = StudioGraphicStack()
    private(set) var previewRevision: UUID
    private(set) var programRevision: UUID

    init() {
        let initial = UUID()
        previewRevision = initial
        programRevision = initial
    }

    var hasChanges: Bool { previewRevision != programRevision }

    mutating func setPreview(_ stack: StudioGraphicStack) {
        preview = stack
        previewRevision = UUID()
    }

    mutating func take(_ revision: UUID) -> Bool {
        guard hasChanges, revision == previewRevision else { return false }
        program = preview
        programRevision = revision
        return true
    }
}

enum TakeGraphics {
    static let path = "graphics.json"
    private static let backdropPaths = ["backdrop.png", "backdrop.jpg"]
    private static let titlePaths = (1...StudioGraphicStack.maximumTitles).map { "title-\($0).png" }

    private struct Layout: Codable {
        struct Layer: Codable {
            let path: String
            let placement: SIMD4<Float>
        }
        let schemaVersion: Int
        let background: Layer?
        let titles: [Layer]
    }

    static func validate(assets: [TakeManifest.Asset], recording: Bool) throws {
        let layouts = assets.filter { $0.role == .graphicLayout }
        let backgrounds = assets.filter { $0.role == .graphicBackground }
        let titles = assets.filter { $0.role == .graphicTitle }
        guard !layouts.isEmpty || !backgrounds.isEmpty || !titles.isEmpty else { return }
        guard recording, layouts.count == 1, layouts.first?.relativePath == path,
              backgrounds.count <= 1, backgrounds.allSatisfy({ backdropPaths.contains($0.relativePath) }),
              titles.count <= titlePaths.count, titles.allSatisfy({ titlePaths.contains($0.relativePath) }),
              !backgrounds.isEmpty || !titles.isEmpty else { throw TakeManifest.ValidationError.invalidProvenance }
    }

    static func write(_ stack: StudioGraphicStack, in directory: URL) throws -> [TakeManifest.Asset] {
        let titles = stack.titles.filter(\.isDisplayed)
        let background = stack.background.flatMap { $0.isDisplayed ? $0 : nil }
        guard !titles.isEmpty || background != nil else { return [] }
        var assets: [TakeManifest.Asset] = []
        func writeLayer(_ layer: StudioGraphicLayer, path: String, role: TakeManifest.Asset.Role) throws -> Layout.Layer {
            try layer.image.encodedImage.write(to: directory.appending(path: path), options: .withoutOverwriting)
            assets.append(.init(role: role, relativePath: path, displayName: layer.image.name))
            return .init(path: path, placement: layer.layout)
        }
        let backdrop = try background.map {
            try writeLayer($0, path: $0.image.isJPEG ? "backdrop.jpg" : "backdrop.png", role: .graphicBackground)
        }
        let labels = try titles.enumerated().map { index, layer in
            try writeLayer(layer, path: titlePaths[index], role: .graphicTitle)
        }
        let bytes = try JSONEncoder().encode(Layout(schemaVersion: 1, background: backdrop, titles: labels))
        try bytes.write(to: directory.appending(path: path), options: .withoutOverwriting)
        return [.init(role: .graphicLayout, relativePath: path)] + assets
    }

    static func restore(in directory: URL, manifest: TakeManifest) throws -> StudioGraphicStack {
        guard manifest.assets.contains(where: { $0.role == .graphicLayout }) else { return .init() }
        let bytes = try manifest.verifiedAssetData(relativePath: path, role: .graphicLayout, in: directory, maximumSize: 8192)
        let layout = try JSONDecoder().decode(Layout.self, from: bytes)
        let backgroundPaths = manifest.assets.filter { $0.role == .graphicBackground }.map(\.relativePath)
        let savedTitles = manifest.assets.filter { $0.role == .graphicTitle }.map(\.relativePath)
        guard layout.schemaVersion == 1, (layout.background.map { [$0.path] } ?? []) == backgroundPaths,
              layout.titles.count == savedTitles.count, Set(layout.titles.map(\.path)) == Set(savedTitles) else {
            throw StudioAssetError.invalid("Take graphics layout")
        }
        var pixelBudget = StudioGraphicStack.maximumPixels
        func restoreLayer(_ layer: Layout.Layer, role: TakeManifest.Asset.Role) throws -> StudioGraphicLayer {
            guard StudioGraphicLayer.validates(layer.placement),
                  let asset = manifest.assets.first(where: { $0.role == role && $0.relativePath == layer.path }) else {
                throw StudioAssetError.invalid("Take graphic layer")
            }
            let image = try StudioGraphic.restore(asset, in: directory, manifest: manifest)
            pixelBudget -= image.width * image.height
            guard pixelBudget >= 0 else { throw StudioAssetError.invalid("Take graphics budget") }
            return StudioGraphicLayer(image: image, layout: layer.placement)
        }
        return try StudioGraphicStack(background: layout.background.map { try restoreLayer($0, role: .graphicBackground) },
            titles: layout.titles.map { try restoreLayer($0, role: .graphicTitle) })
    }
}
