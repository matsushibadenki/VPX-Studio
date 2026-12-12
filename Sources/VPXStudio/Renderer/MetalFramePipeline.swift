import MetalKit
import CoreMedia

struct StudioRenderSettings: Sendable {
    var scene = StudioScene.demo
    var camera = CameraRig.preview
    var inputEncoding = SDRInputEncoding.automatic
    var debugView = CompositeDebugView.composite
    var profile = LiveQualityProfile.liveFast
    var chromaEnabled = false
    var depthOcclusionEnabled = false
    var personMatteEnabled = false
    var personMatte: PersonMatteMask?
    var greenThreshold: Float = 0.12
    var greenSoftness: Float = 0.2
    var despillStrength = ChromaKeySettings.defaultDespillStrength

    var chromaKey: ChromaKeySettings {
        get {
            let strength = ChromaKeySettings.despillRange.contains(despillStrength)
                ? despillStrength : ChromaKeySettings.defaultDespillStrength
            return .init(enabled: chromaEnabled, greenThreshold: greenThreshold, greenSoftness: greenSoftness,
                         despillStrength: strength)
        }
        set {
            chromaEnabled = newValue.enabled
            greenThreshold = newValue.greenThreshold
            greenSoftness = newValue.greenSoftness
            despillStrength = newValue.despillStrength
        }
    }
    var temporalMatteEnabled = false
    var temporalMatteStrength: Float = 0.5
    var trackingLost = false
    var protectMissingInput = false
    var poseAlignment: PoseCameraAlignment?
    var requirePoseAlignment = false
    var depthPreview: DepthPreviewInput?
    var depthPreviewFarMeters: Float = 10
    var compositeLUT: CompositeLUT?
    var graphics = StudioGraphicStack()
    var graphicPreviewRevision: UUID?
    var cleanPlate: CleanPlate?
    var cleanPlateCalibrationID: UUID?
    var cleanPlateCalibrationRevision: Int?
    var cleanPlateFixedCamera = false
}

private struct VideoParameters {
    var distortion: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var options: SIMD4<Float>
    var range: SIMD4<Float>
    var matrix: SIMD4<Float>
}
private struct CleanPlateGuidance {
    var matched: UInt32 = 0
    var greenScale: Float = 1
}
private struct SceneParameters {
    var viewProjection: simd_float4x4
    var lightProjection: simd_float4x4
    var camera: SIMD4<Float>
    var lightCount: UInt32
    var shadowLightIndex: UInt32
}
private struct GPUSceneLight {
    let positionAndKind: SIMD4<Float>
    let directionAndRange: SIMD4<Float>
    let radiance: SIMD4<Float>
    let coneCosines: SIMD4<Float>

    init(_ light: ScenePunctualLight, shadowSlice: Int? = nil) {
        let kind: Float
        switch light.kind {
        case .directional: kind = 0
        case .point: kind = 1
        case .spot: kind = 2
        }
        positionAndKind = SIMD4(light.position, kind)
        directionAndRange = SIMD4(simd_normalize(light.direction), light.range ?? 0)
        radiance = SIMD4(light.color * light.intensity, 0)
        coneCosines = SIMD4(cos(light.innerConeAngle ?? 0), cos(light.outerConeAngle ?? 0), Float(shadowSlice.map { $0 + 1 } ?? 0), 0)
    }
}
private let localShadowResolution = 256

private struct ShadowRegion {
    let minX: Int
    let minY: Int
    let maxX: Int
    let maxY: Int

    static let full = ShadowRegion(minX: 0, minY: 0, maxX: localShadowResolution, maxY: localShadowResolution)

    var texelCount: Int { (maxX - minX) * (maxY - minY) }
    var scissor: MTLScissorRect { MTLScissorRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY) }

    func union(_ other: Self) -> Self {
        Self(minX: min(minX, other.minX), minY: min(minY, other.minY),
             maxX: max(maxX, other.maxX), maxY: max(maxY, other.maxY))
    }
}

private struct ShadowBounds {
    let center: SIMD3<Float>
    let radius: Float
}

private struct LocalShadowProjection: Hashable {
    let kind: ScenePunctualLight.Kind
    let position: SIMD3<Float>
    let direction: SIMD3<Float>
    let range: Float?
    let outerCone: Float?
    var far: Float

    var faceCount: Int { kind == .point ? 6 : 1 }

    // The face order matches the dominant-axis selection in studioPBR.
    static let pointDirections: [SIMD3<Float>] = [
        SIMD3(1,0,0), SIMD3(-1,0,0), SIMD3(0,1,0), SIMD3(0,-1,0), SIMD3(0,0,1), SIMD3(0,0,-1)
    ]

    func intersects(_ bounds: ShadowBounds, face: Int? = nil) -> Bool {
        let delta = bounds.center - position
        let distance = simd_length(delta)
        let radius = bounds.radius + max(0.0001, distance * 0.00001)
        if let range, distance > range + radius { return false }
        if kind == .point, let face {
            let axis = Self.pointDirections[face]
            let axial = simd_dot(delta, axis)
            let lateral = simd_abs(delta - axis * axial)
            // Each 90-degree face has four side planes. Keep bounds that touch a seam.
            let side = max(lateral.x, max(lateral.y, lateral.z))
            return side - axial <= radius * Float(2).squareRoot()
        }
        guard let outerCone else { return true }
        let axial = simd_dot(delta, direction)
        let lateral = simd_length(delta - direction * axial)
        return axial * sin(outerCone) - lateral * cos(outerCone) >= -radius
    }
}

private struct LocalShadowFaceState {
    let matrix: simd_float4x4
    var dirtyRegion: ShadowRegion?
    var writer: MTLCommandBuffer?
    var ready = false

    mutating func canReuse() -> Bool {
        if ready { return true }
        switch writer?.status {
        case .completed:
            writer = nil
            ready = true
            return true
        case .committed, .scheduled:
            // Readers are submitted to the same Metal queue after this writer.
            return true
        default:
            return false
        }
    }
}

private struct LocalShadowEntry {
    var firstSlice: Int
    var faces: [LocalShadowFaceState]
}

private struct LocalShadowFace: Hashable {
    let light: LocalShadowProjection
    let index: Int
}

private struct LocalShadowMigration {
    let source: MTLTexture
    let sourceSlices: [LocalShadowFace: Int]
}

private struct LocalShadowCache {
    let meshRevision: UUID
    let meshes: [SceneMesh]
    let bounds: [ShadowBounds]
    let lights: [ScenePunctualLight]
    let gpuLights: [GPUSceneLight]
    let texture: MTLTexture
    let matrices: MTLBuffer?
    var entries: [LocalShadowProjection: LocalShadowEntry]
    var migration: LocalShadowMigration?
    weak var lastCommand: MTLCommandBuffer?

    var hasUnsubmittedCommand: Bool {
        lastCommand?.status == .notEnqueued || lastCommand?.status == .enqueued
    }
}

private struct GPUTextureTransform {
    let linear: SIMD4<Float>
    let offsetAndUVSet: SIMD4<Float>

    init(_ transform: SceneTextureTransform?, uvSet: SceneUVSet) {
        let t = transform ?? SceneTextureTransform()
        let c = cos(t.rotation), s = sin(t.rotation)
        linear = SIMD4(c * t.scale.x, -s * t.scale.y, s * t.scale.x, c * t.scale.y)
        offsetAndUVSet = SIMD4(t.offset.x, t.offset.y, Float(uvSet.rawValue), 0)
    }
}

private struct GPUTextureTransforms {
    let base: GPUTextureTransform
    let metallicRoughness: GPUTextureTransform
    let normal: GPUTextureTransform
    let emissive: GPUTextureTransform
    let occlusion: GPUTextureTransform

    init(material: SceneMaterial) {
        let t = material.textureTransforms
        let uv = material.textureUVSets ?? SceneTextureUVSets()
        base = GPUTextureTransform(t?.base, uvSet: uv.base)
        metallicRoughness = GPUTextureTransform(t?.metallicRoughness, uvSet: uv.metallicRoughness)
        normal = GPUTextureTransform(t?.normal, uvSet: uv.normal)
        emissive = GPUTextureTransform(t?.emissive, uvSet: uv.emissive)
        occlusion = GPUTextureTransform(t?.occlusion, uvSet: uv.occlusion)
    }
}

private struct MaterialParameters {
    var baseColor: SIMD4<Float>
    var factors: SIMD4<Float>
    var normalMap: SIMD4<Float>
    var alpha: SIMD4<Float>
    var emission: SIMD4<Float>
    var transforms: GPUTextureTransforms
    var occlusionStrength: Float
    var unlit: UInt32
}
private struct GPUSceneVertex {
    let position: SIMD4<Float>
    let normal: SIMD4<Float>
    let uv: SIMD4<Float>
    let tangent: SIMD4<Float>
    let color: SIMD4<Float>
}
private extension SceneTextureSampler {
    var metalDescriptor: MTLSamplerDescriptor {
        let descriptor = MTLSamplerDescriptor()
        func address(_ wrap: Wrap) -> MTLSamplerAddressMode {
            switch wrap {
            case .clampToEdge: .clampToEdge
            case .mirroredRepeat: .mirrorRepeat
            case .repeatTile: .repeat
            }
        }
        descriptor.sAddressMode = address(wrapS)
        descriptor.tAddressMode = address(wrapT)
        descriptor.magFilter = magFilter == .nearest ? .nearest : .linear
        switch minFilter {
        case .nearest: (descriptor.minFilter, descriptor.mipFilter) = (.nearest, .notMipmapped)
        case .linear: (descriptor.minFilter, descriptor.mipFilter) = (.linear, .notMipmapped)
        case .nearestMipmapNearest: (descriptor.minFilter, descriptor.mipFilter) = (.nearest, .nearest)
        case .linearMipmapNearest: (descriptor.minFilter, descriptor.mipFilter) = (.linear, .nearest)
        case .nearestMipmapLinear: (descriptor.minFilter, descriptor.mipFilter) = (.nearest, .linear)
        case .linearMipmapLinear: (descriptor.minFilter, descriptor.mipFilter) = (.linear, .linear)
        }
        return descriptor
    }
}

