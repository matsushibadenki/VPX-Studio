import Foundation
import simd

/// Static triangle geometry exported by the ThreeX bridge.
enum ThreeXScene {
    private struct Geometry: Decodable {
        let schemaVersion: Int
        let vertices: [SIMD3<Float>]
        let triangles: [SIMD3<UInt32>]
        let groups: [Group]?
        let lights: [ScenePunctualLight]?
    }

    private struct Group: Decodable {
        let vertexBase: Int
        let triangleCount: Int
        let uv: [SIMD2<Float>]
        var uv1: [SIMD2<Float>]?
        var normals: [SIMD3<Float>]?
        var tangents: [SIMD4<Float>]?
        var colors: [SIMD4<Float>]?
        let material: SceneMaterial
    }

    static func load(_ url: URL) throws -> StudioScene {
        if url.pathExtension.lowercased() == "glb" {
            return try decode(importGLB(url), name: url.deletingPathExtension().lastPathComponent)
        }
        let limit = 32 * 1024 * 1024
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw StudioAssetError.invalid("ThreeX scene size") }
        return try decode(bytes, name: String(url.lastPathComponent.dropLast(".threex.json".count)))
    }

    static var bridgeExecutable: URL? {
        let bundle = Bundle.main
        if let executable = bundle.url(forAuxiliaryExecutable: "vpx-threex-import"),
           FileManager.default.isExecutableFile(atPath: executable.path) {
            return executable
        }
        guard bundle.bundleURL.pathExtension != "app" else { return nil }
        let developmentRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let executable = developmentRoot.appendingPathComponent(".build/threex/debug/vpx-threex-import")
        return FileManager.default.isExecutableFile(atPath: executable.path) ? executable : nil
    }

    private static func importGLB(_ url: URL) throws -> Data {
        guard let executable = bridgeExecutable else { throw StudioAssetError.unsupported("ThreeX bridge is not installed") }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = [url.path]
        process.standardOutput = output
        try process.run()
        // Drain before waiting so large geometry documents don't block the child.
        let limit = 32 * 1024 * 1024
        defer {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
        }
        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= limit - data.count else { throw StudioAssetError.invalid("ThreeX geometry size") }
            data.append(chunk)
        }
        process.waitUntilExit()
        guard data.count <= limit, process.terminationStatus == 0 else {
            throw StudioAssetError.invalid("ThreeX GLB import")
        }
        try Task.checkCancellation()
        return data
    }

    private static func decode(_ bytes: Data, name: String) throws -> StudioScene {
        let geometry = try JSONDecoder().decode(Geometry.self, from: bytes)
        guard (1...2).contains(geometry.schemaVersion), geometry.vertices.count <= 300_000,
              (1...100_000).contains(geometry.triangles.count) else {
            throw StudioAssetError.invalid("ThreeX geometry")
        }
        let groups: [Group]
        if geometry.schemaVersion == 1 {
            groups = [.init(vertexBase: 0, triangleCount: geometry.triangles.count, uv: [], material: .init())]
        } else {
            guard let materialGroups = geometry.groups, !materialGroups.isEmpty else {
                throw StudioAssetError.invalid("ThreeX material groups")
            }
            groups = materialGroups
        }
        var meshes: [SceneMesh] = []
        var start = 0
        for group in groups {
            guard group.triangleCount > 0, group.triangleCount <= geometry.triangles.count - start,
                  geometry.vertices.indices.contains(group.vertexBase),
                  (0...1).contains(group.material.roughness), (0...1).contains(group.material.metallic),
                  (0..<4).allSatisfy({ (0...1).contains(group.material.baseColor[$0]) }) else {
                throw StudioAssetError.invalid("ThreeX material group")
            }
            let requiredUVSets = group.material.requiredUVSets
            var vertices: [SceneVertex] = []
            vertices.reserveCapacity(group.triangleCount * 3)
            for face in geometry.triangles[start..<(start + group.triangleCount)] {
                let indices = [Int(face.x), Int(face.y), Int(face.z)]
                guard indices.allSatisfy(geometry.vertices.indices.contains) else {
                    throw StudioAssetError.invalid("ThreeX triangle index")
                }
                let points = indices.map { geometry.vertices[$0] }
                let normal = simd_cross(points[1] - points[0], points[2] - points[0])
                let length = simd_length(normal)
                guard length.isFinite else { throw StudioAssetError.invalid("ThreeX triangle coordinates") }
                if length == 0 { continue }
                for (index, point) in zip(indices, points) {
                    let local = index - group.vertexBase
                    let uv = requiredUVSets.contains(.zero) && group.uv.indices.contains(local) ? group.uv[local] : nil
                    let uv1 = group.uv1.flatMap { $0.indices.contains(local) ? $0[local] : nil }
                    var vertexNormal = normal / length
                    if let normals = group.normals, !normals.isEmpty {
                        guard normals.indices.contains(local), simd_length_squared(normals[local]).isFinite,
                              simd_length_squared(normals[local]) > 0 else {
                            throw StudioAssetError.invalid("ThreeX vertex normal")
                        }
                        vertexNormal = simd_normalize(normals[local])
                    }
                    var tangent: SIMD4<Float>?
                    if let tangents = group.tangents, !tangents.isEmpty {
                        guard tangents.indices.contains(local), abs(tangents[local].w) == 1,
                              simd_length_squared(tangents[local].xyz).isFinite,
                              simd_length_squared(tangents[local].xyz) > 0 else {
                            throw StudioAssetError.invalid("ThreeX vertex tangent")
                        }
                        tangent = tangents[local]
                    }
                    var color: SIMD4<Float>?
                    if let colors = group.colors, !colors.isEmpty {
                        guard colors.indices.contains(local), (0..<4).allSatisfy({ (0...1).contains(colors[local][$0]) }) else {
                            throw StudioAssetError.invalid("ThreeX vertex color")
                        }
                        color = colors[local]
                    }
                    vertices.append(.init(position: SIMD4(point, 1), normal: SIMD4(vertexNormal, 0),
                                          uv: uv, tangent: tangent, uv1: uv1, color: color))
                }
            }
            if !vertices.isEmpty { meshes.append(.init(vertices: vertices, material: group.material)) }
            start += group.triangleCount
        }
        guard start == geometry.triangles.count, !meshes.isEmpty else {
            throw StudioAssetError.invalid("ThreeX scene has no drawable triangles")
        }
        var scene = StudioScene(name: name, meshes: meshes)
        if let lights = geometry.lights, !lights.isEmpty { scene.punctualLights = lights }
        try scene.validatePunctualLights()
        try scene.validateTextureBudget()
        scene.frameGeometry()
        return scene
    }
}
