use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    borrow::Cow,
    env,
    fs::File,
    io::{BufWriter, Read, Write},
};
use threex_core::AssetId;
use threex_storage::gltf_geometry::{GltfGeometryBudget, import_glb_geometry};

const TEXTURE_TRANSFORM: &str = "KHR_texture_transform";
const SCENE_EXTENSIONS: [&str; 3] = [
    TEXTURE_TRANSFORM,
    "KHR_materials_unlit",
    "KHR_lights_punctual",
];
const MAX_LIGHTS: usize = 32;

#[derive(serde::Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct TextureTransform {
    offset: [f32; 2],
    scale: [f32; 2],
    rotation: f32,
    tex_coord: Option<u32>,
}

impl Default for TextureTransform {
    fn default() -> Self {
        Self {
            offset: [0.0; 2],
            scale: [1.0; 2],
            rotation: 0.0,
            tex_coord: None,
        }
    }
}

struct ImportedTexture {
    data: String,
    uv: u32,
    sampler: Value,
    transform: Option<Value>,
}

fn texture(
    texture: gltf::Texture,
    tex_coord: u32,
    extension: Option<&Value>,
    blob: &[u8],
) -> Result<ImportedTexture, Box<dyn std::error::Error>> {
    let transform = extension
        .map(|value| TextureTransform::deserialize(value))
        .transpose()?;
    if transform.as_ref().is_some_and(|t| {
        !t.rotation.is_finite() || t.offset.into_iter().chain(t.scale).any(|v| !v.is_finite())
    }) {
        return Err("invalid KHR_texture_transform".into());
    }
    let tex_coord = transform
        .as_ref()
        .and_then(|t| t.tex_coord)
        .unwrap_or(tex_coord);
    if tex_coord > 1 {
        return Err("only TEXCOORD_0 and TEXCOORD_1 textures are supported".into());
    }
    let sampler = texture.sampler();
    let sampler = json!({
        "wrapS": sampler.wrap_s().as_gl_enum(),
        "wrapT": sampler.wrap_t().as_gl_enum(),
        "magFilter": sampler.mag_filter().map_or(9729, |filter| filter.as_gl_enum()),
        "minFilter": sampler.min_filter().map_or(9729, |filter| filter.as_gl_enum()),
    });
    match texture.source().source() {
        gltf::image::Source::View { view, mime_type }
            if view.buffer().index() == 0 && matches!(mime_type, "image/png" | "image/jpeg") =>
        {
            let end = view
                .offset()
                .checked_add(view.length())
                .ok_or("image range")?;
            let bytes = blob.get(view.offset()..end).ok_or("image range")?;
            if bytes.is_empty() || bytes.len() > 8 * 1024 * 1024 {
                return Err("image size".into());
            }
            Ok(ImportedTexture {
                data: STANDARD.encode(bytes),
                uv: tex_coord,
                sampler,
                transform: transform
                    .map(|t| json!({"offset": t.offset, "scale": t.scale, "rotation": t.rotation})),
            })
        }
        _ => Err("only embedded PNG and JPEG images are supported".into()),
    }
}

fn punctual_light(
    light: gltf::khr_lights_punctual::Light<'_>,
    world: glam::Mat4,
) -> Result<Value, &'static str> {
    use gltf::khr_lights_punctual::Kind;
    let (kind, inner, outer) = match light.kind() {
        Kind::Directional => ("directional", None, None),
        Kind::Point => ("point", None, None),
        Kind::Spot {
            inner_cone_angle,
            outer_cone_angle,
        } => {
            if !inner_cone_angle.is_finite()
                || !outer_cone_angle.is_finite()
                || inner_cone_angle < 0.0
                || inner_cone_angle >= outer_cone_angle
                || outer_cone_angle > std::f32::consts::FRAC_PI_2
            {
                return Err("invalid spotlight cone");
            }
            ("spot", Some(inner_cone_angle), Some(outer_cone_angle))
        }
    };
    let position = world.w_axis.truncate();
    let direction = if kind == "point" {
        glam::Vec3::NEG_Z
    } else {
        (-world.z_axis.truncate())
            .try_normalize()
            .ok_or("invalid punctual light direction")?
    };
    let color = light.color();
    let intensity = light.intensity();
    let range = if kind == "directional" {
        None
    } else {
        light.range()
    };
    if !position.is_finite()
        || !color.iter().all(|value| (0.0..=1.0).contains(value))
        || !intensity.is_finite()
        || intensity < 0.0
        || range.is_some_and(|value| !value.is_finite() || value <= 0.0)
    {
        return Err("invalid punctual light");
    }
    Ok(json!({
        "kind": kind, "position": position.to_array(), "direction": direction.to_array(),
        "color": color, "intensity": intensity, "range": range, "innerConeAngle": inner, "outerConeAngle": outer
    }))
}