private struct GPUMaterialTexture {
    let texture: MTLTexture
    let sampler: MTLSamplerState
}

private struct GPUMesh {
    let buffer: MTLBuffer
    let count: Int
    let center: SIMD4<Float>
    let bounds: ShadowBounds
    let material: SceneMaterial
    let transforms: GPUTextureTransforms
    let baseTexture: GPUMaterialTexture?
    let metallicRoughnessTexture: GPUMaterialTexture?
    let normalTexture: GPUMaterialTexture?
    let emissiveTexture: GPUMaterialTexture?
    let occlusionTexture: GPUMaterialTexture?
}

/// Resources are immutable once submitted and retained until the command buffer completes.
private final class ImportedVideo: @unchecked Sendable {
    let frame: VideoFrame
    var wrappers: [CVMetalTexture] = []
    var textures: [MTLTexture] = []
    var isYUV = false
    var isTenBit = false
    var isFullRange = false
    init(frame: VideoFrame) { self.frame = frame }
}

/// GPU timing values are read only after both buffers on this queue have completed.
private final class ConversionTiming: @unchecked Sendable {
    let buffer: MTLCommandBuffer
    init(_ buffer: MTLCommandBuffer) { self.buffer = buffer }
}

final class MetalFramePipeline {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private let normalize: MTLComputePipelineState
    private let verifyPlatePipeline: MTLComputePipelineState
    private var normalizedPlate: (id: UUID, texture: MTLTexture, command: MTLCommandBuffer)?
    private var unguidedMatteTexture: MTLTexture?
    private let mattePipeline: MTLComputePipelineState
    private let blendMeshPipeline: MTLRenderPipelineState
    private let blendDepthState: MTLDepthStencilState
    private let meshPipeline: MTLRenderPipelineState
    private let shadowPipeline: MTLRenderPipelineState
    private let shadowClearPipeline: MTLRenderPipelineState
    private let shadowClearDepthState: MTLDepthStencilState
    private let highPrecisionCompositePipeline: MTLRenderPipelineState
    private var cachedLUT: (reference: CompositeLUT.Reference?, texture: MTLTexture)?
    private var highPrecisionOutput: MTLTexture?
    private let compositePipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState
    private let conversionEvent: MTLSharedEvent
    private var conversionSerial: UInt64 = 0
    private let matteFence: MTLFence
    private let shadowFence: MTLFence
    private let sceneFence: MTLFence
    private let textureCache: CVMetalTextureCache
    private let fallback: MTLTexture
    private let fallbackSampler: MTLSamplerState
    private let depthConfidenceFallback: MTLTexture
    private let inactiveOcclusionFlags: MTLBuffer
    private var sceneTexture: MTLTexture?
    private var sceneDepth: MTLTexture?
    private var videoTexture: MTLTexture?
    private var matteTexture: MTLTexture?
    private var trimapTexture: MTLTexture?
    private var historyVideoTexture: MTLTexture?
    private var historyMatteTexture: MTLTexture?
    private var matteHistoryPolicy = TemporalMattePolicy()
    private lazy var depthPreviewCache = DepthPreviewTextureCache(device: device)
    private var shadowTexture: MTLTexture?
    private var localShadowCache: LocalShadowCache?
    private(set) var localShadowPassesEncoded = 0
    private(set) var localShadowTexelsRedrawn = 0
    var localShadowFacesAllocated: Int {
        guard let texture = localShadowCache?.texture, texture.width > 1 else { return 0 }
        return texture.arrayLength
    }
    private var meshes: [GPUMesh] = []
    private var meshRevision: UUID?
    private var sceneCenter = SIMD3<Float>(0,0,-4)
    private var sceneRadius: Float = 5
    let frameGraph = FrameGraph()

