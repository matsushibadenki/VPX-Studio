import XCTest
import CoreVideo
import CoreMedia
import MetalKit
import ImageIO
import UniformTypeIdentifiers
import simd
@testable import VPXStudio

func writeStudioGraphicFixture(to url: URL, type: UTType, green: Bool = false) throws {
    let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 9,
        bitsPerComponent: 8, bytesPerRow: 64, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    if type == .png {
        context.setFillColor(red: green ? 0 : 1, green: green ? 1 : 0, blue: 0, alpha: 0.5)
        context.fill(CGRect(x: 0, y: 5, width: 16, height: 4))
    } else {
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 9))
    }
    let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
}

final class PhaseOneTests: XCTestCase {
    func testPNGTitleCompositesOverJPEGBackdropInLinearSpace() throws {
        try verifyGraphics(titleType: .png)
    }

    func testLumaPaintSVGTitlePreservesTransparency() throws {
        guard LumaPaintSVG.executable != nil else { throw XCTSkip("LumaPaint SVG helper is not installed") }
        try verifyGraphics(titleType: .svg)
    }

    private func verifyGraphics(titleType: UTType) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let titleURL = directory.appendingPathComponent("title.\(titleType == .svg ? "svg" : "png")")
        let backgroundURL = directory.appendingPathComponent("background.jpg")
        if titleType == .svg {
            try """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 9">
            <rect width="16" height="4" fill="#f00" fill-opacity="0.5"/>
            </svg>
            """.write(to: titleURL, atomically: true, encoding: .utf8)
        } else {
            try writeStudioGraphicFixture(to: titleURL, type: .png)
        }
        try writeStudioGraphicFixture(to: backgroundURL, type: .jpeg)
        var settings = StudioRenderSettings()
        settings.scene.meshes = []
        settings.chromaEnabled = true
        settings.graphics.titles = [.init(image: try StudioGraphic.load(titleURL, into: .title))]
        settings.graphics.background = .init(image: try StudioGraphic.load(backgroundURL, into: .background))
        let size = SIMD2(32, 18)
        let frame = try image(color: 0xFF00FF00)
        let output = try render(frame, settings: settings, wholeFrame: true, size: size).0
        func pixel(_ output: [UInt8], x: Int, y: Int) -> [UInt8] {
            let offset = (y * size.x + x) * 4
            return Array(output[offset..<(offset + 4)])
        }
        let blend = pixel(output, x: 16, y: 3)
        XCTAssertEqual(Int(blend[0]), 188, accuracy: 4)
        XCTAssertEqual(Int(blend[1]), 0, accuracy: 3)
        XCTAssertEqual(Int(blend[2]), 188, accuracy: 4)
        let background = pixel(output, x: 16, y: 15)
        XCTAssertEqual(Int(background[0]), 255, accuracy: 4)
        XCTAssertEqual(Int(background[2]), 0, accuracy: 3)

        settings.graphics.titles[0].layout = SIMD4(0.75, 0.75, 0.5, 1)
        let moved = try render(frame, settings: settings, wholeFrame: true, size: size).0
        XCTAssertEqual(pixel(moved, x: 16, y: 3), background)
        XCTAssertEqual(pixel(moved, x: 24, y: 11), blend)