fn scene_metadata(
    document: &gltf::Gltf,
    geometry: &threex_storage::hierarchy_builder::BuildInput,
) -> Result<(Vec<Value>, Vec<Value>), Box<dyn std::error::Error>> {
    let blob = document.blob.as_deref().ok_or("missing GLB buffer")?;
    let scene = document
        .default_scene()
        .or_else(|| document.scenes().next())
        .ok_or("missing scene")?;
    // Mirror the ThreeX geometry walk; verify each primitive's topology before binding its material.
    let mut nodes: Vec<_> = scene
        .nodes()
        .map(|node| (node, glam::Mat4::IDENTITY))
        .collect();
    let mut groups = Vec::new();
    let mut lights = Vec::new();
    let (mut vertex_base, mut triangle_base) = (0usize, 0usize);
    let mut image_bytes = 0;
    while let Some((node, parent)) = nodes.pop() {
        let world = parent * glam::Mat4::from_cols_array_2d(&node.transform().matrix());
        if let Some(light) = node.light() {
            if lights.len() >= MAX_LIGHTS {
                return Err("punctual light budget exceeded".into());
            }
            lights.push(punctual_light(light, world)?);
        }
        let linear = glam::Mat3::from_mat4(world);
        let determinant = linear.determinant();
        if let Some(mesh) = node.mesh() {
            for primitive in mesh.primitives() {
                let vertices = primitive
                    .get(&gltf::Semantic::Positions)
                    .ok_or("positions")?
                    .count();
                let reader = primitive.reader(|buffer| (buffer.index() == 0).then_some(blob));
                let indices: Vec<u32> = match reader.read_indices() {
                    Some(indices) => indices.into_u32().collect(),
                    None => (0..vertices as u32).collect(),
                };
                let count = indices.len() / 3;
                let faces = geometry
                    .triangles
                    .get(triangle_base..triangle_base + count)
                    .ok_or("triangle range")?;
                for (face, local) in faces.iter().zip(indices.chunks_exact(3)) {
                    let [a, b, c] = [local[0], local[1], local[2]].map(|v| v + vertex_base as u32);
                    if *face != [a, b, c] && *face != [a, c, b] {
                        return Err("ThreeX topology mismatch".into());
                    }
                }
                let material = primitive.material();
                let unlit = material.unlit();
                let emissive_factor = if unlit {
                    [0.0; 3]
                } else {
                    material.emissive_factor()
                };
                if emissive_factor.iter().any(|v| !(0.0..=1.0).contains(v)) {
                    return Err("invalid emissive factor".into());
                }
                let emissive_texture = material
                    .emissive_texture()
                    .filter(|_| !unlit)
                    .map(|info| {
                        texture(
                            info.texture(),
                            info.tex_coord(),
                            info.extension_value(TEXTURE_TRANSFORM),
                            blob,
                        )
                    })
                    .transpose()?;
                let occlusion_info = material.occlusion_texture().filter(|_| !unlit);
                let occlusion_strength =
                    occlusion_info.as_ref().map_or(1.0, |info| info.strength());
                if !(0.0..=1.0).contains(&occlusion_strength) {
                    return Err("invalid occlusion strength".into());
                }
                let occlusion_texture = occlusion_info
                    .map(|info| {
                        texture(
                            info.texture(),
                            info.tex_coord(),
                            info.extension_value(TEXTURE_TRANSFORM),
                            blob,
                        )
                    })
                    .transpose()?;
                let alpha_mode = match material.alpha_mode() {
                    gltf::material::AlphaMode::Opaque => "OPAQUE",
                    gltf::material::AlphaMode::Mask => "MASK",
                    gltf::material::AlphaMode::Blend => "BLEND",
                };
                let alpha_cutoff = material.alpha_cutoff();
                if alpha_cutoff.is_some_and(|cutoff| !cutoff.is_finite() || cutoff < 0.0) {
                    return Err("invalid alpha cutoff".into());
                }
                let pbr = material.pbr_metallic_roughness();
                let base_texture = pbr
                    .base_color_texture()
                    .map(|info| {
                        texture(
                            info.texture(),
                            info.tex_coord(),
                            info.extension_value(TEXTURE_TRANSFORM),
                            blob,
                        )
                    })
                    .transpose()?;
                let mr_texture = pbr
                    .metallic_roughness_texture()
                    .filter(|_| !unlit)
                    .map(|info| {
                        texture(
                            info.texture(),
                            info.tex_coord(),
                            info.extension_value(TEXTURE_TRANSFORM),
                            blob,
                        )
                    })
                    .transpose()?;
                let normal_info = material.normal_texture().filter(|_| !unlit);
                let normal_scale = normal_info.as_ref().map_or(1.0, |info| info.scale());
                if !normal_scale.is_finite() {
                    return Err("invalid normal scale".into());
                }
                let normal_texture = normal_info
                    .map(|info| {
                        texture(
                            info.texture(),
                            info.tex_coord(),
                            info.extension_value(TEXTURE_TRANSFORM),
                            blob,
                        )
                    })
                    .transpose()?;
                let textures = [
                    &base_texture,
                    &mr_texture,
                    &normal_texture,
                    &emissive_texture,
                    &occlusion_texture,
                ];
                image_bytes += textures
                    .iter()
                    .filter_map(|v| v.as_ref().map(|texture| texture.data.as_str()))
                    .map(str::len)
                    .sum::<usize>();
                if image_bytes > 16 * 1024 * 1024 {
                    return Err("scene texture budget exceeded".into());
                }
                let read_uv = |set| -> Result<Vec<[f32; 2]>, Box<dyn std::error::Error>> {
                    if !textures
                        .iter()
                        .any(|texture| texture.as_ref().is_some_and(|texture| texture.uv == set))
                    {
                        return Ok(Vec::new());
                    }
                    let accessor = primitive
                        .get(&gltf::Semantic::TexCoords(set))
                        .ok_or_else(|| format!("missing TEXCOORD_{set}"))?;
                    if accessor.sparse().is_some() || accessor.count() != vertices {
                        return Err(format!("invalid TEXCOORD_{set} accessor").into());
                    }
                    let uv = reader
                        .read_tex_coords(set)
                        .ok_or("missing UV data")?
                        .into_f32()
                        .collect::<Vec<_>>();
                    if uv.len() != vertices || uv.iter().flatten().any(|v| !v.is_finite()) {
                        return Err(format!("invalid TEXCOORD_{set} values").into());
                    }
                    Ok(uv)
                };
                let uv = read_uv(0)?;
                let uv1 = read_uv(1)?;
                let mut colors = Vec::new();
                if let Some(accessor) = primitive.get(&gltf::Semantic::Colors(0)) {
                    use gltf::accessor::{DataType, Dimensions};
                    let valid_type = match accessor.data_type() {
                        DataType::F32 => !accessor.normalized(),
                        DataType::U8 | DataType::U16 => accessor.normalized(),
                        _ => false,
                    };
                    if !valid_type
                        || !matches!(accessor.dimensions(), Dimensions::Vec3 | Dimensions::Vec4)
                        || accessor.sparse().is_some()
                        || accessor.count() != vertices
                    {
                        return Err("invalid COLOR_0 accessor".into());
                    }
                    colors = reader
                        .read_colors(0)
                        .ok_or("missing COLOR_0 data")?
                        .into_rgba_f32()
                        .collect();
                    if colors.len() != vertices
                        || colors.iter().flatten().any(|v| !(0.0..=1.0).contains(v))
                    {
                        return Err("invalid COLOR_0 values".into());
                    }
                }
                let mut normals = Vec::new();
                if let Some(accessor) = primitive.get(&gltf::Semantic::Normals) {
                    if accessor.sparse().is_some()
                        || accessor.count() != vertices
                        || !determinant.is_finite()
                        || determinant == 0.0
                    {
                        return Err("invalid normal accessor or transform".into());
                    }
                    let normal_matrix = linear.inverse().transpose();
                    for value in reader.read_normals().ok_or("normal data")? {
                        let normal = (normal_matrix * glam::Vec3::from_array(value))
                            .try_normalize()
                            .ok_or("invalid vertex normal")?;
                        if !normal.is_finite() {
                            return Err("invalid vertex normal".into());
                        }
                        normals.push(normal.to_array());
                    }
                    if normals.len() != vertices {
                        return Err("normal count mismatch".into());
                    }
                }
                let mut tangents = Vec::new();
                if normal_texture.is_some() {
                    if let Some(accessor) = primitive.get(&gltf::Semantic::Tangents) {
                        if accessor.sparse().is_some()
                            || accessor.count() != vertices
                            || normals.is_empty()
                        {
                            return Err("invalid tangent accessor".into());
                        }
                        for [x, y, z, sign] in reader.read_tangents().ok_or("tangent data")? {
                            let t = (linear * glam::Vec3::new(x, y, z))
                                .try_normalize()
                                .ok_or("invalid tangent")?;
                            if !t.is_finite() || !matches!(sign, -1.0 | 1.0) {
                                return Err("invalid tangent".into());
                            }
                            tangents.push([t.x, t.y, t.z, sign * determinant.signum()]);
                        }
                        if tangents.len() != vertices {
                            return Err("tangent count mismatch".into());
                        }
                    }
                }
                let image =
                    |texture: &Option<ImportedTexture>| texture.as_ref().map(|t| json!(t.data));
                let uv_set =
                    |texture: &Option<ImportedTexture>| texture.as_ref().map_or(0, |t| t.uv);
                let sampler =
                    |texture: &Option<ImportedTexture>| texture.as_ref().map(|t| t.sampler.clone());
                let transform = |texture: &Option<ImportedTexture>| {
                    texture.as_ref().and_then(|t| t.transform.clone())
                };
                groups.push(json!({
                    "vertexBase": vertex_base, "triangleCount": count, "uv": uv, "uv1": uv1, "normals": normals, "tangents": tangents, "colors": colors,
                    "material": { "baseColor": pbr.base_color_factor(), "metallic": pbr.metallic_factor(),
                        "roughness": pbr.roughness_factor(), "baseTexture": image(&base_texture), "metallicRoughnessTexture": image(&mr_texture),
                        "normalTexture": image(&normal_texture), "normalScale": normal_scale,
                        "emissiveFactor": emissive_factor, "emissiveTexture": image(&emissive_texture),
                        "occlusionTexture": image(&occlusion_texture), "occlusionStrength": occlusion_strength,
                        "textureUVSets": { "base": uv_set(&base_texture), "metallicRoughness": uv_set(&mr_texture),
                            "normal": uv_set(&normal_texture), "emissive": uv_set(&emissive_texture),
                            "occlusion": uv_set(&occlusion_texture) },
                        "textureSamplers": { "base": sampler(&base_texture), "metallicRoughness": sampler(&mr_texture),
                            "normal": sampler(&normal_texture), "emissive": sampler(&emissive_texture),
                            "occlusion": sampler(&occlusion_texture) },
                        "textureTransforms": { "base": transform(&base_texture), "metallicRoughness": transform(&mr_texture),
                            "normal": transform(&normal_texture), "emissive": transform(&emissive_texture),
                            "occlusion": transform(&occlusion_texture) },
                        "unlit": unlit, "alphaMode": alpha_mode, "alphaCutoff": alpha_cutoff, "doubleSided": material.double_sided() }
                }));
                vertex_base += vertices;
                triangle_base += count;
            }
        }
        nodes.extend(node.children().map(|child| (child, world)));
    }
    if vertex_base != geometry.vertices.len() || triangle_base != geometry.triangles.len() {
        return Err("ThreeX geometry and material counts differ".into());
    }
    Ok((groups, lights))
}