    init(device: MTLDevice, pixelFormat: MTLPixelFormat) throws {
        self.device = device
        guard let queue = device.makeCommandQueue(), let event = device.makeSharedEvent(), let mf = device.makeFence(),
              let sf = device.makeFence(), let cf = device.makeFence() else { throw StudioAssetError.invalid("Metal queue/fence") }
        self.queue = queue; conversionEvent = event; matteFence = mf; shadowFence = sf; sceneFence = cf
        guard let url = Bundle.module.url(forResource: "StudioPipeline", withExtension: "metal") else { throw StudioAssetError.invalid("shader resource") }
        let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        guard let nf = library.makeFunction(name: "normalizeCamera"), let af = library.makeFunction(name: "buildMatte") else { throw StudioAssetError.invalid("compute functions") }
        normalize = try device.makeComputePipelineState(function: nf)
        mattePipeline = try device.makeComputePipelineState(function: af)
        guard let verifyPlate = library.makeFunction(name: "verifyCleanPlate") else {
            throw StudioAssetError.invalid("Clean plate shader")
        }
        verifyPlatePipeline = try device.makeComputePipelineState(function: verifyPlate)
        let mesh = MTLRenderPipelineDescriptor()
        mesh.vertexFunction = library.makeFunction(name: "studioMeshVertex")
        mesh.fragmentFunction = library.makeFunction(name: "studioPBR")
        mesh.colorAttachments[0].pixelFormat = .rgba16Float
        mesh.depthAttachmentPixelFormat = .depth32Float
        meshPipeline = try device.makeRenderPipelineState(descriptor: mesh)
        let color = mesh.colorAttachments[0]!
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .sourceAlpha
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        blendMeshPipeline = try device.makeRenderPipelineState(descriptor: mesh)
        let shadow = MTLRenderPipelineDescriptor()
        shadow.vertexFunction = library.makeFunction(name: "studioShadowVertex")
        shadow.fragmentFunction = library.makeFunction(name: "studioShadowMask")
        shadow.depthAttachmentPixelFormat = .depth32Float
        shadowPipeline = try device.makeRenderPipelineState(descriptor: shadow)
        shadow.vertexFunction = library.makeFunction(name: "studioShadowClearVertex")
        shadow.fragmentFunction = nil
        shadowClearPipeline = try device.makeRenderPipelineState(descriptor: shadow)
        let composite = MTLRenderPipelineDescriptor()
        composite.vertexFunction = library.makeFunction(name: "studioQuad")
        composite.fragmentFunction = library.makeFunction(name: "studioComposite")
        composite.colorAttachments[0].pixelFormat = pixelFormat
        compositePipeline = try device.makeRenderPipelineState(descriptor: composite)
        composite.colorAttachments[0].pixelFormat = .rgba16Float
        highPrecisionCompositePipeline = try device.makeRenderPipelineState(descriptor: composite)
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .lessEqual; depth.isDepthWriteEnabled = true
        guard let state = device.makeDepthStencilState(descriptor: depth) else { throw StudioAssetError.invalid("depth state") }
        depthState = state
        depth.depthCompareFunction = .always
        guard let clearDepth = device.makeDepthStencilState(descriptor: depth) else {
            throw StudioAssetError.invalid("shadow clear depth state")
        }
        shadowClearDepthState = clearDepth
        depth.depthCompareFunction = .lessEqual
        depth.isDepthWriteEnabled = false
        guard let blendState = device.makeDepthStencilState(descriptor: depth) else { throw StudioAssetError.invalid("blend depth state") }
        blendDepthState = blendState
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil,nil,device,nil,&cache) == kCVReturnSuccess, let cache else { throw StudioAssetError.invalid("texture cache") }
        textureCache = cache
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared; descriptor.usage = [.shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw StudioAssetError.invalid("fallback texture") }
        fallback = texture
        guard let sampler = device.makeSamplerState(descriptor: SceneTextureSampler().metalDescriptor) else {
            throw StudioAssetError.invalid("default scene sampler")
        }
        fallbackSampler = sampler
        let confidenceDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint,width: 1,height: 1,mipmapped: false)
        confidenceDescriptor.storageMode = .shared; confidenceDescriptor.usage = [.shaderRead]
        guard let confidenceFallback = device.makeTexture(descriptor: confidenceDescriptor) else { throw StudioAssetError.invalid("depth confidence fallback") }
        depthConfidenceFallback = confidenceFallback
        guard let flags = device.makeBuffer(length: MemoryLayout<UInt32>.size, options: .storageModeShared) else {
            throw StudioAssetError.invalid("occlusion flags")
        }
        inactiveOcclusionFlags = flags
        var zeroConfidence: UInt8 = 0
        confidenceFallback.replace(region: MTLRegionMake2D(0,0,1,1),mipmapLevel: 0,withBytes: &zeroConfidence,bytesPerRow: 1)
        var zero: UInt32 = 0
        texture.replace(region: MTLRegionMake2D(0,0,1,1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 4)
        for pass in [FramePass(name: "normalize", dependsOn: []), FramePass(name: "matte", dependsOn: ["normalize"]),
                     FramePass(name: "shadow", dependsOn: []), FramePass(name: "scene", dependsOn: ["shadow"]),
                     FramePass(name: "composite", dependsOn: ["scene","matte"]),
                     FramePass(name: "matteHistory", dependsOn: ["composite"])] { try frameGraph.register(pass) }
        _ = try frameGraph.orderedPasses()
    }

    private func texture(_ format: MTLPixelFormat, width: Int, height: Int, usage: MTLTextureUsage) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.storageMode = .private; d.usage = usage
        guard let result = device.makeTexture(descriptor: d) else { throw StudioAssetError.invalid("render texture allocation") }
        return result
    }

    private func localShadowArray(faceCount: Int) throws -> MTLTexture {
        let size = faceCount == 0 ? 1 : localShadowResolution
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
            width: size, height: size, mipmapped: false)
        descriptor.textureType = .type2DArray
        descriptor.arrayLength = max(1, faceCount)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .renderTarget]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw StudioAssetError.invalid("local shadow texture")
        }
        texture.label = "Point and spot shadow maps"
        return texture
    }

    private func shadowEquivalent(_ old: SceneMesh, _ new: SceneMesh) -> Bool {
        let a = old.material, b = new.material
        let aMode = a.alphaMode ?? .opaque, bMode = b.alphaMode ?? .opaque
        if aMode == .blend && bMode == .blend { return true }
        guard aMode == bMode, (a.doubleSided == true) == (b.doubleSided == true),
              old.vertices.count == new.vertices.count else { return false }
        if aMode == .mask {
            guard a.baseColor.w == b.baseColor.w, (a.alphaCutoff ?? 0.5) == (b.alphaCutoff ?? 0.5),
                  a.baseTexture == b.baseTexture else { return false }
            let uv = a.textureUVSets?.base ?? .zero
            if a.baseTexture != nil {
                guard uv == (b.textureUVSets?.base ?? .zero),
                      a.textureTransforms?.base == b.textureTransforms?.base,
                      a.textureSamplers?.base == b.textureSamplers?.base else { return false }
            }
            return zip(old.vertices, new.vertices).allSatisfy { before, after in
                before.position == after.position && (before.color?.w ?? 1) == (after.color?.w ?? 1) &&
                    (a.baseTexture == nil || before.coordinates(for: uv) == after.coordinates(for: uv))
            }
        }
        return zip(old.vertices, new.vertices).allSatisfy { $0.position == $1.position }
    }

    private func changedShadowBounds(scene: StudioScene, previous: LocalShadowCache) -> [ShadowBounds] {
        guard scene.meshRevision != previous.meshRevision else { return [] }
        var changed: [ShadowBounds] = []
        for index in 0..<max(scene.meshes.count, previous.meshes.count) {
            let hadMesh = previous.meshes.indices.contains(index)
            let hasMesh = scene.meshes.indices.contains(index)
            if hadMesh, hasMesh, shadowEquivalent(previous.meshes[index], scene.meshes[index]) { continue }
            if hadMesh, previous.meshes[index].material.alphaMode != .blend { changed.append(previous.bounds[index]) }
            if hasMesh, scene.meshes[index].material.alphaMode != .blend { changed.append(meshes[index].bounds) }
        }
        return changed
    }

    private func projectedShadowRegion(_ bounds: ShadowBounds, matrix: simd_float4x4) -> ShadowRegion {
        // Project a box enclosing the bounds. Perspective extrema are at its
        // vertices as long as the box is entirely in front of the near plane.
        var low = SIMD2<Float>(repeating: .infinity)
        var high = SIMD2<Float>(repeating: -.infinity)
        for x in [-1 as Float, 1] {
            for y in [-1 as Float, 1] {
                for z in [-1 as Float, 1] {
                    let point = bounds.center + SIMD3(x, y, z) * bounds.radius
                    let clip = matrix * SIMD4(point, 1)
                    guard clip.w > 0, clip.z > 0 else { return .full }
                    let uv = SIMD2(clip.x, -clip.y) / clip.w * 0.5 + SIMD2(repeating: 0.5)
                    guard uv.x.isFinite, uv.y.isFinite else { return .full }
                    low = simd_min(low, uv)
                    high = simd_max(high, uv)
                }
            }
        }
        let size = Float(localShadowResolution)
        // Round outward and leave a margin for rasterization and PCF at edges.
        let lower = simd_clamp(low * size - SIMD2(repeating: 2), .zero, SIMD2(repeating: size - 1))
        let upper = simd_clamp(high * size + SIMD2(repeating: 2), SIMD2(repeating: 1), SIMD2(repeating: size))
        return ShadowRegion(minX: Int(lower.x.rounded(.down)), minY: Int(lower.y.rounded(.down)),
                            maxX: Int(upper.x.rounded(.up)), maxY: Int(upper.y.rounded(.up)))
    }

    private func makeLocalShadowCache(scene: StudioScene, lights: [ScenePunctualLight],
                                      fallback: ScenePunctualLight) throws -> LocalShadowCache {
        let keys: [LocalShadowProjection?] = lights.map { light in
            guard light.kind != .directional, light.intensity > 0, light.color != .zero else { return nil }
            let spot = light.kind == .spot
            var key = LocalShadowProjection(kind: light.kind, position: light.position,
                direction: spot ? simd_normalize(light.direction) : .zero,
                range: light.range, outerCone: spot ? light.outerConeAngle : nil,
                far: light.range ?? 1)
            if light.range == nil, spot {
                for mesh in meshes where key.intersects(mesh.bounds) {
                    key.far = max(key.far, simd_distance(light.position, mesh.bounds.center) + mesh.bounds.radius)
                }
            }
            return key
        }
        var seen: Set<LocalShadowProjection> = []
        let activeKeys = keys.compactMap { $0 }.filter { seen.insert($0).inserted }
        let faceCount = activeKeys.reduce(0) { $0 + $1.faceCount }
        // An unsubmitted frame may still read or write the old layout if submitted late.
        let previous = localShadowCache.flatMap { $0.hasUnsubmittedCommand ? nil : $0 }
        var entries = previous?.entries.filter { seen.contains($0.key) } ?? [:]
        if let previous {
            let changed = changedShadowBounds(scene: scene, previous: previous)
            for key in activeKeys {
                guard var entry = entries[key] else { continue }
                for face in entry.faces.indices {
                    let old = entry.faces[face]
                    let matrix = key.kind == .point && key.range == nil && scene.meshRevision != previous.meshRevision
                        ? localShadowMatrix(for: key, face: face) : old.matrix
                    if !simd_equal(matrix, old.matrix) {
                        entry.faces[face] = LocalShadowFaceState(matrix: matrix)
                        continue
                    }
                    let affected = changed.filter { key.intersects($0, face: face) }
                    guard !affected.isEmpty else { continue }
                    if entry.faces[face].canReuse() {
                        var region = old.dirtyRegion
                        for bounds in affected {
                            let projected = projectedShadowRegion(bounds, matrix: matrix)
                            region = region?.union(projected) ?? projected
                        }
                        if let region, region.texelCount < ShadowRegion.full.texelCount {
                            entry.faces[face].dirtyRegion = region
                            continue
                        }
                    }
                    entry.faces[face] = LocalShadowFaceState(matrix: matrix)
                }
                entries[key] = entry
            }
        }
        let sameSize = previous.map {
            $0.texture.arrayLength == max(1, faceCount) && ($0.texture.width > 1) == (faceCount > 0)
        } ?? false
        let unchangedLayout = sameSize ? fitShadowSlices(activeKeys, keeping: entries, faceCount: faceCount) : nil
        let texture: MTLTexture
        let slots: [LocalShadowProjection: Int]
        var migration: LocalShadowMigration?
        if let previous, let unchangedLayout {
            texture = previous.texture
            slots = unchangedLayout
        } else {
            texture = try localShadowArray(faceCount: faceCount)
            var nextSlice = 0
            var packed: [LocalShadowProjection: Int] = [:]
            var copies: [LocalShadowFace: Int] = [:]
            for key in activeKeys {
                packed[key] = nextSlice
                nextSlice += key.faceCount
                guard var entry = entries[key] else { continue }
                for face in entry.faces.indices {
                    if entry.faces[face].canReuse() {
                        copies[LocalShadowFace(light: key, index: face)] = entry.firstSlice + face
                    }
                    let region = copies[LocalShadowFace(light: key, index: face)] == nil ? nil : entry.faces[face].dirtyRegion
                    entry.faces[face] = LocalShadowFaceState(matrix: entry.faces[face].matrix, dirtyRegion: region)
                }
                entries[key] = entry
            }
            slots = packed
            if let previous, !copies.isEmpty {
                migration = LocalShadowMigration(source: previous.texture, sourceSlices: copies)
            }
        }
        for (key, slice) in slots {
            if entries[key] != nil {
                entries[key]?.firstSlice = slice
            } else {
                entries[key] = LocalShadowEntry(firstSlice: slice, faces: (0..<key.faceCount).map {
                    LocalShadowFaceState(matrix: localShadowMatrix(for: key, face: $0))
                })
            }
        }
        let gpuLights = lights.isEmpty ? [GPUSceneLight(fallback)] : zip(lights, keys).map { light, key in
            GPUSceneLight(light, shadowSlice: key.flatMap { entries[$0]?.firstSlice })
        }
        var matrices: MTLBuffer?
        if faceCount > 0 {
            var projections = Array(repeating: matrix_identity_float4x4, count: faceCount)
            for entry in entries.values {
                projections.replaceSubrange(entry.firstSlice..<(entry.firstSlice + entry.faces.count), with: entry.faces.map(\.matrix))
            }
            matrices = projections.withUnsafeBytes { bytes in
                device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
            }
            guard matrices != nil else { throw StudioAssetError.invalid("local shadow matrices") }
        }
        return LocalShadowCache(meshRevision: scene.meshRevision, meshes: scene.meshes, bounds: meshes.map(\.bounds),
                                lights: lights, gpuLights: gpuLights, texture: texture, matrices: matrices, entries: entries, migration: migration)
    }

    private func fitShadowSlices(_ keys: [LocalShadowProjection], keeping entries: [LocalShadowProjection: LocalShadowEntry],
                                 faceCount: Int) -> [LocalShadowProjection: Int]? {
        var occupied = Array(repeating: false, count: faceCount)
        var slots = entries.mapValues(\.firstSlice)
        for (key, first) in slots {
            for slice in first..<(first + key.faceCount) { occupied[slice] = true }
        }
        for key in keys.sorted(by: { $0.faceCount > $1.faceCount }) where slots[key] == nil {
            guard let first = (0...(faceCount - key.faceCount)).first(where: { start in
                !occupied[start..<(start + key.faceCount)].contains(true)
            }) else { return nil }
            slots[key] = first
            for slice in first..<(first + key.faceCount) { occupied[slice] = true }
        }
        return slots
    }

    private func localShadowMatrix(for light: LocalShadowProjection, face: Int) -> simd_float4x4 {
        var far = light.far
        if light.kind == .point, light.range == nil {
            for mesh in meshes where light.intersects(mesh.bounds, face: face) {
                far = max(far, simd_distance(light.position, mesh.bounds.center) + mesh.bounds.radius)
            }
        }
        let near = min(0.01, far * 0.01)
        let halfAngle = light.outerCone ?? .pi / 4
        let focal = max(cos(halfAngle), 1e-6) / max(sin(halfAngle), 1e-6)
        let scale = 1 / (near / far - 1)
        let projection = simd_float4x4(columns: (SIMD4(focal,0,0,0), SIMD4(0,focal,0,0),
            SIMD4(0,0,scale,-1), SIMD4(0,0,near*scale,0)))
        let direction = light.kind == .point ? LocalShadowProjection.pointDirections[face] : light.direction
        return projection * Self.lookAt(eye: light.position, backward: -direction)
    }

    private func encodeShadow(_ command: MTLCommandBuffer, texture: MTLTexture, slice: Int,
                              projection: simd_float4x4, draw: Bool, signalFence: Bool,
                              localFace: LocalShadowFace? = nil, region: ShadowRegion? = nil) throws {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.depthAttachment.texture = texture
        descriptor.depthAttachment.slice = slice
        descriptor.depthAttachment.loadAction = region == nil ? .clear : .load
        descriptor.depthAttachment.storeAction = .store
        descriptor.depthAttachment.clearDepth = 1
        guard let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else {
            throw StudioAssetError.invalid("shadow encoder")
        }
        let isDirectional = texture.textureType == .type2D
        encoder.label = isDirectional ? "Directional shadow map" : "Local shadow map"
        if let region {
            encoder.setScissorRect(region.scissor)
            encoder.setRenderPipelineState(shadowClearPipeline)
            encoder.setDepthStencilState(shadowClearDepthState)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.setRenderPipelineState(shadowPipeline)
        encoder.setDepthStencilState(depthState)
        encoder.setFrontFacing(.counterClockwise)
        encoder.setDepthBias(isDirectional ? 0.001 : 0.00005, slopeScale: 1, clamp: isDirectional ? 0.01 : 0.001)
        var matrix = projection
        encoder.setVertexBytes(&matrix, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        if draw {
            // Fractional transmission is outside the depth-only shadow model.
            for mesh in meshes where mesh.material.alphaMode != .blend && (localFace.map { $0.light.intersects(mesh.bounds, face: $0.index) } ?? true) {
                encodeMesh(mesh, into: encoder)
            }
        }
        if signalFence { encoder.updateFence(shadowFence, after: .fragment) }
        encoder.endEncoding()
    }

    private func prepare(width: Int, height: Int, scene: StudioScene) throws {
        guard width > 0, height > 0, width <= 8192, height <= 8192 else { throw StudioAssetError.invalid("render size") }
        if sceneTexture?.width != width || sceneTexture?.height != height {
            let scene = try texture(.rgba16Float, width: width, height: height, usage: [.renderTarget,.shaderRead])
            let depth = try texture(.depth32Float, width: width, height: height, usage: [.renderTarget, .shaderRead])
            let video = try texture(.rgba16Float, width: width, height: height, usage: [.shaderRead,.shaderWrite])
            let matte = try texture(.r16Float, width: width, height: height, usage: [.shaderRead,.shaderWrite])
            let shadow = try texture(.depth32Float, width: 1024, height: 1024, usage: [.renderTarget,.shaderRead])
            sceneTexture = scene; sceneDepth = depth; videoTexture = video; matteTexture = matte; shadowTexture = shadow
        }
        if meshRevision != scene.meshRevision {
            try scene.validateTextureBudget()
            try scene.validatePunctualLights()
            let loader = MTKTextureLoader(device: device)
            var samplerCache = [SceneTextureSampler(): fallbackSampler]
            func upload(_ data: Data?, sampler: SceneTextureSampler?, srgb: Bool) throws -> GPUMaterialTexture? {
                guard let data else { return nil }
                let settings = sampler ?? SceneTextureSampler()
                guard let state = samplerCache[settings] ?? device.makeSamplerState(descriptor: settings.metalDescriptor) else {
                    throw StudioAssetError.invalid("scene sampler")
                }
                samplerCache[settings] = state
                let texture = try loader.newTexture(data: data, options: [
                    .SRGB: srgb, .origin: MTKTextureLoader.Origin.topLeft,
                    .generateMipmaps: settings.minFilter.usesMipmaps
                ])
                return GPUMaterialTexture(texture: texture, sampler: state)
            }
            let uploaded = try scene.meshes.map { mesh -> GPUMesh in
                let vertices = mesh.vertices.map { vertex in
                    let uv0 = vertex.uv ?? .zero
                    let uv1 = vertex.uv1 ?? .zero
                    return GPUSceneVertex(position: vertex.position, normal: vertex.normal,
                                          uv: SIMD4(uv0.x, uv0.y, uv1.x, uv1.y), tangent: vertex.tangent ?? .zero,
                                          color: vertex.color ?? SIMD4(repeating: 1))
                }
                guard !vertices.isEmpty, let buffer = vertices.withUnsafeBytes({ bytes in
                    device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
                }) else { throw StudioAssetError.invalid("mesh upload") }
                var lower = vertices[0].position, upper = lower
                for vertex in vertices {
                    lower = simd_min(lower, vertex.position)
                    upper = simd_max(upper, vertex.position)
                }
                let samplers = mesh.material.textureSamplers
                let center = (lower + upper) * 0.5
                return try GPUMesh(buffer: buffer, count: vertices.count, center: center,
                    bounds: ShadowBounds(center: center.xyz, radius: simd_length(upper.xyz - center.xyz)), material: mesh.material,
                    transforms: GPUTextureTransforms(material: mesh.material),
                    baseTexture: upload(mesh.material.baseTexture, sampler: samplers?.base, srgb: true),
                    metallicRoughnessTexture: upload(mesh.material.metallicRoughnessTexture, sampler: samplers?.metallicRoughness, srgb: false),
                    normalTexture: upload(mesh.material.normalTexture, sampler: samplers?.normal, srgb: false),
                    emissiveTexture: upload(mesh.material.emissiveTexture, sampler: samplers?.emissive, srgb: true),
                    occlusionTexture: upload(mesh.material.occlusionTexture, sampler: samplers?.occlusion, srgb: false))
            }
            meshes = uploaded; meshRevision = scene.meshRevision
            var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
            for mesh in scene.meshes { for v in mesh.vertices { lo = simd_min(lo,v.position.xyz); hi = simd_max(hi,v.position.xyz) } }
            if !scene.meshes.isEmpty { sceneCenter = (lo+hi)/2; sceneRadius = max(1,simd_length(hi-lo)/2) }
        }
    }

    private func encodeMesh(_ mesh: GPUMesh, into encoder: MTLRenderCommandEncoder) {
        let alphaMode: Float
        switch mesh.material.alphaMode ?? .opaque {
        case .opaque: alphaMode = 0
        case .mask: alphaMode = 1
        case .blend: alphaMode = 2
        }
        var material = MaterialParameters(
            baseColor: mesh.material.baseColor,
            factors: SIMD4(mesh.material.metallic, mesh.material.roughness,
                           mesh.baseTexture == nil ? 0 : 1, mesh.metallicRoughnessTexture == nil ? 0 : 1),
            normalMap: SIMD4(mesh.normalTexture == nil ? 0 : 1, mesh.material.normalScale ?? 1, 0, 0),
            alpha: SIMD4(alphaMode, mesh.material.alphaCutoff ?? 0.5, 0, 0),
            emission: SIMD4(mesh.material.emissiveFactor ?? .zero, mesh.emissiveTexture == nil ? 0 : 1),
            transforms: mesh.transforms,
            occlusionStrength: mesh.occlusionTexture == nil ? 0 : (mesh.material.occlusionStrength ?? 1),
            unlit: mesh.material.unlit == true ? 1 : 0)
        encoder.setCullMode(mesh.material.doubleSided == true ? .none : .back)
        let textures = [mesh.baseTexture, mesh.metallicRoughnessTexture, mesh.normalTexture, mesh.emissiveTexture, mesh.occlusionTexture]
        for (offset, binding) in textures.enumerated() {
            encoder.setFragmentTexture(binding?.texture ?? fallback, index: offset + 1)
            encoder.setFragmentSamplerState(binding?.sampler ?? fallbackSampler, index: offset + 1)
        }
        encoder.setFragmentBytes(&material, length: MemoryLayout<MaterialParameters>.stride, index: 1)
        encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.count)
    }

    private func importVideo(_ frame: VideoFrame) -> ImportedVideo? {
        let buffer = frame.pixelBuffer, format = CVPixelBufferGetPixelFormatType(buffer)
        let result = ImportedVideo(frame: frame)
        let formats: [MTLPixelFormat]
        switch format {
        case kCVPixelFormatType_32BGRA: formats = [.bgra8Unorm]
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            formats = [.r8Unorm,.rg8Unorm]; result.isYUV = true
            result.isFullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            formats = [.r16Unorm,.rg16Unorm]; result.isYUV = true; result.isTenBit = true
            result.isFullRange = format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        default: return nil
        }
        for (plane, metalFormat) in formats.enumerated() {
            var wrapper: CVMetalTexture?
            let w = result.isYUV ? CVPixelBufferGetWidthOfPlane(buffer,plane) : CVPixelBufferGetWidth(buffer)
            let h = result.isYUV ? CVPixelBufferGetHeightOfPlane(buffer,plane) : CVPixelBufferGetHeight(buffer)
            guard CVMetalTextureCacheCreateTextureFromImage(nil,textureCache,buffer,nil,metalFormat,w,h,plane,&wrapper) == kCVReturnSuccess,
                  let wrapper, let texture = CVMetalTextureGetTexture(wrapper) else { return nil }
            result.wrappers.append(wrapper); result.textures.append(texture)
        }
        return result
    }

    /// Returns an uncommitted final command buffer. The caller may attach a drawable before commit.
    func encode(frame: VideoFrame?, target: MTLTexture, settings inputSettings: StudioRenderSettings,
                metrics: RealtimeMetricsStore, now: Double, frameSourceID: UUID? = nil,
                capture10Bit: Bool = false, savedMatte: MTLTexture? = nil, enforceRealtimeGPUDeadline: Bool = true,
                capture: ((MTLCommandBuffer, MTLTexture, MTLTexture?, MTLFence, TakeAuxiliaryFrame) -> Void)? = nil) throws -> MTLCommandBuffer {
        var resolvedSettings = inputSettings
        let aligned = inputSettings.poseAlignment.flatMap { alignment in
            alignment.sourceID == frameSourceID ? alignment.resolve(videoCaptureTime: frame?.telemetry.captured,now: now) : nil
        }
        let unaligned = inputSettings.requirePoseAlignment && aligned == nil
        if let aligned {
            resolvedSettings.camera.worldFromCamera = aligned.transform
            if var calibration = resolvedSettings.camera.calibration {
                calibration.worldFromCamera = (0..<4).flatMap { [aligned.transform[$0].x,aligned.transform[$0].y,aligned.transform[$0].z,aligned.transform[$0].w] }
                resolvedSettings.camera.calibration = calibration
            }
        }
        let settings = resolvedSettings
        let chromaKey = settings.chromaKey
        let debugView = settings.protectMissingInput ? CompositeDebugView.composite : settings.debugView
        let showTrimap = debugView == .trimap
        if showTrimap {
            if trimapTexture?.width != target.width || trimapTexture?.height != target.height {
                trimapTexture = try texture(.r8Unorm, width: target.width, height: target.height, usage: [.shaderRead, .shaderWrite])
            }
        } else {
            trimapTexture = nil
        }
        let trimap = trimapTexture ?? fallback
        let showDepth = debugView == .depth || debugView == .depthConfidence
        let depthTextures: DepthPreviewTextureCache.Textures?
        if showDepth {
            depthTextures = try depthPreviewCache.textures(for: settings.depthPreview,sourceID: frameSourceID,now: now)
        } else { depthTextures = nil }
        if showDepth {
            let input = settings.depthPreview.flatMap { $0.sourceID == frameSourceID ? $0 : nil }
            metrics.recordDepthPreview(DepthPreviewTelemetry(available: depthTextures != nil,
                width: input.map { Int($0.packet.header.width) },height: input.map { Int($0.packet.header.height) },
                ageMilliseconds: input.flatMap { $0.capturedHostSeconds.isFinite && now.isFinite ? (now-$0.capturedHostSeconds)*1000 : nil },
                sameARKitFrame: frame.map { frame in
                    input?.matchesARKitFrame(sourceID: frameSourceID, sequence: frame.identifier,
                                             captureNanoseconds: frame.arKitCaptureNanoseconds, now: now) == true
                }))
        } else { metrics.recordDepthPreview(nil) }
        var alignmentTelemetry = settings.poseAlignment.map { alignment in
            PoseAlignmentTelemetry(mode: aligned.flatMap { .init(rawValue: $0.mode.rawValue) } ?? .unavailable,
                horizonMilliseconds: aligned?.horizonMilliseconds,
                predictionErrorMeters: alignment.history.predictionErrorMeters,
                predictionErrorRadians: alignment.history.predictionErrorRadians,
                predictionErrorHorizonMilliseconds: alignment.history.predictionErrorHorizonMilliseconds)
        }
        try prepare(width: target.width, height: target.height, scene: settings.scene)
        let wantsMatteHistory = settings.temporalMatteEnabled && settings.chromaEnabled &&
            settings.temporalMatteStrength > 0 && settings.temporalMatteStrength <= 0.8
        if wantsMatteHistory {
            if historyVideoTexture?.width != target.width || historyVideoTexture?.height != target.height {
                let video = try texture(.rgba16Float,width: target.width,height: target.height,usage: [.shaderRead])
                let matte = try texture(.r16Float,width: target.width,height: target.height,usage: [.shaderRead])
                historyVideoTexture = video; historyMatteTexture = matte
                matteHistoryPolicy.reset()
            }
        } else {
            historyVideoTexture = nil; historyMatteTexture = nil; matteHistoryPolicy.reset()
        }
        guard let sceneTexture, let sceneDepth, let videoTexture, let matteTexture, let shadowTexture,
              let conversion = queue.makeCommandBuffer(), let command = queue.makeCommandBuffer() else { throw StudioAssetError.invalid("frame resources") }
        let age = frame.map { now - CMTimeGetSeconds($0.hostReceiveTime) }
        let active = VideoInputHealth.evaluate(ageSeconds: age, qualityLost: frame?.quality == .lost,
                                               timeoutSeconds: settings.profile.inputTimeoutSeconds,
                                               captureAgeSeconds: frame?.telemetry.captured.map { now-$0 }) == .active
        let importStart = CACurrentMediaTime()
        let imported = active ? frame.flatMap(importVideo) : nil
        let encoding = frame.flatMap { settings.inputEncoding.resolved(for: $0.colorMetadata) }
        let gpuProtected = enforceRealtimeGPUDeadline && metrics.read().gpuProtected
        let protection: OutputProtection = gpuProtected ? .gpuOverload : settings.trackingLost ? .trackingLost :
            !active ? .inputLost : unaligned ? .poseUnaligned : imported == nil ? .unsupportedFormat : encoding == nil ? .unknownColor : .normal
        metrics.recordProtection(protection)
        let hasVideo = protection == .normal
        if debugView == .pose, hasVideo, let aligned, let frame, let frameSourceID {
            alignmentTelemetry?.preview = .init(sourceID: frameSourceID, frameIdentifier: frame.identifier,
                                                transform: aligned.transform)
        }
        metrics.recordPoseAlignment(alignmentTelemetry ?? (settings.requirePoseAlignment
            ? PoseAlignmentTelemetry(mode: .unavailable,horizonMilliseconds: nil,predictionErrorMeters: nil,
                predictionErrorRadians: nil,predictionErrorHorizonMilliseconds: nil) : nil))
        let format = frame.map { String(CVPixelBufferGetPixelFormatType($0.pixelBuffer), radix: 16) } ?? "none"
        if let frame, imported != nil {
            metrics.recordInput(frame, renderTime: now, importMilliseconds: (CACurrentMediaTime()-importStart)*1000)
            metrics.recordFormatImport(format: format, milliseconds: (CACurrentMediaTime()-importStart)*1000,
                                       budget: settings.profile.textureImportBudgetMilliseconds)
        }
        let c = settings.camera.calibration
        var videoParams = videoParameters(camera: settings.camera, frame: frame, imported: imported,
            encoding: encoding, hasVideo: hasVideo)
        // Debug comparisons use the same imported texture and conversion pass.
        if debugView == .lensCorrection { videoParams.matrix.w = 1 }
        if debugView == .colorConversion { videoParams.matrix.w = 2 }
        let compositeView = debugView == .composite || debugView == .pose || debugView == .keyComparison
        let wantsOcclusion = settings.depthOcclusionEnabled && compositeView && aligned != nil &&
            c.map { calibration in
                guard let frame else { return false }
                return calibration.source != .estimated &&
                    calibration.imageWidth == Float(CVPixelBufferGetWidth(frame.pixelBuffer)) &&
                    calibration.imageHeight == Float(CVPixelBufferGetHeight(frame.pixelBuffer))
            } == true
        let depthMatches: Bool
        let depthSameARKitFrame: Bool
        if let frame, let input = settings.depthPreview {
            depthSameARKitFrame = input.matchesARKitFrame(sourceID: frameSourceID, sequence: frame.identifier,
                                  captureNanoseconds: frame.arKitCaptureNanoseconds, now: now)
            depthMatches = depthSameARKitFrame && input.matchesVideoAspect(width: CVPixelBufferGetWidth(frame.pixelBuffer),
                                    height: CVPixelBufferGetHeight(frame.pixelBuffer))
        } else {
            depthSameARKitFrame = false
            depthMatches = false
        }
        let registeredDepth: DepthPreviewTextureCache.Textures?
        if settings.chromaEnabled || wantsOcclusion, hasVideo, depthMatches, let input = settings.depthPreview {
            registeredDepth = try? depthPreviewCache.textures(for: input, sourceID: frameSourceID, now: now)
        } else {
            registeredDepth = nil
        }
        let matteDepth = settings.chromaEnabled ? registeredDepth : nil
        let occlusionDepth = wantsOcclusion ? registeredDepth : nil
        let occlusionFlags: MTLBuffer?
        let occlusionState: TakeDepthOcclusion.State
        if capture != nil, occlusionDepth != nil {
            occlusionFlags = device.makeBuffer(length: MemoryLayout<UInt32>.size, options: .storageModeShared)
            occlusionFlags?.contents().storeBytes(of: UInt32(0), as: UInt32.self)
            occlusionState = occlusionFlags == nil ? .unavailable : .evaluated
        } else {
            occlusionFlags = nil
            if !settings.depthOcclusionEnabled { occlusionState = .disabled }
            else if settings.depthPreview == nil { occlusionState = .missingDepth }
            else if frame != nil && !depthMatches { occlusionState = .mismatchedDepth }
            else { occlusionState = .unavailable }
        }
        if !showDepth && registeredDepth == nil { depthPreviewCache.clear() }
        let personMatte: PersonMatteMask? = settings.personMatte.flatMap { mask in
            guard settings.chromaEnabled, settings.personMatteEnabled, hasVideo, let frame,
                  debugView != .lensCorrection, mask.matches(frame, source: frameSourceID, now: now) else { return nil }
            return mask
        }
        let normalization = [videoParams.distortion,videoParams.intrinsics,videoParams.options,videoParams.range,videoParams.matrix]
            .flatMap { [$0.x,$0.y,$0.z,$0.w] } + [settings.greenThreshold,settings.greenSoftness,settings.temporalMatteStrength,
                Float(frame.map { CVPixelBufferGetWidth($0.pixelBuffer) } ?? 0),Float(frame.map { CVPixelBufferGetHeight($0.pixelBuffer) } ?? 0)]
        let showsPlate = debugView == .cleanPlate || debugView == .keyComparison
        let plate = savedMatte == nil && (settings.chromaEnabled || showsPlate) ? settings.cleanPlate : nil
        var plateState: CleanPlate.State? = plate == nil ? nil : (hasVideo ? .configurationMismatch : .unavailable)
        var plateTexture: MTLTexture?
        var plateReadback: TakeGPUReadback?
        if let plate {
            let canGuide: Bool
            if let frame, let frameSourceID, let encoding, hasVideo, settings.cleanPlateFixedCamera, videoParams.matrix.w == 0 {
                canGuide = settings.chromaEnabled && plate.matches(frame,
                    binding: .init(sourceID: frameSourceID, settings: settings, frame: frame, encoding: encoding))
            } else {
                canGuide = false
            }
            if showsPlate || canGuide {
                plateTexture = normalizedCleanPlate(plate, on: conversion, width: target.width, height: target.height)
            }
            if canGuide {
                plateState = .unavailable
                if plateTexture != nil,
                   let buffer = device.makeBuffer(length: MemoryLayout<CleanPlateGuidance>.stride, options: .storageModeShared) {
                    plateReadback = .init(buffer: buffer)
                }
            } else if showsPlate && !settings.chromaEnabled {
                plateState = nil
            }
        } else {
            normalizedPlate = nil
        }
        let historyKey = frameSourceID.map { TemporalMattePolicy.Key(sourceID: $0,width: target.width,height: target.height,
            pixelFormat: frame.map { CVPixelBufferGetPixelFormatType($0.pixelBuffer) } ?? 0,normalization: normalization,
            quality: frame?.quality ?? .lost, sourceGeneration: frame?.telemetry.sourceGeneration) }
        var nextMattePolicy = matteHistoryPolicy
        let historyMode = nextMattePolicy.next(key: historyKey,sequence: frame?.identifier,captureTime: frame?.telemetry.captured,
            enabled: wantsMatteHistory && hasVideo && matteDepth == nil && personMatte == nil)
        let usesMatteHistory = historyMode == .reset || historyMode == .blend
        if plateReadback != nil && usesMatteHistory {
            if unguidedMatteTexture?.width != target.width || unguidedMatteTexture?.height != target.height {
                unguidedMatteTexture = try? texture(.r16Float, width: target.width, height: target.height, usage: [.shaderWrite])
            }
            if unguidedMatteTexture == nil { plateReadback = nil }
        } else if plate == nil {
            unguidedMatteTexture = nil
        }
        let unguidedMatte = plateReadback != nil && usesMatteHistory ? unguidedMatteTexture : nil
        metrics.recordTemporalMatte(historyMode)
        guard let normalizeEncoder = conversion.makeComputeCommandEncoder() else { throw StudioAssetError.invalid("normalize encoder") }
        normalizeEncoder.label = "Normalize + lens undistort + SDR decode"
        normalizeEncoder.setComputePipelineState(normalize)
        normalizeEncoder.setTexture(imported?.textures.first ?? fallback,index: 0)
        normalizeEncoder.setTexture(imported?.textures.last ?? fallback,index: 1)
        normalizeEncoder.setTexture(videoTexture,index: 2)
        normalizeEncoder.setBytes(&videoParams,length: MemoryLayout<VideoParameters>.stride,index: 0)
        dispatch(normalizeEncoder, pipeline: normalize, width: target.width, height: target.height)
        normalizeEncoder.endEncoding()
        conversionSerial &+= 1
        conversion.encodeSignalEvent(conversionEvent,value: conversionSerial)
        command.encodeWaitForEvent(conversionEvent,value: conversionSerial)
        let conversionBudget = settings.profile.conversionBudgetMilliseconds
        conversion.addCompletedHandler { completed in
            if imported != nil { metrics.recordFormatConversion(format: format, start: completed.gpuStartTime, end: completed.gpuEndTime, budget: conversionBudget) }
            _ = imported // Keep CVMetalTexture and CVPixelBuffer alive through conversion.
        }
        conversion.commit()

        let legacyLight = ScenePunctualLight(kind: .directional, position: .zero,
            direction: -settings.scene.lightDirection, color: settings.scene.lightColor,
            intensity: settings.scene.lightIntensity, range: nil, innerConeAngle: nil, outerConeAngle: nil)
        let lights = settings.scene.punctualLights ?? [legacyLight]
        let shadowLightIndex = lights.firstIndex { $0.kind == .directional && $0.intensity > 0 }
        let lightView: simd_float4x4
        if let shadowLightIndex {
            let direction = simd_normalize(-lights[shadowLightIndex].direction)
            lightView = Self.lookAt(eye: sceneCenter + direction * (sceneRadius * 2 + 1), target: sceneCenter)
        } else {
            lightView = matrix_identity_float4x4
        }
        var localShadows: LocalShadowCache
        if let cached = localShadowCache, !cached.hasUnsubmittedCommand,
           cached.meshRevision == settings.scene.meshRevision, cached.lights == lights {
            localShadows = cached
        } else {
            try settings.scene.validatePunctualLights()
            localShadows = try makeLocalShadowCache(scene: settings.scene, lights: lights, fallback: legacyLight)
        }
        let radius = sceneRadius*1.3
        let near: Float = 0.01, far = sceneRadius*5+5
        let ortho = simd_float4x4(columns: (SIMD4(1/radius,0,0,0),SIMD4(0,1/radius,0,0),SIMD4(0,0,1/(near-far),0),SIMD4(0,0,near/(near-far),1)))
        let cameraWorld = c?.transform ?? settings.camera.worldFromCamera
        let projection = settings.camera.projection(aspectRatio: Float(target.width)/Float(target.height))
        let view = simd_inverse(cameraWorld)
        var sceneParams = SceneParameters(viewProjection: projection*view,
            lightProjection: ortho*lightView, camera: cameraWorld.columns.3, lightCount: UInt32(lights.count),
            shadowLightIndex: shadowLightIndex.map(UInt32.init) ?? UInt32.max)
        let lut = settings.compositeLUT
        let lutTexture = try compositeLUTTexture(lut)
        let backgroundLayer = settings.graphics.background.flatMap { $0.isDisplayed ? $0 : nil }
        let titleLayers = Array(settings.graphics.titles.filter(\.isDisplayed).prefix(StudioGraphicStack.maximumTitles))
        let graphicBackground = try backgroundLayer.map { try $0.image.texture(on: device) }
        let graphicTitles = try titleLayers.map { try $0.image.texture(on: device) }
        let titleLayouts = titleLayers.map(\.layout) + Array(repeating: SIMD4<Float>.zero,
            count: StudioGraphicStack.maximumTitles - titleLayers.count)
        let blockOutput = protection != .normal && protection != .inputLost || protection == .inputLost && settings.protectMissingInput
        var dirtyFaces: [LocalShadowFace] = []
        if !blockOutput {
            let keys = localShadows.entries.keys.sorted { localShadows.entries[$0]!.firstSlice < localShadows.entries[$1]!.firstSlice }
            for key in keys {
                for index in 0..<key.faceCount {
                    let face = LocalShadowFace(light: key, index: index)
                    let copying = localShadows.migration?.sourceSlices[face] != nil
                    let validDepth = copying || localShadows.entries[key]!.faces[index].canReuse()
                    if !validDepth { localShadows.entries[key]?.faces[index].dirtyRegion = nil }
                    if !validDepth || localShadows.entries[key]?.faces[index].dirtyRegion != nil {
                        dirtyFaces.append(face)
                    }
                }
            }
        }
        localShadowPassesEncoded = 0
        localShadowTexelsRedrawn = 0
        for pass in try frameGraph.orderedPasses() {
            switch pass.name {
            case "shadow":
                if let migration = localShadows.migration {
                    guard let blit = command.makeBlitCommandEncoder() else {
                        throw StudioAssetError.invalid("local shadow migration")
                    }
                    blit.label = "Move cached local shadow faces"
                    for (face, sourceSlice) in migration.sourceSlices {
                        let destinationSlice = localShadows.entries[face.light]!.firstSlice + face.index
                        blit.copy(from: migration.source, sourceSlice: sourceSlice, sourceLevel: 0,
                                  to: localShadows.texture, destinationSlice: destinationSlice, destinationLevel: 0,
                                  sliceCount: 1, levelCount: 1)
                        localShadows.entries[face.light]?.faces[face.index].writer = command
                    }
                    blit.endEncoding()
                    localShadows.migration = nil
                }
                try encodeShadow(command, texture: shadowTexture, slice: 0, projection: sceneParams.lightProjection,
                                 draw: !blockOutput && shadowLightIndex != nil, signalFence: dirtyFaces.isEmpty)
                for face in dirtyFaces {
                    let entry = localShadows.entries[face.light]!
                    let state = entry.faces[face.index]
                    try encodeShadow(command, texture: localShadows.texture, slice: entry.firstSlice + face.index,
                                     projection: state.matrix, draw: true,
                                     signalFence: localShadowPassesEncoded + 1 == dirtyFaces.count, localFace: face,
                                     region: state.dirtyRegion)
                    localShadowPassesEncoded += 1
                    localShadowTexelsRedrawn += (state.dirtyRegion ?? .full).texelCount
                    localShadows.entries[face.light]?.faces[face.index].dirtyRegion = nil
                    localShadows.entries[face.light]?.faces[face.index].ready = false
                    localShadows.entries[face.light]?.faces[face.index].writer = command
                }
            case "scene":
                let d = MTLRenderPassDescriptor()
                d.colorAttachments[0].texture = sceneTexture; d.colorAttachments[0].loadAction = .clear
                d.colorAttachments[0].storeAction = .store
                d.colorAttachments[0].clearColor = graphicBackground == nil
                    ? MTLClearColor(red: 0.015, green: 0.02, blue: 0.04, alpha: 1)
                    : MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                d.depthAttachment.texture = sceneDepth; d.depthAttachment.loadAction = .clear; d.depthAttachment.storeAction = occlusionDepth == nil ? .dontCare : .store; d.depthAttachment.clearDepth = 1
                guard let e = command.makeRenderCommandEncoder(descriptor: d) else { throw StudioAssetError.invalid("scene encoder") }
                e.label = "Scene-linear PBR"
                e.waitForFence(shadowFence,before: .fragment)
                e.setRenderPipelineState(meshPipeline); e.setDepthStencilState(depthState)
                e.setFrontFacing(.counterClockwise); e.setCullMode(.back)
                e.setVertexBytes(&sceneParams,length: MemoryLayout<SceneParameters>.stride,index: 1)
                e.setFragmentBytes(&sceneParams,length: MemoryLayout<SceneParameters>.stride,index: 0)
                e.setFragmentTexture(shadowTexture,index: 0)
                e.setFragmentTexture(localShadows.texture, index: 6)
                if let matrices = localShadows.matrices {
                    e.setFragmentBuffer(matrices, offset: 0, index: 3)
                } else {
                    var unusedShadowMatrix = matrix_identity_float4x4
                    e.setFragmentBytes(&unusedShadowMatrix, length: MemoryLayout<simd_float4x4>.stride, index: 3)
                }
                localShadows.gpuLights.withUnsafeBytes { bytes in
                    e.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 2)
                }
                if !blockOutput {
                    for mesh in meshes where mesh.material.alphaMode != .blend {
                        encodeMesh(mesh, into: e)
                    }
                    let blended = meshes.filter { $0.material.alphaMode == .blend }
                        .map { (mesh: $0, depth: simd_dot(view.transpose.columns.2, $0.center)) }
                        .sorted { $0.depth < $1.depth }
                    if !blended.isEmpty {
                        e.setRenderPipelineState(blendMeshPipeline)
                        e.setDepthStencilState(blendDepthState)
                        for item in blended { encodeMesh(item.mesh, into: e) }
                    }
                }
                e.updateFence(sceneFence,after: .fragment); e.endEncoding()
            case "matte":
                guard let e = command.makeComputeCommandEncoder() else { throw StudioAssetError.invalid("matte encoder") }
                e.label = "Explicit alpha matte"
                if let plateReadback, let plateTexture {
                    e.setComputePipelineState(verifyPlatePipeline)
                    e.setTexture(videoTexture, index: 0)
                    e.setTexture(plateTexture, index: 1)
                    e.setBuffer(plateReadback.buffer, offset: 0, index: 0)
                    e.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                                      threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
                    e.memoryBarrier(scope: .buffers)
                }
                e.setComputePipelineState(mattePipeline)
                e.setTexture(videoTexture,index: 0); e.setTexture(matteTexture,index: 1)
                e.setTexture(historyVideoTexture ?? fallback,index: 2)
                e.setTexture(historyMatteTexture ?? fallback,index: 3)
                e.setTexture(trimap,index: 4)
                e.setTexture(matteDepth?.depth ?? fallback, index: 5)
                e.setTexture(matteDepth?.confidence ?? depthConfidenceFallback, index: 6)
                e.setTexture(personMatte?.texture ?? fallback, index: 7)
                e.setTexture(plateTexture ?? fallback, index: 8)
                e.setTexture(unguidedMatte ?? matteTexture, index: 9)
                if let plateReadback {
                    e.setBuffer(plateReadback.buffer, offset: 0, index: 4)
                } else {
                    var noPlate = CleanPlateGuidance()
                    e.setBytes(&noPlate, length: MemoryLayout<CleanPlateGuidance>.stride, index: 4)
                }
                var guidance = UInt32((matteDepth == nil ? 0 : 1) | (personMatte == nil ? 0 : 2) |
                    (unguidedMatte == nil ? 0 : 4))
                e.setBytes(&videoParams, length: MemoryLayout<VideoParameters>.stride, index: 2)
                e.setBytes(&guidance, length: MemoryLayout<UInt32>.stride, index: 3)
                var key = SIMD4<Float>(settings.chromaEnabled ? 1 : 0,settings.greenThreshold,settings.greenSoftness,showTrimap ? 1 : 0)
                e.setBytes(&key,length: MemoryLayout<SIMD4<Float>>.stride,index: 0)
                var temporal = SIMD4<Float>(settings.temporalMatteStrength,0.08,0.25,
                    historyMode == .reuse ? 2 : historyMode == .blend ? 1 : 0)
                e.setBytes(&temporal,length: MemoryLayout<SIMD4<Float>>.stride,index: 1)
                dispatch(e,pipeline: mattePipeline,width: target.width,height: target.height)
                e.updateFence(matteFence); e.endEncoding()
            case "composite":
                var outputs = [(target, compositePipeline)]
                if capture10Bit {
                    if highPrecisionOutput?.width != target.width || highPrecisionOutput?.height != target.height {
                        highPrecisionOutput = try texture(.rgba16Float, width: target.width, height: target.height,
                            usage: [.renderTarget, .shaderRead])
                    }
                    if let highPrecisionOutput { outputs.append((highPrecisionOutput, highPrecisionCompositePipeline)) }
                } else {
                    highPrecisionOutput = nil
                }
                for (output, state) in outputs {
                    let d = MTLRenderPassDescriptor()
                    d.colorAttachments[0].texture = output; d.colorAttachments[0].loadAction = .dontCare; d.colorAttachments[0].storeAction = .store
                    guard let e = command.makeRenderCommandEncoder(descriptor: d) else { throw StudioAssetError.invalid("composite encoder") }
                    e.label = "Linear composite to SDR output"
                    e.waitForFence(sceneFence,before: .fragment); e.waitForFence(matteFence,before: .fragment)
                    e.setRenderPipelineState(state)
                    e.setFragmentTexture(sceneTexture,index: 0); e.setFragmentTexture(videoTexture,index: 1); e.setFragmentTexture(savedMatte ?? matteTexture,index: 2)
                    e.setFragmentTexture(depthTextures?.depth ?? fallback,index: 3)
                    // Integer textures require a matching integer fallback.
                    e.setFragmentTexture(depthTextures?.confidence ?? depthConfidenceFallback,index: 4)
                    e.setFragmentTexture(lutTexture, index: 5)
                    e.setFragmentTexture(trimap, index: 6)
                    e.setFragmentTexture(occlusionDepth == nil ? shadowTexture : sceneDepth, index: 7)
                    e.setFragmentTexture(occlusionDepth?.depth ?? fallback, index: 8)
                    e.setFragmentTexture(occlusionDepth?.confidence ?? depthConfidenceFallback, index: 9)
                    e.setFragmentTexture(plateTexture ?? fallback, index: 10)
                    e.setFragmentTexture(graphicBackground ?? fallback, index: 11)
                    for index in 0..<StudioGraphicStack.maximumTitles {
                        e.setFragmentTexture(index < graphicTitles.count ? graphicTitles[index] : fallback, index: 12 + index)
                    }
                    var graphics = SIMD2<Float>(Float(graphicTitles.count), backgroundLayer?.layout.w ?? 0)
                    e.setFragmentBytes(&graphics, length: MemoryLayout<SIMD2<Float>>.stride, index: 7)
                    titleLayouts.withUnsafeBytes {
                        e.setFragmentBytes($0.baseAddress!, length: $0.count, index: 8)
                    }
                    let mode = debugView == .pose ? 0 : (CompositeDebugView.allCases.firstIndex(of: debugView) ?? 0)
                    let hasDebugTexture = showsPlate ? plateTexture != nil : depthTextures != nil
                    var options = SIMD4<Float>(Float(mode), blockOutput ? 1 : 0,
                        chromaKey.enabled ? chromaKey.despillStrength : 0, hasDebugTexture ? 1 : 0)
                    e.setFragmentBytes(&options,length: MemoryLayout<SIMD4<Float>>.stride,index: 0)
                    let outputFlags = capture10Bit
                        ? (output === highPrecisionOutput ? occlusionFlags : nil)
                        : occlusionFlags
                    e.setFragmentBuffer(outputFlags ?? inactiveOcclusionFlags, offset: 0, index: 6)
                    var depthParameters = SIMD4<Float>(settings.depthPreviewFarMeters.isFinite ? max(0.5,min(20,settings.depthPreviewFarMeters)) : 10,
                        Float(target.width)/Float(target.height),lut != nil ? 1 : 0,occlusionDepth == nil ? 0 : (outputFlags == nil ? 1 : 2))
                    e.setFragmentBytes(&depthParameters,length: MemoryLayout<SIMD4<Float>>.stride,index: 1)
                    var low = SIMD4<Float>(lut?.domainMin ?? .zero, 0)
                    var high = SIMD4<Float>(lut?.domainMax ?? SIMD3(repeating: 1), 0)
                    e.setFragmentBytes(&low, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
                    e.setFragmentBytes(&high, length: MemoryLayout<SIMD4<Float>>.stride, index: 3)
                    e.setFragmentBytes(&videoParams, length: MemoryLayout<VideoParameters>.stride, index: 4)
                    var projectionDepth = SIMD2<Float>(projection[2].z, projection[3].z)
                    e.setFragmentBytes(&projectionDepth, length: MemoryLayout<SIMD2<Float>>.stride, index: 5)
                    e.drawPrimitives(type: .triangle,vertexStart: 0,vertexCount: 3); e.endEncoding()
                }
            case "matteHistory":
                if historyMode == .reset || historyMode == .blend {
                    guard let historyVideoTexture, let historyMatteTexture,
                          let encoder = command.makeBlitCommandEncoder() else {
                        matteHistoryPolicy.reset(); throw StudioAssetError.invalid("matte history encoder")
                    }
                    encoder.label = "Retain previous video and matte on GPU"
                    encoder.waitForFence(matteFence)
                    encoder.copy(from: videoTexture,to: historyVideoTexture)
                    encoder.copy(from: unguidedMatte ?? matteTexture,to: historyMatteTexture)
                    encoder.endEncoding()
                }
            default: break // Normalize is encoded in its isolated timing command buffer.
            }
        }
        let timing = ConversionTiming(conversion)
        command.addCompletedHandler { completed in
            metrics.recordGPUCompletion(start: timing.buffer.gpuStartTime,end: completed.gpuEndTime,budget: settings.profile.gpuBudgetMilliseconds)
        }
        command.addCompletedHandler { [id = plate?.id, state = plateState, readback = plateReadback] completed in
            let result = completed.status == .completed ? readback?.cleanPlateState ?? state : (id == nil ? nil : .unavailable)
            metrics.recordCleanPlate(id: id, state: result)
        }
        matteHistoryPolicy = nextMattePolicy
        if let capture {
            let inputTime = frame?.telemetry.captured.flatMap { $0.isFinite ? $0 : nil }
            let depth = settings.depthPreview.flatMap { input -> DepthPreviewInput? in
                guard hasVideo, let inputTime, input.isCurrent(sourceID: frameSourceID, now: now),
                      abs(input.capturedHostSeconds - inputTime) <= 0.1 else { return nil }
                return input
            }
            let auxiliary = TakeAuxiliaryFrame(sourceID: frameSourceID, inputSequence: frame?.identifier,
                inputHostSeconds: inputTime, originalVideo: hasVideo ? frame.map { .init(buffer: $0.pixelBuffer, color: $0.colorMetadata) } : nil,
                depth: depth, pose: hasVideo ? aligned.map(TakeAuxiliaryFrame.Pose.init) : nil,
                colorConversion: .init(requested: settings.inputEncoding, applied: hasVideo ? encoding : nil),
                lut: .init(reference: lut?.reference, applied: lut != nil && !blockOutput &&
                    (debugView == .composite || debugView == .pose)),
                depthOcclusion: .init(state: occlusionState), depthSameARKitFrame: depth == nil ? nil : depthSameARKitFrame,
                depthOcclusionReadback: occlusionFlags.map { .init(buffer: $0) },
                cleanPlateState: plateState, cleanPlateReadback: plateReadback, chromaKey: chromaKey)
            capture(command, highPrecisionOutput ?? target, hasVideo ? matteTexture : nil, matteFence, auxiliary)
        }
        localShadows.lastCommand = command
        localShadowCache = localShadows
        return command
    }

    private func videoParameters(camera: CameraRig, frame: VideoFrame?, imported: ImportedVideo?,
                                 encoding: SDRInputEncoding?, hasVideo: Bool) -> VideoParameters {
        let c = camera.calibration
        var videoParams = VideoParameters(distortion: SIMD4(c?.k1 ?? camera.lens.radialDistortionK1,c?.k2 ?? 0,c?.k3 ?? 0,c?.p1 ?? 0),
            intrinsics: SIMD4((c?.cx ?? 0.5)/(c?.imageWidth ?? 1),(c?.cy ?? 0.5)/(c?.imageHeight ?? 1),
                              (c?.fx ?? 1)/(c?.imageWidth ?? 1),(c?.fy ?? 1)/(c?.imageHeight ?? 1)),
            options: SIMD4(c?.p2 ?? 0,Float(encoding?.shaderCode ?? 3),hasVideo ? 1 : 0,imported?.isYUV == true ? 1 : 0),
            range: SIMD4(0,1,0.5,1), matrix: SIMD4(0.2126,0.0722,1,0))
        if let imported, imported.isYUV {
            let maximum: Float = imported.isTenBit ? 1023 : 255
            let multiplier: Float = imported.isTenBit ? 4 : 1
            videoParams.range = imported.isFullRange ? SIMD4(0,1,128*multiplier/maximum,1) :
                SIMD4(16*multiplier/maximum,maximum/(219*multiplier),128*multiplier/maximum,maximum/(224*multiplier))
            videoParams.matrix.z = imported.isTenBit ? 65535/(64*1023) : 1
            if frame?.colorMetadata.yCbCrMatrix == "ITU_R_601_4" { videoParams.matrix.x = 0.299; videoParams.matrix.y = 0.114 }
            if frame?.colorMetadata.yCbCrMatrix == "ITU_R_2020" { videoParams.matrix.x = 0.2627; videoParams.matrix.y = 0.0593 }
        }
        return videoParams
    }

    private func normalizedCleanPlate(_ plate: CleanPlate, on command: MTLCommandBuffer,
                                      width: Int, height: Int) -> MTLTexture? {
        if let cached = normalizedPlate, cached.id == plate.id, cached.texture.width == width,
           cached.texture.height == height, cached.command.status != .notEnqueued, cached.command.status != .error { return cached.texture }
        let frame = VideoFrame(identifier: 0, captureTime: .zero, hostReceiveTime: .zero,
            colorMetadata: plate.source.color, pixelBuffer: plate.source.buffer, quality: .nominal)
        guard let imported = importVideo(frame),
              let output = try? texture(.rgba16Float, width: width, height: height, usage: [.shaderRead, .shaderWrite]),
              let encoder = command.makeComputeCommandEncoder() else { return nil }
        encoder.label = "Normalize clean plate"
        encoder.setComputePipelineState(normalize)
        encoder.setTexture(imported.textures.first, index: 0)
        encoder.setTexture(imported.textures.last, index: 1)
        encoder.setTexture(output, index: 2)
        var camera = CameraRig.preview
        camera.calibration = plate.binding.calibration
        camera.lens.radialDistortionK1 = plate.binding.radialDistortion
        var parameters = videoParameters(camera: camera, frame: frame, imported: imported,
            encoding: plate.binding.encoding, hasVideo: true)
        encoder.setBytes(&parameters, length: MemoryLayout<VideoParameters>.stride, index: 0)
        dispatch(encoder, pipeline: normalize, width: width, height: height)
        encoder.endEncoding()
        command.addCompletedHandler { _ in withExtendedLifetime(imported) {} }
        normalizedPlate = (plate.id, output, command)
        return output
    }

    private func compositeLUTTexture(_ lut: CompositeLUT?) throws -> MTLTexture {
        if let cachedLUT, cachedLUT.reference == lut?.reference { return cachedLUT.texture }
        let size = lut?.size ?? 1
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = size
        descriptor.height = size
        descriptor.depth = size
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw StudioAssetError.invalid("3D LUT GPU texture")
        }
        let texels = lut?.texels ?? [SIMD4<Float16>(0, 0, 0, 1)]
        let rowBytes = size * MemoryLayout<SIMD4<Float16>>.stride
        texels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake3D(0, 0, 0, size, size, size), mipmapLevel: 0, slice: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: rowBytes, bytesPerImage: rowBytes * size)
        }
        cachedLUT = (lut?.reference, texture)
        return texture
    }

    private func dispatch(_ e: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth, h = max(1,min(8,pipeline.maxTotalThreadsPerThreadgroup/w))
        e.dispatchThreads(MTLSize(width: width,height: height,depth: 1),threadsPerThreadgroup: MTLSize(width: w,height: h,depth: 1))
    }

    static func lookAt(eye: SIMD3<Float>, target: SIMD3<Float>) -> simd_float4x4 {
        lookAt(eye: eye, backward: eye - target)
    }

    private static func lookAt(eye: SIMD3<Float>, backward: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(backward)
        let up = abs(z.y) > 0.95 ? SIMD3<Float>(0,0,1) : SIMD3<Float>(0,1,0)
        let x = simd_normalize(simd_cross(up,z)), y = simd_cross(z,x)
        return simd_float4x4(columns: (SIMD4(x.x,y.x,z.x,0),SIMD4(x.y,y.y,z.y,0),SIMD4(x.z,y.z,z.z,0),SIMD4(-simd_dot(x,eye),-simd_dot(y,eye),-simd_dot(z,eye),1)))
    }
}