        let secondURL = directory.appendingPathComponent("second.png")
        try writeStudioGraphicFixture(to: secondURL, type: .png, green: true)
        settings.graphics.titles[0].layout = SIMD4(0.5, 0.5, 1, 1)
        settings.graphics.titles.append(.init(image: try StudioGraphic.load(secondURL, into: .title)))
        let twoTitles = try render(frame, settings: settings, wholeFrame: true, size: size).0
        let frontGreen = pixel(twoTitles, x: 16, y: 3)
        XCTAssertEqual(Int(frontGreen[2]), 137, accuracy: 4)
        XCTAssertEqual(Int(frontGreen[1]), 188, accuracy: 4)
        settings.graphics.titles.swapAt(0, 1)
        let reversed = try render(frame, settings: settings, wholeFrame: true, size: size).0
        let frontRed = pixel(reversed, x: 16, y: 3)
        XCTAssertEqual(Int(frontRed[2]), 188, accuracy: 4)
        XCTAssertEqual(Int(frontRed[1]), 137, accuracy: 4)
    }

    @MainActor
    func testGraphicsTakeRequiresTheLatestPresentedPreview() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try writeStudioGraphicFixture(to: file, type: .png)
        let studio = StudioModel()
        await studio.loadGraphic(from: file, into: .title)
        let firstRevision = studio.graphicBuses.previewRevision
        let layer = try XCTUnwrap(studio.graphicBuses.preview.titles.first)
        studio.takeGraphics()
        XCTAssertTrue(studio.graphicBuses.program.titles.isEmpty)
        studio.notePresentedGraphics(firstRevision)
        studio.takeGraphics()
        XCTAssertEqual(studio.graphicBuses.program.titles.first?.id, layer.id)
        studio.editGraphic(layer.id) { $0.visible = false }
        studio.notePresentedGraphics(firstRevision)
        studio.takeGraphics()
        XCTAssertEqual(studio.graphicBuses.program.titles.first?.visible, true)
        studio.notePresentedGraphics(studio.graphicBuses.previewRevision)
        studio.takeGraphics()
        XCTAssertEqual(studio.graphicBuses.program.titles.first?.visible, false)
    }

    func testThreeXPBRTexturesSurviveSealedSceneRestoreAndRender() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXNormals", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let material = try XCTUnwrap(scene.meshes.first?.material)
        XCTAssertEqual(material.metallic, 0.2, accuracy: 0.001)
        XCTAssertEqual(material.roughness, 0.65, accuracy: 0.001)
        XCTAssertNotNil(material.normalTexture)
        XCTAssertEqual(material.normalScale, 0.75)
        let vertex = try XCTUnwrap(scene.meshes.first?.vertices.first)
        XCTAssertEqual(vertex.normal.x, -0.4472, accuracy: 0.001)
        XCTAssertEqual(vertex.normal.z, 0.8944, accuracy: 0.001)
        XCTAssertEqual(vertex.tangent, SIMD4<Float>(-1, 0, 0, -1))
        XCTAssertNotNil(material.baseTexture)
        XCTAssertNotNil(material.metallicRoughnessTexture)
        XCTAssertEqual(scene.meshes.first?.vertices.first?.uv, SIMD2<Float>(0, 1))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let scenePath = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(scenePath))
        var manifest = TakeManifest(id: UUID(), name: "Textured fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: scenePath)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: scenePath)
        XCTAssertEqual(restored.meshes.first?.material.baseTexture, material.baseTexture)
        XCTAssertEqual(restored.meshes.first?.material.metallicRoughnessTexture, material.metallicRoughnessTexture)
        XCTAssertEqual(restored.meshes.first?.material.normalTexture, material.normalTexture)
        XCTAssertEqual(restored.meshes.first?.vertices.first?.normal, vertex.normal)
        XCTAssertEqual(restored.meshes.first?.vertices.first?.tangent, vertex.tangent)
        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let textured = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, textured)
        settings.scene.meshes[0].material.normalTexture = nil
        XCTAssertNotEqual(try render(nil, settings: settings).0, textured)
        settings.scene.meshes[0].material.baseTexture = nil
        settings.scene.meshes[0].material.metallicRoughnessTexture = nil
        XCTAssertNotEqual(try render(nil, settings: settings).0, textured)
    }

    func testThreeXAlphaAndDoubleSidedSurviveTakeRestoreAndRender() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXAlpha", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let material = scene.meshes[0].material
        XCTAssertEqual(material.alphaMode, .mask)
        XCTAssertEqual(material.alphaCutoff, 0.35)
        XCTAssertEqual(material.doubleSided, true)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(path))
        var manifest = TakeManifest(id: UUID(), name: "Alpha fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: path)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: path)
        XCTAssertEqual(restored.meshes[0].material.alphaMode, material.alphaMode)
        XCTAssertEqual(restored.meshes[0].material.alphaCutoff, material.alphaCutoff)
        XCTAssertEqual(restored.meshes[0].material.doubleSided, material.doubleSided)

        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let visible = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, visible)
        settings.scene.meshes[0].material.alphaCutoff = nil // Default 0.5 rejects 0.8 × 128/255.
        settings.scene.meshes[0].material.doubleSided = false
        let background = try render(nil, settings: settings).0
        XCTAssertNotEqual(background, visible)
        settings.scene.meshes[0].material.alphaMode = .opaque
        XCTAssertEqual(try render(nil, settings: settings).0, visible)
        settings.scene.meshes[0].material.alphaMode = .blend
        let blended = try render(nil, settings: settings).0
        XCTAssertNotEqual(blended, background)
        XCTAssertNotEqual(blended, visible)

        settings.scene.meshes[0].material.alphaMode = .opaque
        settings.scene.meshes[0].vertices.swapAt(1, 2)
        XCTAssertEqual(try render(nil, settings: settings).0, background)
        settings.scene.meshes[0].material.doubleSided = true
        let backFace = try render(nil, settings: settings).0
        XCTAssertNotEqual(backFace, background)
        XCTAssertNotEqual(backFace, visible)
    }

    func testThreeXEmissionAndAOSurviveTakeRestoreAndRender() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXEmissionAO", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let material = scene.meshes[0].material
        XCTAssertEqual(material.emissiveFactor, SIMD3<Float>(0.5, 0.75, 0.25))
        XCTAssertEqual(material.occlusionStrength, 0.6)
        XCTAssertNotNil(material.emissiveTexture)
        XCTAssertEqual(material.emissiveTexture, material.occlusionTexture)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(path))
        var manifest = TakeManifest(id: UUID(), name: "Emission and AO fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: path)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: path)
        XCTAssertEqual(restored.meshes[0].material.emissiveFactor, material.emissiveFactor)
        XCTAssertEqual(restored.meshes[0].material.emissiveTexture, material.emissiveTexture)
        XCTAssertEqual(restored.meshes[0].material.occlusionTexture, material.occlusionTexture)
        XCTAssertEqual(restored.meshes[0].material.occlusionStrength, material.occlusionStrength)

        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let original = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, original)

        // Isolate emission from both direct and ambient lighting.
        settings.scene.lightIntensity = 0
        settings.scene.meshes[0].material.baseColor = SIMD4(0, 0, 0, 1)
        settings.scene.meshes[0].material.emissiveFactor = SIMD3(repeating: 1)
        let emission = try render(nil, settings: settings).0
        for (actual, expected) in zip(emission, [128, 192, 64, 255]) {
            XCTAssertEqual(Double(actual), Double(expected), accuracy: 2)
        }
        settings.scene.meshes[0].material.occlusionStrength = 0
        XCTAssertEqual(try render(nil, settings: settings).0, emission)

        // With emission and direct lighting off, AO scales only the ambient term.
        settings.scene.meshes[0].material.baseColor = SIMD4(1, 1, 1, 1)
        settings.scene.meshes[0].material.emissiveFactor = nil
        settings.scene.meshes[0].material.occlusionStrength = 1
        let ambientOccluded = try render(nil, settings: settings).0
        for channel in ambientOccluded.prefix(3) {
            XCTAssertEqual(Double(channel), 23, accuracy: 2) // sRGB(0.035 × 64/255)
        }
        settings.scene.meshes[0].material.occlusionStrength = 0
        let ambientUnoccluded = try render(nil, settings: settings).0
        XCTAssertGreaterThan(ambientUnoccluded[0], ambientOccluded[0])
    }

    func testThreeXSelectsTextureUVSetsAndRestoresThemFromTake() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXUVSets", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let mesh = scene.meshes[0]
        XCTAssertEqual(mesh.vertices.first?.uv, SIMD2<Float>(0.25, 0.5))
        XCTAssertEqual(mesh.vertices.first?.uv1, SIMD2<Float>(0.75, 0.5))
        XCTAssertEqual(mesh.material.textureUVSets?.emissive, .zero)
        XCTAssertEqual(mesh.material.textureUVSets?.occlusion, .one)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(path))
        var manifest = TakeManifest(id: UUID(), name: "UV fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: path)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: path)
        XCTAssertEqual(restored.meshes[0].vertices.first?.uv1, mesh.vertices.first?.uv1)
        XCTAssertEqual(restored.meshes[0].material.textureUVSets?.occlusion, .one)

        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let original = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, original)

        // UV0 samples red and UV1 samples green in the shared image.
        settings.scene.lightIntensity = 0
        settings.scene.meshes[0].material.emissiveFactor = nil
        let occluded = try render(nil, settings: settings).0
        settings.scene.meshes[0].material.textureUVSets?.occlusion = .zero
        XCTAssertGreaterThan(try render(nil, settings: settings).0[2], occluded[2])
        settings.scene.meshes[0].material.baseColor = SIMD4(0, 0, 0, 1)
        settings.scene.meshes[0].material.emissiveFactor = SIMD3(repeating: 1)
        XCTAssertEqual(try render(nil, settings: settings).0, [0, 0, 255, 255])
        settings.scene.meshes[0].material.textureUVSets?.emissive = .one
        XCTAssertEqual(try render(nil, settings: settings).0, [0, 255, 0, 255])

        settings.scene.meshes[0].vertices[0].uv1 = nil
        XCTAssertThrowsError(try TakeSceneSnapshot(scene: settings.scene).restore())
    }

    func testThreeXMaterialSamplersSurviveTakeRestoreAndRender() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXSamplers", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let samplers = try XCTUnwrap(scene.meshes[0].material.textureSamplers)
        XCTAssertEqual(samplers.emissive, .init(wrapS: .clampToEdge, wrapT: .repeatTile, magFilter: .nearest, minFilter: .linear))
        XCTAssertEqual(samplers.occlusion, .init(wrapS: .mirroredRepeat, wrapT: .clampToEdge, magFilter: .linear, minFilter: .linearMipmapLinear))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(path))
        var manifest = TakeManifest(id: UUID(), name: "Sampler fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: path)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: path)
        XCTAssertEqual(restored.meshes[0].material.textureSamplers?.emissive, samplers.emissive)
        XCTAssertEqual(restored.meshes[0].material.textureSamplers?.occlusion, samplers.occlusion)

        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let original = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, original)

        settings.scene.lightIntensity = 0
        settings.scene.meshes[0].material.baseColor = SIMD4(0, 0, 0, 1)
        settings.scene.meshes[0].material.emissiveFactor = SIMD3(repeating: 1)
        XCTAssertEqual(try render(nil, settings: settings).0, [0, 255, 0, 255]) // Clamp U=1.25 to green.
        settings.scene.meshes[0].material.textureSamplers?.emissive?.wrapS = .repeatTile
        XCTAssertEqual(try render(nil, settings: settings).0, [0, 0, 255, 255])
        settings.scene.meshes[0].material.textureSamplers?.emissive?.wrapS = .mirroredRepeat
        XCTAssertEqual(try render(nil, settings: settings).0, [0, 255, 0, 255])
        for index in settings.scene.meshes[0].vertices.indices {
            settings.scene.meshes[0].vertices[index].uv = SIMD2(0.375, 0.5)
        }
        XCTAssertEqual(try render(nil, settings: settings).0, [0, 0, 255, 255])
        settings.scene.meshes[0].material.textureSamplers?.emissive?.magFilter = .linear
        let filtered = try render(nil, settings: settings).0
        XCTAssertEqual(Double(filtered[1]), 137, accuracy: 2) // sRGB(0.25)
        XCTAssertEqual(Double(filtered[2]), 225, accuracy: 2) // sRGB(0.75)

        for index in settings.scene.meshes[0].vertices.indices {
            let x = settings.scene.meshes[0].vertices[index].position.x
            settings.scene.meshes[0].vertices[index].uv = SIMD2(x * 1024, 0.5)
        }
        settings.scene.meshes[0].material.textureSamplers?.emissive?.minFilter = .nearest
        let nearest = try render(nil, settings: settings).0
        XCTAssertEqual(min(nearest[1], nearest[2]), 0)
        settings.scene.meshes[0].material.textureSamplers?.emissive?.minFilter = .linearMipmapLinear
        let mipmapped = try render(nil, settings: settings).0
        XCTAssertGreaterThan(min(mipmapped[1], mipmapped[2]), 100)
        XCTAssertEqual(Double(mipmapped[1]), Double(mipmapped[2]), accuracy: 2)
    }

    func testThreeXTextureTransformsSurviveTakeRestoreAndRender() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXTextureTransforms", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let material = scene.meshes[0].material
        XCTAssertEqual(material.textureUVSets?.emissive, .one)
        let emissive = try XCTUnwrap(material.textureTransforms?.emissive)
        XCTAssertEqual(emissive.offset, SIMD2(0.875, 0.125))
        XCTAssertEqual(emissive.scale, SIMD2(0.5, 0.5))
        XCTAssertEqual(emissive.rotation, .pi / 2, accuracy: 0.000001)
        XCTAssertEqual(material.textureTransforms?.occlusion, SceneTextureTransform(offset: SIMD2(-0.5, 0)))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(path))
        var manifest = TakeManifest(id: UUID(), name: "UV transform fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: path)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: path)
        XCTAssertEqual(restored.meshes[0].material.textureUVSets?.emissive, .one)
        XCTAssertEqual(restored.meshes[0].material.textureTransforms?.emissive, material.textureTransforms?.emissive)
        XCTAssertEqual(restored.meshes[0].material.textureTransforms?.occlusion, material.textureTransforms?.occlusion)

        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let original = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, original)

        settings.scene.lightIntensity = 0
        settings.scene.meshes[0].material.emissiveFactor = nil
        let ambient = try render(nil, settings: settings).0
        settings.scene.meshes[0].material.textureTransforms?.occlusion = nil
        XCTAssertLessThan(try render(nil, settings: settings).0[2], ambient[2])

        settings.scene.meshes[0].material.baseColor = SIMD4(0, 0, 0, 1)
        settings.scene.meshes[0].material.emissiveFactor = SIMD3(repeating: 1)
        let transformed = try render(nil, settings: settings).0
        // UV1 (0.75, 0.5) maps to (0.625, 0.5), blending 25% red and 75% green.
        XCTAssertEqual(Double(transformed[2]), 137, accuracy: 2)
        XCTAssertEqual(Double(transformed[1]), 225, accuracy: 2)
        settings.scene.meshes[0].material.textureTransforms?.emissive = nil
        XCTAssertEqual(try render(nil, settings: settings).0, [0, 255, 0, 255])
    }

    func testThreeXUnlitIgnoresLightingAndSurvivesTakeRestore() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXUnlit", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let mesh = scene.meshes[0]
        XCTAssertEqual(mesh.material.unlit, true)
        XCTAssertEqual(mesh.material.alphaMode, .mask)
        XCTAssertEqual(mesh.material.doubleSided, true)
        XCTAssertEqual(mesh.material.textureTransforms?.base?.offset, SIMD2(0.125, 0.25))
        let vertexColor = try XCTUnwrap(mesh.vertices.first?.color)
        XCTAssertEqual(vertexColor.x, 128 / 255, accuracy: 0.000001)
        XCTAssertEqual(vertexColor.z, 64 / 255, accuracy: 0.000001)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(path))
        var manifest = TakeManifest(id: UUID(), name: "Unlit fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: path)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: path)
        XCTAssertEqual(restored.meshes[0].material.unlit, true)
        XCTAssertEqual(restored.meshes[0].vertices.first?.color, vertexColor)

        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let original = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, original)
        settings.scene.lightIntensity = 0
        settings.scene.lightDirection = SIMD3(0, 0, -1)
        settings.scene.lightColor = SIMD3(0, 0, 1)
        XCTAssertEqual(try render(nil, settings: settings).0, original)
        settings.scene.meshes[0].material.unlit = false
        XCTAssertNotEqual(try render(nil, settings: settings).0, original)

        settings.scene.meshes[0].material.unlit = true
        settings.scene.meshes[0].material.alphaCutoff = nil // Default 0.5 rejects the textured alpha.
        let background = try render(nil, settings: settings).0
        XCTAssertNotEqual(background, original)
        settings.scene.meshes[0].material.baseTexture = nil
        settings.scene.meshes[0].material.alphaMode = .opaque
        settings.scene.meshes[0].material.baseColor = SIMD4(repeating: 1)
        let flat = try render(nil, settings: settings).0
        XCTAssertEqual(Double(flat[2]), 188, accuracy: 2) // sRGB(128/255)
        XCTAssertEqual(flat[1], 255)
        XCTAssertEqual(Double(flat[0]), 137, accuracy: 2) // sRGB(64/255)
    }

    func testThreeXPunctualLightsSurviveTakeRestoreAndRender() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXPunctualLights", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let lights = try XCTUnwrap(scene.punctualLights)
        XCTAssertEqual(lights.count, 3)
        let directional = try XCTUnwrap(lights.first { $0.kind == .directional })
        let point = try XCTUnwrap(lights.first { $0.kind == .point })
        let spot = try XCTUnwrap(lights.first { $0.kind == .spot })
        XCTAssertEqual(directional.direction, SIMD3(0, 0, -1))
        XCTAssertEqual(point.position, .zero) // Parent translation and scale affect child position.
        XCTAssertEqual(point.range, 5) // Parent scale leaves range and intensity alone.
        XCTAssertEqual(point.intensity, 3)
        XCTAssertEqual(spot.direction, SIMD3(0, 0, -1))
        XCTAssertEqual(spot.innerConeAngle, 0.2)
        XCTAssertEqual(spot.outerConeAngle, 0.5)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(path))
        var manifest = TakeManifest(id: UUID(), name: "Punctual lights fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: path)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: path)
        XCTAssertEqual(restored.punctualLights, lights)

        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let original = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, original)

        settings.scene.punctualLights = []
        let ambient = try render(nil, settings: settings).0
        for (channel, light) in [spot, point, directional].enumerated() {
            settings.scene.punctualLights = [light]
            let lit = try render(nil, settings: settings).0
            XCTAssertGreaterThan(lit[channel], ambient[channel])
            XCTAssertEqual(lit[channel], original[channel])
        }

        let shortRange = ScenePunctualLight(kind: .point, position: point.position, direction: point.direction,
            color: point.color, intensity: point.intensity, range: 1, innerConeAngle: nil, outerConeAngle: nil)
        let offAxis = ScenePunctualLight(kind: .spot, position: spot.position, direction: SIMD3(1, 0, 0),
            color: spot.color, intensity: spot.intensity, range: spot.range,
            innerConeAngle: spot.innerConeAngle, outerConeAngle: spot.outerConeAngle)
        settings.scene.punctualLights = [shortRange, offAxis]
        XCTAssertEqual(try render(nil, settings: settings).0, ambient)
    }

    func testThreeXPointAndSpotShadowsSurviveTakeRestore() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXLocalShadows", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let caster = try XCTUnwrap(scene.meshes.firstIndex { $0.material.alphaMode == .mask })
        let lights = try XCTUnwrap(scene.punctualLights)
        XCTAssertEqual(lights.count, 2)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "scene.vpx.json"
        try JSONEncoder().encode(TakeSceneSnapshot(scene: scene)).write(to: directory.appendingPathComponent(path))
        var manifest = TakeManifest(id: UUID(), name: "Local shadow fixture", createdAt: Date(timeIntervalSince1970: 1000),
            configuration: .standard, assets: [.init(role: .scene, relativePath: path)])
        try manifest.sealAssets(in: directory)
        try manifest.save(to: directory)
        let restored = try await TakeReviewService().restoreScene(directory: directory, manifest: manifest, relativePath: path)

        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene = scene
        let shadowed = try render(nil, settings: settings).0
        settings.scene = restored
        XCTAssertEqual(try render(nil, settings: settings).0, shadowed)

        settings.scene.punctualLights = []
        let ambient = try render(nil, settings: settings).0
        // The blocker is outside the center camera ray, but on both light-to-receiver rays.
        XCTAssertEqual(shadowed, ambient)
        settings.scene.punctualLights = lights
        settings.scene.meshes[caster].material.baseColor.w = 0
        let lit = try render(nil, settings: settings).0
        XCTAssertGreaterThan(lit[0], shadowed[0]) // Blue spotlight.
        XCTAssertGreaterThan(lit[1], shadowed[1]) // Green point light.
        XCTAssertEqual(lit[2], shadowed[2])
    }

    func testLocalShadowCacheReusesMapsAndInvalidatesOnChanges() throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXLocalShadows", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let caster = try XCTUnwrap(scene.meshes.firstIndex { $0.material.alphaMode == .mask })
        let lights = try XCTUnwrap(scene.punctualLights)
        let pipeline = try MetalFramePipeline(device: device, pixelFormat: .bgra8Unorm_srgb)
        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.scene = scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, mipmapped: false)
        descriptor.usage = .renderTarget
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let metrics = RealtimeMetricsStore()
        let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        let first = try pipeline.encode(frame: nil, target: target, settings: settings, metrics: metrics, now: now)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 7)
        first.commit()
        let second = try pipeline.encode(frame: nil, target: target, settings: settings, metrics: metrics, now: now)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 0)
        second.commit()
        second.waitUntilCompleted()
        XCTAssertEqual(first.status, .completed)
        XCTAssertEqual(second.status, .completed)
        let shadowed = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 0)
        XCTAssertEqual(try render(nil, settings: settings, pipeline: pipeline).0, shadowed)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 0)

        XCTAssertEqual(pipeline.localShadowFacesAllocated, 7)
        let pointLights = lights.filter { $0.kind == .point }
        settings.scene.punctualLights = pointLights
        XCTAssertEqual(try render(nil, settings: settings, pipeline: pipeline).0, shadowed)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 0)
        XCTAssertEqual(pipeline.localShadowFacesAllocated, 6)
        settings.scene.punctualLights = lights
        XCTAssertEqual(try render(nil, settings: settings, pipeline: pipeline).0, shadowed)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 1)
        XCTAssertEqual(pipeline.localShadowFacesAllocated, 7)

        settings.camera.worldFromCamera.columns.3.x += 0.05
        _ = try render(nil, settings: settings, pipeline: pipeline)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 0)
        settings.camera.worldFromCamera = scene.cameraWorldTransform

        settings.scene.meshes[caster].material.baseColor.w = 0
        let lit = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 3)
        XCTAssertGreaterThan(lit[0], shadowed[0])
        XCTAssertGreaterThan(lit[1], shadowed[1])

        let point = try XCTUnwrap(lights.first { $0.kind == .point })
        let spot = try XCTUnwrap(lights.first { $0.kind == .spot })
        let movedSpot = ScenePunctualLight(kind: .spot, position: SIMD3(1, 0.1, 0), direction: spot.direction,
            color: spot.color, intensity: spot.intensity, range: spot.range,
            innerConeAngle: spot.innerConeAngle, outerConeAngle: spot.outerConeAngle)
        settings.scene.punctualLights = [movedSpot, point]
        _ = try render(nil, settings: settings, pipeline: pipeline)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 1)

        // The blocker leaves the spotlight cone but remains within the point light range.
        for index in settings.scene.meshes[caster].vertices.indices {
            settings.scene.meshes[caster].vertices[index].position.x += 2
        }
        _ = try render(nil, settings: settings, pipeline: pipeline)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 4) // Three point faces and the old spotlight overlap.
        settings.scene.meshes[caster].material.baseColor.w = 1
        let selectivelyUpdated = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 2)
        XCTAssertEqual(try render(nil, settings: settings).0, selectivelyUpdated)

        settings.scene.punctualLights = [movedSpot]
        let spotOnly = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 0)
        XCTAssertEqual(pipeline.localShadowFacesAllocated, 1)
        XCTAssertLessThan(spotOnly[1], lit[1])
        XCTAssertEqual(try render(nil, settings: settings).0, spotOnly)
        settings.scene.punctualLights = [point, movedSpot]
        XCTAssertEqual(try render(nil, settings: settings, pipeline: pipeline).0, selectivelyUpdated)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 6)
        XCTAssertEqual(pipeline.localShadowFacesAllocated, 7)
        settings.scene.punctualLights = [movedSpot, point]
        XCTAssertEqual(try render(nil, settings: settings, pipeline: pipeline).0, selectivelyUpdated)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 0)
        settings.scene.punctualLights = []
        _ = try render(nil, settings: settings, pipeline: pipeline)
        XCTAssertEqual(pipeline.localShadowFacesAllocated, 0)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 0)
    }

    func testPointShadowFacesFollowOldAndNewBlockerBounds() throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXLocalShadows", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let caster = try XCTUnwrap(scene.meshes.firstIndex { $0.material.alphaMode == .mask })
        let lights = try XCTUnwrap(scene.punctualLights)
        let pipeline = try MetalFramePipeline(device: device, pixelFormat: .bgra8Unorm_srgb)
        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.scene = scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene.punctualLights = lights.filter { $0.kind == .point }
        let center = SIMD4<Float>(0.5, 0, -1, 1)
        for index in settings.scene.meshes[caster].vertices.indices {
            let position = settings.scene.meshes[caster].vertices[index].position
            settings.scene.meshes[caster].vertices[index].position = center + (position - center) * 0.4
        }

        let shadowed = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 6)
        let faceTexels = pipeline.localShadowTexelsRedrawn / 6
        XCTAssertEqual(faceTexels, 256 * 256)
        settings.scene.meshes[caster].material.baseColor.w = 0
        let lit = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 1)
        XCTAssertGreaterThan(pipeline.localShadowTexelsRedrawn, 0)
        XCTAssertLessThan(pipeline.localShadowTexelsRedrawn, faceTexels)
        XCTAssertGreaterThan(lit[1], shadowed[1])
        XCTAssertEqual(try render(nil, settings: settings, pipeline: pipeline, wholeFrame: true).0,
                       try render(nil, settings: settings, wholeFrame: true).0)

        settings.scene.meshes[caster].material.baseColor.w = 1
        settings.scene.punctualLights = lights
        let migrated = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 2) // One changed point face and one new spot face.
        XCTAssertGreaterThan(pipeline.localShadowTexelsRedrawn, faceTexels)
        XCTAssertLessThan(pipeline.localShadowTexelsRedrawn, 2 * faceTexels)
        XCTAssertEqual(try render(nil, settings: settings).0, migrated)

        settings.scene.punctualLights = lights.filter { $0.kind == .point }
        for index in settings.scene.meshes[caster].vertices.indices {
            settings.scene.meshes[caster].vertices[index].position.x += 2
        }
        let moved = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 2) // Old -Z and new +X, while shrinking the array.
        XCTAssertGreaterThan(pipeline.localShadowTexelsRedrawn, 0)
        XCTAssertLessThan(pipeline.localShadowTexelsRedrawn, 2 * faceTexels)
        XCTAssertEqual(moved, lit)
        XCTAssertEqual(try render(nil, settings: settings, pipeline: pipeline, wholeFrame: true).0,
                       try render(nil, settings: settings, wholeFrame: true).0)

        // A blocker intersecting the light's origin crosses every near plane.
        for index in settings.scene.meshes[caster].vertices.indices {
            settings.scene.meshes[caster].vertices[index].position += SIMD4(-1.5, 0, 1, 0)
        }
        let nearLight = try render(nil, settings: settings, pipeline: pipeline).0
        XCTAssertEqual(pipeline.localShadowTexelsRedrawn, 6 * faceTexels)
        XCTAssertEqual(try render(nil, settings: settings).0, nearLight)
    }

    func testSpotShadowRegionsRemoveOldShadowAndMatchFullRedraw() throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXLocalShadows", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let caster = try XCTUnwrap(scene.meshes.firstIndex { $0.material.alphaMode == .mask })
        let lights = try XCTUnwrap(scene.punctualLights)
        let pipeline = try MetalFramePipeline(device: device, pixelFormat: .bgra8Unorm_srgb)
        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.scene = scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        settings.scene.punctualLights = lights.filter { $0.kind == .spot }

        let center = SIMD4<Float>(0.5, 0, -1, 1)
        for index in settings.scene.meshes[caster].vertices.indices {
            let position = settings.scene.meshes[caster].vertices[index].position
            settings.scene.meshes[caster].vertices[index].position = center + (position - center) * 0.4
        }
        let shadowed = try render(nil, settings: settings, pipeline: pipeline).0
        let fullFace = 256 * 256
        XCTAssertEqual(pipeline.localShadowTexelsRedrawn, fullFace)

        for index in settings.scene.meshes[caster].vertices.indices {
            settings.scene.meshes[caster].vertices[index].position.x += 0.4
        }
        let moved = try render(nil, settings: settings, pipeline: pipeline, wholeFrame: true).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 1)
        XCTAssertGreaterThan(pipeline.localShadowTexelsRedrawn, 0)
        XCTAssertLessThan(pipeline.localShadowTexelsRedrawn, fullFace)
        XCTAssertGreaterThan(moved[(16 * 32 + 16) * 4], shadowed[0])
        XCTAssertEqual(moved, try render(nil, settings: settings, wholeFrame: true).0)

        for index in settings.scene.meshes[caster].vertices.indices {
            settings.scene.meshes[caster].vertices[index].position.x += 2
        }
        let outsideCone = try render(nil, settings: settings, pipeline: pipeline, wholeFrame: true).0
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 1)
        XCTAssertGreaterThan(pipeline.localShadowTexelsRedrawn, 0)
        XCTAssertLessThan(pipeline.localShadowTexelsRedrawn, fullFace)
        XCTAssertNotEqual(outsideCone, moved)
        XCTAssertEqual(outsideCone, try render(nil, settings: settings, wholeFrame: true).0)

        for index in settings.scene.meshes[caster].vertices.indices {
            settings.scene.meshes[caster].vertices[index].position += SIMD4(-1.9, 0, 1, 0)
        }
        let nearLight = try render(nil, settings: settings, pipeline: pipeline, wholeFrame: true).0
        XCTAssertEqual(pipeline.localShadowTexelsRedrawn, fullFace)
        XCTAssertEqual(nearLight, try render(nil, settings: settings, wholeFrame: true).0)
    }

    func test4KLocalShadowPartialUpdatesMatchFullRedraw() throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXLocalShadows", withExtension: "glb", subdirectory: "Fixtures"))
        let scene = try ThreeXScene.load(url)
        let caster = try XCTUnwrap(scene.meshes.firstIndex { $0.material.alphaMode == .mask })
        let pipeline = try MetalFramePipeline(device: device, pixelFormat: .bgra8Unorm_srgb)
        let size = SIMD2(3840, 2160)
        let center = SIMD4<Float>(0.5, 0, -1, 1)
        var settings = StudioRenderSettings()
        settings.debugView = .scene
        settings.scene = scene
        settings.camera.worldFromCamera = scene.cameraWorldTransform
        for index in settings.scene.meshes[caster].vertices.indices {
            let position = settings.scene.meshes[caster].vertices[index].position
            settings.scene.meshes[caster].vertices[index].position = center + (position - center) * 0.4
        }
        let before = Data(try render(nil, settings: settings, pipeline: pipeline, wholeFrame: true, size: size).0)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 7)

        for index in settings.scene.meshes[caster].vertices.indices {
            settings.scene.meshes[caster].vertices[index].position.x += 0.4
        }
        let updated = Data(try render(nil, settings: settings, pipeline: pipeline, wholeFrame: true, size: size).0)
        XCTAssertEqual(pipeline.localShadowPassesEncoded, 2)
        XCTAssertLessThan(pipeline.localShadowTexelsRedrawn, 2 * 256 * 256)
        XCTAssertTrue(updated != before)
        let rebuilt = Data(try render(nil, settings: settings, wholeFrame: true, size: size).0)
        XCTAssertTrue(updated == rebuilt)
    }

    @MainActor func testThreeXLoadsGLBDirectlyThroughStudio() async throws {
        guard ThreeXScene.bridgeExecutable != nil else { throw XCTSkip("ThreeX bridge is not installed") }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ThreeXTriangle", withExtension: "glb", subdirectory: "Fixtures"))
        let studio = StudioModel()
        await studio.loadScene(from: url)
        XCTAssertEqual(studio.renderSettings.scene.name, "ThreeXTriangle")
        XCTAssertEqual(studio.renderSettings.scene.meshes.first?.vertices.count, 3)
    }

    @MainActor func testThreeXGeometryLoadsThroughStudioAndRejectsInvalidIndices() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".threex.json")
        defer { try? FileManager.default.removeItem(at: url) }
        let valid = #"{"schemaVersion":1,"vertices":[[0,0,-2],[1,0,-2],[0,1,-2]],"triangles":[[0,1,2]]}"#
        try Data(valid.utf8).write(to: url)
        let studio = StudioModel()
        await studio.loadScene(from: url)
        let vertices = studio.renderSettings.scene.meshes.first?.vertices
        XCTAssertEqual(vertices?.count, 3)
        XCTAssertEqual(vertices?.first?.normal, SIMD4<Float>(0, 0, 1, 0))
        try Data(valid.replacingOccurrences(of: "[0,1,2]", with: "[0,1,3]").utf8).write(to: url)
        XCTAssertThrowsError(try ThreeXScene.load(url))
    }

    func testReferenceChangeRequiresExplicitReset() {
        var state = TrackingReferenceState()
        state.observe(1); XCTAssertFalse(state.requiresReset)
        state.observe(2); XCTAssertTrue(state.requiresReset)
        state.observe(2); XCTAssertTrue(state.requiresReset)
        state.reset(); state.observe(2); XCTAssertFalse(state.requiresReset)
        state.observe(3); XCTAssertTrue(state.requiresReset)
    }
    func testCalibrationProjectionBreathingAndInvalidProfiles() throws {
        var calibration = CameraCalibration(name: "Measured",imageWidth: 1920,imageHeight: 1080,fx: 1200,fy: 1100,cx: 960,cy: 540)
        calibration.source = .measured
        calibration.k2 = 0.01; calibration.p1 = 0.001
        calibration.breathing = [.init(focusMeters: 1,focalLengthMillimeters: 35),.init(focusMeters: 3,focalLengthMillimeters: 40)]
        try calibration.validate()
        XCTAssertEqual(calibration.focalLength(at: 2,fallback: 35),37.5)
        var rig = CameraRig.preview
        rig.calibration = calibration; rig.lens.focusDistanceMeters = 2
        XCTAssertEqual(rig.projection(aspectRatio: 16/9).columns.0.x,2*1200/1920*(37.5/35),accuracy: 0.0001)
        calibration.fx = 0
        XCTAssertThrowsError(try calibration.validate())
        calibration.fx = 1200; calibration.worldFromCamera = [0]
        XCTAssertThrowsError(try calibration.validate())
    }

    private func fixture(indices: [UInt16] = [0,1,2], mode: Int = 4) throws -> Data {
        let positions: [Float] = [-1,-1,0, 1,-1,0, 0,1,0]
        var bytes = positions.withUnsafeBytes { Data($0) }
        bytes.append(indices.withUnsafeBytes { Data($0) })
        let json: [String:Any] = ["asset":["version":"2.0"],"buffers":[["uri":"data:application/octet-stream;base64,"+bytes.base64EncodedString(),"byteLength":bytes.count]],
            "bufferViews":[["buffer":0,"byteLength":36],["buffer":0,"byteOffset":36,"byteLength":6]],
            "accessors":[["bufferView":0,"componentType":5126,"count":3,"type":"VEC3"],["bufferView":1,"componentType":5123,"count":3,"type":"SCALAR"]],
            "materials":[["pbrMetallicRoughness":["baseColorFactor":[0.8,0.2,0.1,1],"metallicFactor":0.4,"roughnessFactor":0.3]]],
            "meshes":[["primitives":[["attributes":["POSITION":0],"indices":1,"material":0,"mode":mode]]]],
            "nodes":[["mesh":0,"translation":[0,0,-4]]],"scenes":[["nodes":[0]]],"scene":0]
        return try JSONSerialization.data(withJSONObject: json)
    }

    func testGLTFStaticMeshPBRTransformAndBounds() throws {
        let root = FileManager.default.temporaryDirectory
        let scene = try GLTFSceneLoader.load(data: fixture(),baseDirectory: root)
        XCTAssertEqual(scene.meshes.count,1)
        XCTAssertEqual(scene.meshes[0].vertices.count,3)
        XCTAssertEqual(scene.meshes[0].vertices[0].position.z,-4)
        XCTAssertEqual(scene.meshes[0].vertices[0].normal.z,1)
        XCTAssertEqual(scene.meshes[0].material.metallic,0.4)
        XCTAssertThrowsError(try GLTFSceneLoader.load(data: fixture(indices: [0,1,5]),baseDirectory: root))
        XCTAssertThrowsError(try GLTFSceneLoader.load(data: fixture(mode: 5),baseDirectory: root))
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture()) as? [String:Any])
        document["nodes"] = [["children":[0]]]
        XCTAssertThrowsError(try GLTFSceneLoader.load(data: JSONSerialization.data(withJSONObject: document),baseDirectory: root))
        document["nodes"] = [["mesh":0]]
        document["buffers"] = [["uri":"../outside.bin","byteLength":42]]
        XCTAssertThrowsError(try GLTFSceneLoader.load(data: JSONSerialization.data(withJSONObject: document),baseDirectory: root))
    }

    func testPolicyMetadataTimeoutAndGPUHysteresis() {
        XCTAssertNil(SDRInputEncoding.automatic.resolved(for: .init(colorPrimaries: nil,transferFunction: nil,yCbCrMatrix: nil)))
        XCTAssertEqual(SDRInputEncoding.sRGB.resolved(for: .init(colorPrimaries: nil,transferFunction: nil,yCbCrMatrix: nil)),.sRGB)
        XCTAssertEqual(VideoInputHealth.evaluate(ageSeconds: 0.3,timeoutSeconds: LiveQualityProfile.liveQuality.inputTimeoutSeconds),.stale)
        XCTAssertEqual(VideoInputHealth.evaluate(ageSeconds: 0.01,captureAgeSeconds: 1),.stale)
        var monitor = GPUDeadlineMonitor()
        for _ in 0..<3 { monitor.record(milliseconds: 20,budget: 16) }
        XCTAssertTrue(monitor.isProtected)
        for _ in 0..<9 { monitor.record(milliseconds: 2,budget: 16) }
        XCTAssertTrue(monitor.isProtected)
        monitor.record(milliseconds: 2,budget: 16)
        XCTAssertFalse(monitor.isProtected)
        let metrics = RealtimeMetricsStore()
        metrics.recordFrameSubmitted(at: 1,inputFrame: nil,expectedFramesPerSecond: 15)
        metrics.recordFrameSubmitted(at: 1+1/15,inputFrame: nil,expectedFramesPerSecond: 15)
        XCTAssertEqual(metrics.read().droppedFrameEstimate,0)
    }

    private func image(color: UInt32, yuvTenBit: Bool? = nil, fullRange: Bool = false) throws -> VideoFrame {
        var pixel: CVPixelBuffer?
        let format = yuvTenBit.map { ten in
            ten ? (fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) :
                (fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        } ?? kCVPixelFormatType_32BGRA
        XCTAssertEqual(CVPixelBufferCreate(nil,8,8,format,[kCVPixelBufferMetalCompatibilityKey:true,kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&pixel),kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer,[])
        if let ten = yuvTenBit {
            for plane in 0..<2 {
                let pointer = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer,plane))
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer,plane)
                for y in 0..<CVPixelBufferGetHeightOfPlane(buffer,plane) {
                    if ten { pointer.advanced(by: y*stride).assumingMemoryBound(to: UInt16.self).initialize(repeating: UInt16(512<<6),count: stride/2) }
                    else { pointer.advanced(by: y*stride).assumingMemoryBound(to: UInt8.self).initialize(repeating: 128,count: stride) }
                }
            }
        } else {
            let pointer = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)), stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<8 { pointer.advanced(by: y*stride).assumingMemoryBound(to: UInt32.self).initialize(repeating: color,count: 8) }
        }
        CVPixelBufferUnlockBaseAddress(buffer,[])
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        return VideoFrame(identifier: 1,captureTime: now,hostReceiveTime: now,
            colorMetadata: .init(colorPrimaries: "ITU_R_709_2",transferFunction: yuvTenBit == nil ? "sRGB" : "ITU_R_709_2",yCbCrMatrix: "ITU_R_709_2"),pixelBuffer: buffer,quality: .nominal)
    }

    private func render(_ frame: VideoFrame?, settings: StudioRenderSettings = StudioRenderSettings(),
                        pipeline existingPipeline: MetalFramePipeline? = nil,
                        wholeFrame: Bool = false, size: SIMD2<Int> = SIMD2(32, 32)) throws -> ([UInt8],RealtimeMetricsSnapshot) {
        guard let device = existingPipeline?.device ?? MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let pipeline = try existingPipeline ?? MetalFramePipeline(device: device,pixelFormat: .bgra8Unorm_srgb)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,width: size.x,height: size.y,mipmapped: false)
        descriptor.storageMode = .shared; descriptor.usage = [.renderTarget,.shaderRead]
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor)), metrics = RealtimeMetricsStore()
        let command = try pipeline.encode(frame: frame,target: target,settings: settings,metrics: metrics,
            now: CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())))
        command.commit(); command.waitUntilCompleted()
        XCTAssertEqual(command.status,.completed,command.error?.localizedDescription ?? "")
        let region = wholeFrame ? MTLRegionMake2D(0, 0, size.x, size.y) : MTLRegionMake2D(size.x / 2, size.y / 2, 1, 1)
        let bytesPerRow = region.size.width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * region.size.height)
        target.getBytes(&bytes, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
        return (bytes, metrics.read())
    }

    func testCompositeCaptureReceivesLinearFloatOutput() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let pipeline = try MetalFramePipeline(device: device, pixelFormat: .bgra8Unorm_srgb)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, mipmapped: false)
        descriptor.usage = .renderTarget
        let preview = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let frame = try image(color: 0xFF808080)
        var capturedFormat: MTLPixelFormat?
        let command = try pipeline.encode(frame: frame, target: preview, settings: StudioRenderSettings(),
            metrics: RealtimeMetricsStore(), now: CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())),
            capture10Bit: true) { _, output, _, _, _ in
                capturedFormat = output.pixelFormat
            }
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        XCTAssertEqual(capturedFormat, .rgba16Float)
    }

    func testGPUCompositeSRGBDoesNotDoubleEncodeAndMatteKeysGreen() throws {
        let gray = try render(image(color: 0xFF808080))
        XCTAssertEqual(gray.1.protection,.normal)
        XCTAssertEqual(Int(gray.0[0]),128,accuracy: 2)
        var settings = StudioRenderSettings()
        settings.chromaEnabled = true; settings.debugView = .matte
        let matte = try render(image(color: 0xFF00FF00),settings: settings)
        XCTAssertEqual(matte.0[0],0)
        settings.chromaEnabled = false
        let opaque = try render(image(color: 0xFF00FF00),settings: settings)
        XCTAssertEqual(opaque.0[0],255)
    }

    func testGPUDespillChangesGreenWithoutChangingAlpha() throws {
        let edge = try image(color: 0xFF407040)
        let opaque = try image(color: 0xFF405840)
        var settings = StudioRenderSettings()
        settings.chromaEnabled = true
        settings.inputEncoding = .linear

        settings.despillStrength = 0
        let untreated = try render(edge, settings: settings).0
        let opaqueUntreated = try render(opaque, settings: settings).0
        settings.debugView = .matte
        let alpha = try render(edge, settings: settings).0
        XCTAssertTrue((1...254).contains(Int(alpha[0])))

        settings.despillStrength = 1
        XCTAssertEqual(try render(edge, settings: settings).0, alpha)
        settings.debugView = .composite
        let treated = try render(edge, settings: settings).0
        XCTAssertLessThan(treated[1], untreated[1])
        XCTAssertEqual(treated[0], untreated[0])
        XCTAssertEqual(treated[2], untreated[2])
        XCTAssertEqual(try render(opaque, settings: settings).0, opaqueUntreated)

        settings.debugView = .matte
        settings.greenSoftness = 0.35
        XCTAssertNotEqual(try render(edge, settings: settings).0, alpha)
    }

    func testGPUYUV8And10BitShareLimitedRangeConversion() throws {
        let eight = try render(image(color: 0,yuvTenBit: false))
        let ten = try render(image(color: 0,yuvTenBit: true))
        XCTAssertEqual(eight.1.protection,.normal); XCTAssertEqual(ten.1.protection,.normal)
        XCTAssertEqual(Int(eight.0[0]),Int(ten.0[0]),accuracy: 2)
        XCTAssertGreaterThan(eight.0[0],130); XCTAssertLessThan(eight.0[0],155)
        let full8 = try render(image(color: 0,yuvTenBit: false,fullRange: true))
        let full10 = try render(image(color: 0,yuvTenBit: true,fullRange: true))
        XCTAssertEqual(full8.1.protection,.normal); XCTAssertEqual(full10.1.protection,.normal)
        XCTAssertEqual(Int(full8.0[0]),Int(full10.0[0]),accuracy: 2)
    }

    func testUnknownColorRequiresExplicitOverrideAndFormatBudgetsAreRecorded() throws {
        let original = try image(color: 0xFF808080)
        let frame = VideoFrame(identifier: 1,captureTime: original.captureTime,hostReceiveTime: original.hostReceiveTime,
            colorMetadata: .init(colorPrimaries: nil,transferFunction: nil,yCbCrMatrix: nil),pixelBuffer: original.pixelBuffer,quality: .nominal)
        XCTAssertEqual(try render(frame).1.protection,.unknownColor)
        var settings = StudioRenderSettings(); settings.inputEncoding = .sRGB
        XCTAssertEqual(try render(frame,settings: settings).1.protection,.normal)
        let metrics = RealtimeMetricsStore()
        metrics.recordFormatImport(format: "BGRA",milliseconds: 3,budget: 2)
        metrics.recordFormatConversion(format: "BGRA",start: 1,end: 1.006,budget: 4)
        XCTAssertEqual(metrics.read().inputFormats["BGRA"]?.importBudgetMisses,1)
        XCTAssertEqual(metrics.read().inputFormats["BGRA"]?.conversionBudgetMisses,1)
    }

    func testExampleAssetsAreLoadable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertEqual(try GLTFSceneLoader.load(root.appendingPathComponent("Examples/Phase1/CubeAndFloor.gltf")).meshes.count,2)
        XCTAssertEqual(try CameraCalibration.load(root.appendingPathComponent("Examples/Phase1/CameraCalibration.json")).source,.estimated)
    }

    func testGPUSafetyAndPBRSceneRender() throws {
        var settings = StudioRenderSettings(); settings.trackingLost = true
        let protected = try render(image(color: 0xFFFFFFFF),settings: settings)
        XCTAssertEqual(protected.1.protection,.trackingLost)
        XCTAssertLessThan(protected.0[0],40)
        settings.trackingLost = false
        let scene = try render(nil,settings: settings)
        XCTAssertEqual(scene.1.protection,.inputLost)
        XCTAssertEqual(scene.0[3],255)
        settings.scene = try GLTFSceneLoader.load(data: fixture(),baseDirectory: FileManager.default.temporaryDirectory)
        let lit = try render(nil,settings: settings)
        XCTAssertGreaterThan(lit.0[2],lit.0[0])
        settings.scene.lightIntensity = 0
        let dark = try render(nil,settings: settings)
        XCTAssertGreaterThan(lit.0[2],dark.0[2])
    }
}