// ThreeX imports only geometry and rejects required extensions. The bridge handles
// these scene extensions itself before passing the GLB to ThreeX.
fn geometry_input(data: &[u8]) -> Result<Cow<'_, [u8]>, Box<dyn std::error::Error>> {
    let mut glb = gltf::binary::Glb::from_slice(data)?;
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct RequiredExtensions {
        #[serde(default)]
        extensions_required: Vec<String>,
    }
    let required: RequiredExtensions = serde_json::from_slice(&glb.json)?;
    if !required
        .extensions_required
        .iter()
        .any(|name| SCENE_EXTENSIONS.contains(&name.as_str()))
    {
        return Ok(Cow::Borrowed(data));
    }

    let mut json: Value = serde_json::from_slice(&glb.json)?;
    json["extensionsRequired"] = json!(
        required
            .extensions_required
            .into_iter()
            .filter(|name| !SCENE_EXTENSIONS.contains(&name.as_str()))
            .collect::<Vec<_>>()
    );
    glb.json = Cow::Owned(serde_json::to_vec(&json)?);
    let mut bytes = Vec::new();
    glb.to_writer(&mut bytes)?;
    Ok(Cow::Owned(bytes))
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let path = env::args_os()
        .nth(1)
        .ok_or("expected an embedded GLB path")?;
    let budget = GltfGeometryBudget {
        file_bytes: 64 << 20,
        node_visits: 16_384,
        vertices: 300_000,
        triangles: 100_000,
    };
    let mut data = Vec::new();
    File::open(path)?
        .take(budget.file_bytes as u64 + 1)
        .read_to_end(&mut data)?;
    if data.len() > budget.file_bytes {
        return Err("GLB exceeds file budget".into());
    }
    let geometry_data = geometry_input(&data)?;
    let geometry = import_glb_geometry(
        &geometry_data,
        AssetId::from_bytes([1; 16]).unwrap(),
        1,
        budget,
    )
    .map_err(|error| format!("ThreeX GLB import failed: {error:?}"))?;
    let (groups, lights) = scene_metadata(&gltf::Gltf::from_slice(&geometry_data)?, &geometry)?;
    let mut output = BufWriter::new(std::io::stdout().lock());
    serde_json::to_writer(
        &mut output,
        &json!({
            "schemaVersion": 2, "vertices": &*geometry.vertices, "triangles": &*geometry.triangles, "groups": groups, "lights": lights
        }),
    )?;
    output.flush()?;
    Ok(())
}
