#include <metal_stdlib>
using namespace metal;

struct VideoParameters { float4 distortion; float4 intrinsics; float4 options; float4 range; float4 matrix; };
float3 decodeSDR(float3 c, uint transfer) {
    c = max(c, 0.0);
    if (transfer == 1) return select(pow((c+0.055)/1.055,float3(2.4)), c/12.92, c <= 0.04045);
    if (transfer == 2) return select(pow((c+0.099)/1.099,float3(1.0/0.45)), c/4.5, c < 0.081);
    return c;
}
float2 cameraSampleUV(float2 uv, constant VideoParameters& p) {
    float2 xy = (uv-p.intrinsics.xy)/p.intrinsics.zw;
    float r2 = dot(xy,xy);
    float radial = 1 + p.distortion.x*r2 + p.distortion.y*r2*r2 + p.distortion.z*r2*r2*r2;
    float p1=p.distortion.w, p2=p.options.x;
    float2 distorted = xy*radial + float2(2*p1*xy.x*xy.y+p2*(r2+2*xy.x*xy.x), p1*(r2+2*xy.y*xy.y)+2*p2*xy.x*xy.y);
    return p.intrinsics.xy + distorted*p.intrinsics.zw;
}

kernel void normalizeCamera(texture2d<float,access::sample> first [[texture(0)]],
    texture2d<float,access::sample> chroma [[texture(1)]], texture2d<float,access::write> output [[texture(2)]],
    constant VideoParameters& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
    constexpr sampler s(filter::linear,address::clamp_to_edge);
    float2 uv = (float2(gid)+0.5)/float2(output.get_width(),output.get_height());
    float2 sampleUV = cameraSampleUV(uv, p);
    bool leftHalf = uv.x < 0.5;
    // Lens comparison isolates the geometry while preserving identical color conversion.
    if (p.matrix.w == 1 && leftHalf) sampleUV = uv;
    float3 rgb = first.sample(s,sampleUV).rgb;
    if (p.options.w > 0.5) {
        float y = (rgb.r*p.matrix.z-p.range.x)*p.range.y;
        float2 cbcr = (chroma.sample(s,sampleUV).rg*p.matrix.z-p.range.z)*p.range.w;
        float kr=p.matrix.x, kb=p.matrix.y, kg=1-kr-kb;
        rgb = float3(y+2*(1-kr)*cbcr.y,
            y-2*kb*(1-kb)/kg*cbcr.x-2*kr*(1-kr)/kg*cbcr.y, y+2*(1-kb)*cbcr.x);
    }
    bool inBounds = all(sampleUV >= 0.0) && all(sampleUV <= 1.0);
    // Present the input RGB code values on the left of the color comparison
    // by compensating for the preview's sRGB output transfer.
    uint transfer = p.matrix.w == 2 && leftHalf ? 1 : uint(p.options.y);
    output.write(float4(decodeSDR(rgb,transfer), p.options.z*(inBounds ? 1.0 : 0.0)),gid);
}
float chromaAlpha(float3 rgb, float4 key) {
    float dominance = rgb.g - max(rgb.r, rgb.b);
    return 1.0 - smoothstep(key.y, key.y + max(key.z, 0.001), dominance);
}

float reliableDepth(uint2 pixel, uint2 imageSize, constant VideoParameters& p,
    texture2d<float,access::read> depth, texture2d<uint,access::read> confidence, thread bool& lowConfidence) {
    float2 uv = cameraSampleUV((float2(pixel)+0.5)/float2(imageSize), p);
    if (!all(isfinite(uv)) || any(uv < 0.0) || any(uv > 1.0)) return 0.0;
    uint2 size = uint2(depth.get_width(), depth.get_height());
    uint2 point = min(uint2(uv*float2(size)), size-1);
    float meters = depth.read(point).r;
    if (!isfinite(meters) || meters <= 0.0) return 0.0;
    lowConfidence = confidence.read(point).r != 2;
    return lowConfidence ? 0.0 : meters;
}

float reliableDepth(uint2 pixel, uint2 imageSize, constant VideoParameters& p,
    texture2d<float,access::read> depth, texture2d<uint,access::read> confidence) {
    bool lowConfidence = false;
    return reliableDepth(pixel, imageSize, p, depth, confidence, lowConfidence);
}

int confidentPersonClass(uint2 pixel, uint2 imageSize, constant VideoParameters& p,
    texture2d<float,access::read> mask) {
    float2 uv = cameraSampleUV((float2(pixel)+0.5)/float2(imageSize), p);
    if (!all(isfinite(uv)) || any(uv < 0.0) || any(uv > 1.0)) return -1;
    uint2 size = uint2(mask.get_width(), mask.get_height());
    float score = mask.read(min(uint2(uv*float2(size)), size-1)).r;
    return score >= 0.95 ? 1 : score <= 0.05 ? 0 : -1;
}

float rgbDistance(float3 a, float3 b) {
    float3 delta = abs(a-b);
    return max(delta.r, max(delta.g, delta.b));
}

// Match a small cross around a fractional edge. Reject border, invalid, and ambiguous patches.
int2 previousMattePosition(int2 pixel, texture2d<float,access::read> video,
    texture2d<float,access::read> previousVideo, constant float4& key) {
    int2 size = int2(video.get_width(), video.get_height());
    if (any(pixel < 2) || any(pixel >= size-2)) return pixel;
    constexpr int2 taps[] = {int2(0,0), int2(-1,0), int2(1,0), int2(0,-1), int2(0,1)};
    float3 current[5];
    for (uint i = 0; i < 5; ++i) {
        float4 color = video.read(uint2(pixel+taps[i]));
        if (color.a <= 0.0) return pixel;
        current[i] = color.rgb;
    }

    float best = 1.0, second = 1.0, stationary = 1.0;
    int2 match = pixel;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            int2 candidate = pixel+int2(x,y);
            float error = 0.0;
            for (uint i = 0; i < 5; ++i) {
                float4 prior = previousVideo.read(uint2(candidate+taps[i]));
                if (prior.a <= 0.0) { error = 5.0; break; }
                error += rgbDistance(current[i], prior.rgb);
            }
            error *= 0.2;
            if (x == 0 && y == 0) stationary = error;
            if (error < best) {
                second = best;
                best = error;
                match = candidate;
            } else {
                second = min(second, error);
            }
        }
    }
    if (best > 0.035 || second-best < 0.012 || stationary-best < 0.015) return pixel;
    float previousAlpha = chromaAlpha(previousVideo.read(uint2(match)).rgb, key);
    return previousAlpha > 0.0 && previousAlpha < 1.0 ? match : pixel;
}

struct CleanPlateGuidance {
    uint matched;
    float greenScale;
};

float greenDominance(float3 color) {
    return color.g - max(color.r, color.b);
}

// Use agreeing reference pixels on several sides to estimate small, uniform lighting changes.
kernel void verifyCleanPlate(texture2d<float, access::read> video [[texture(0)]],
    texture2d<float, access::read> plate [[texture(1)]], device CleanPlateGuidance& guidance [[buffer(0)]]) {
    uint2 size = uint2(video.get_width(), video.get_height());
    uint checked = 0, agreeing = 0, supportedSides = 0;
    float ratioSum = 0.0, ratioSquareSum = 0.0;
    for (uint side = 0; side < 4; ++side) {
        uint sideMatches = 0;
        for (uint i = 0; i < 8; ++i) {
            float along = (float(i) + 0.5) / 8.0;
            float across = side % 2 == 0 ? 0.08 : 0.92;
            float2 uv = side < 2 ? float2(along, across) : float2(across, along);
            uint2 point = min(uint2(uv * float2(size)), size - 1);
            float4 reference = plate.read(point);
            float4 current = video.read(point);
            float referenceGreen = greenDominance(reference.rgb);
            float currentGreen = greenDominance(current.rgb);
            if (reference.a == 0 || current.a == 0 || referenceGreen < 0.16 || currentGreen < 0.12) continue;
            ++checked;
            if (rgbDistance(current.rgb, reference.rgb) > 0.045) continue;
            ++sideMatches;
            float ratio = currentGreen / referenceGreen;
            ratioSum += ratio;
            ratioSquareSum += ratio * ratio;
        }
        agreeing += sideMatches;
        supportedSides += sideMatches >= 2 ? 1 : 0;
    }
    guidance.matched = agreeing >= 8 && agreeing * 5 >= checked * 4 ? 1 : 0;
    guidance.greenScale = 1.0;
    if (guidance.matched && supportedSides >= 3) {
        float mean = ratioSum / float(agreeing);
        float variance = max(0.0, ratioSquareSum / float(agreeing) - mean * mean);
        // Fade out the correction when samples disagree, for example under a local shadow.
        float confidence = 1.0 - smoothstep(0.0001, 0.000625, variance);
        guidance.greenScale = mix(1.0, clamp(mean, 0.94, 1.06), confidence);
    }
}

kernel void buildMatte(texture2d<float,access::read> video [[texture(0)]],
    texture2d<float,access::write> matte [[texture(1)]],
    texture2d<float,access::read> previousVideo [[texture(2)]],
    texture2d<float,access::read> previousMatte [[texture(3)]],
    texture2d<float,access::write> trimap [[texture(4)]],
    texture2d<float,access::read> depth [[texture(5)]], texture2d<uint,access::read> confidence [[texture(6)]],
    texture2d<float,access::read> personMask [[texture(7)]],
    texture2d<float,access::read> cleanPlate [[texture(8)]],
    texture2d<float,access::write> unguidedMatte [[texture(9)]],
    constant float4& key [[buffer(0)]], constant float4& temporal [[buffer(1)]],
    constant VideoParameters& videoParams [[buffer(2)]], constant uint& guidance [[buffer(3)]],
    device const CleanPlateGuidance& plateGuidance [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= matte.get_width() || gid.y >= matte.get_height()) return;
    float4 color=video.read(gid);
    float base = color.a > 0.0 ? (key.x > 0.5 ? chromaAlpha(color.rgb, key) : 1.0) : 0.0;
    bool boundary = base > 0.0 && base < 1.0;
    if (key.w > 0.5) trimap.write(float4(boundary ? 0.5 : base), gid);
    float alpha = base;
    if (boundary && temporal.w > 1.5) {
        // Drawing the same captured frame again must not advance the filter.
        alpha = previousMatte.read(gid).r;
    } else if (boundary) {
        constexpr int2 offsets[] = {int2(-1,0), int2(1,0), int2(0,-1), int2(0,1)};
        int2 last = int2(video.get_width(), video.get_height()) - 1;
        uint2 imageSize = uint2(video.get_width(), video.get_height());
        // Lens comparison deliberately splits input geometry and bypasses depth guidance.
        float centerDepth = (guidance & 1) && videoParams.matrix.w != 1
            ? reliableDepth(gid, imageSize, videoParams, depth, confidence) : 0.0;
        int person = (guidance & 2) ? confidentPersonClass(gid, imageSize, videoParams, personMask) : -1;
        float sum = 0.0, total = 0.0, guidedSum = 0.0, guidedTotal = 0.0;
        bool foundReliableNeighbor = false;
        for (uint i = 0; i < 4; ++i) {
            int2 point = int2(gid) + offsets[i];
            if (any(point < 0) || any(point > last)) continue;
            float4 neighbor = video.read(uint2(point));
            float candidate = chromaAlpha(neighbor.rgb, key);
            if (neighbor.a <= 0.0 || candidate <= 0.0 || candidate >= 1.0) continue;
            float3 difference = abs(neighbor.rgb - color.rgb);
            float colorDistance = max(difference.r, max(difference.g, difference.b));
            float weight = (1.0 - smoothstep(0.03, 0.10, colorDistance))
                         * (1.0 - smoothstep(0.10, 0.30, abs(candidate - base)));
            if (person >= 0 && weight > 0.0) {
                int neighborPerson = confidentPersonClass(uint2(point), imageSize, videoParams, personMask);
                if (neighborPerson >= 0 && neighborPerson != person) weight = 0.0;
            }
            sum += candidate * weight;
            total += weight;
            if (centerDepth > 0.0 && weight > 0.0) {
                float neighborDepth = reliableDepth(uint2(point), imageSize, videoParams, depth, confidence);
                if (neighborDepth > 0.0) {
                    foundReliableNeighbor = true;
                    float tolerance = max(0.03, centerDepth*0.02);
                    float guidedWeight = weight * (1.0-smoothstep(tolerance, 2.0*tolerance, abs(centerDepth-neighborDepth)));
                    guidedSum += candidate * guidedWeight;
                    guidedTotal += guidedWeight;
                }
            }
        }
        if (foundReliableNeighbor) {
            sum = guidedSum;
            total = guidedTotal;
        }
        // Keep a dominant contribution from the current pixel, including fine fractional alpha.
        alpha = mix(base, (base + sum) / (1.0 + total), 0.35);
    }
    if (boundary && temporal.w > 0.5 && temporal.w <= 1.5 && alpha > 0.05 && alpha < 0.95) {
        float4 stationary = previousVideo.read(gid);
        int2 match = int2(gid);
        // Preserve the original inexpensive filter for stable pixels.
        if (stationary.a <= 0.0 || rgbDistance(color.rgb, stationary.rgb) > 0.04) {
            match = previousMattePosition(int2(gid), video, previousVideo, key);
        }
        float4 previous = previousVideo.read(uint2(match));
        float previousBase = chromaAlpha(previous.rgb, key);
        float3 difference=abs(color.rgb-previous.rgb);
        float change=max(difference.r,max(difference.g,difference.b));
        float prior=previousMatte.read(uint2(match)).r;
        float confidence=(1-smoothstep(0.04,temporal.y,change))*(1-smoothstep(0.1,temporal.z,abs(alpha-prior)));
        if (previous.a > 0.0 && previousBase > 0.0 && previousBase < 1.0 && prior > 0.0 && prior < 1.0) {
            float motionScale = all(match == int2(gid)) ? 1.0 : 0.65;
            alpha=mix(alpha,prior,clamp(temporal.x,0.0,0.8)*confidence*motionScale);
        }
    }
    if (guidance & 4) unguidedMatte.write(float4(alpha), gid);
    if (boundary && plateGuidance.matched != 0) {
        float4 reference = cleanPlate.read(gid);
        float green = greenDominance(reference.rgb);
        if (reference.a > 0.0 && green >= 0.16) {
            float observedGreen = greenDominance(color.rgb);
            float estimate = saturate(1.0 - observedGreen / (green * plateGuidance.greenScale));
            float confidence = 1.0 - smoothstep(0.25, 0.45, rgbDistance(color.rgb, reference.rgb));
            alpha = mix(alpha, estimate, 0.35 * confidence);
        }
    }
    matte.write(float4(alpha),gid);
}
struct SceneVertex { float4 position; float4 normal; float4 uv; float4 tangent; float4 color; };
struct SceneParameters { float4x4 viewProjection; float4x4 lightProjection; float4 camera; uint lightCount; uint shadowLightIndex; };
struct SceneLight {
    float4 positionAndKind;
    float4 directionAndRange;
    float4 radiance;
    float4 coneCosines;
};
struct TextureTransform { float4 linear; float4 offsetAndUVSet; };
struct TextureTransforms {
    TextureTransform base;
    TextureTransform metallicRoughness;
    TextureTransform normal;
    TextureTransform emissive;
    TextureTransform occlusion;
};
struct MaterialParameters {
    float4 baseColor;
    float4 factors;
    float4 normalMap;
    float4 alpha;
    float4 emission;
    TextureTransforms transforms;
    float occlusionStrength;
    uint unlit;
};
struct MeshOutput { float4 position [[position]]; float3 world; float3 normal; float4 shadow; float4 uv; float4 tangent; float4 color; };
vertex MeshOutput studioMeshVertex(uint id [[vertex_id]], device const SceneVertex* vertices [[buffer(0)]], constant SceneParameters& u [[buffer(1)]]) {
    MeshOutput v;
    v.position=u.viewProjection*vertices[id].position;
    v.world=vertices[id].position.xyz;
    v.normal=vertices[id].normal.xyz;
    v.shadow=u.lightProjection*vertices[id].position;
    v.uv=vertices[id].uv;
    v.tangent=vertices[id].tangent;
    v.color=vertices[id].color;
    return v;
}
vertex float4 studioShadowClearVertex(uint id [[vertex_id]]) {
    constexpr float2 positions[] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
    return float4(positions[id], 1.0, 1.0);
}
struct ShadowOutput { float4 position [[position]]; float4 uv; float4 color; };
vertex ShadowOutput studioShadowVertex(uint id [[vertex_id]], device const SceneVertex* vertices [[buffer(0)]], constant float4x4& projection [[buffer(1)]]) {
    return {projection*vertices[id].position, vertices[id].uv, vertices[id].color};
}

float2 selectUV(float4 uv, constant TextureTransform& t) {
    return t.offsetAndUVSet.z == 1.0 ? uv.zw : uv.xy;
}
float2 transformUV(float2 uv, constant TextureTransform& t) {
    return float2(dot(t.linear.xy, uv), dot(t.linear.zw, uv)) + t.offsetAndUVSet.xy;
}
float2 materialUV(float4 uv, constant TextureTransform& t) {
    return transformUV(selectUV(uv, t), t);
}
float4 studioBaseColor(float4 uv, float4 vertexColor, constant MaterialParameters& m, texture2d<float> baseTexture, sampler baseSampler) {
    return vertexColor * m.baseColor * (m.factors.z > 0.5 ? baseTexture.sample(baseSampler, materialUV(uv, m.transforms.base)) : float4(1));
}
fragment void studioShadowMask(ShadowOutput in [[stage_in]], constant MaterialParameters& m [[buffer(1)]],
    texture2d<float> baseTexture [[texture(1)]], sampler baseSampler [[sampler(1)]]) {
    if (m.alpha.x == 1.0 && studioBaseColor(in.uv, in.color, m, baseTexture, baseSampler).a < m.alpha.y) discard_fragment();
}
// Dominant axis in the light-to-receiver direction; matches the CPU face order.
uint pointShadowFace(float3 direction) {
    float3 magnitude = abs(direction);
    if (magnitude.x >= magnitude.y && magnitude.x >= magnitude.z) return direction.x >= 0 ? 0 : 1;
    if (magnitude.y >= magnitude.z) return direction.y >= 0 ? 2 : 3;
    return direction.z >= 0 ? 4 : 5;
}
fragment float4 studioPBR(MeshOutput in [[stage_in]], bool front [[front_facing]], constant SceneParameters& u [[buffer(0)]],
    constant MaterialParameters& m [[buffer(1)]], constant SceneLight* lights [[buffer(2)]],
    constant float4x4* localShadowMatrices [[buffer(3)]], depth2d<float> shadow [[texture(0)]],
    texture2d<float> baseTexture [[texture(1)]], texture2d<float> mrTexture [[texture(2)]], texture2d<float> normalTexture [[texture(3)]],
    texture2d<float> emissiveTexture [[texture(4)]], texture2d<float> occlusionTexture [[texture(5)]],
    depth2d_array<float> localShadows [[texture(6)]],
    sampler baseSampler [[sampler(1)]], sampler mrSampler [[sampler(2)]], sampler normalSampler [[sampler(3)]],
    sampler emissiveSampler [[sampler(4)]], sampler occlusionSampler [[sampler(5)]]) {
    float4 base = studioBaseColor(in.uv, in.color, m, baseTexture, baseSampler);
    float alpha = m.alpha.x == 2.0 ? base.a : 1.0;
    if (m.unlit != 0) {
        if (m.alpha.x == 1.0 && base.a < m.alpha.y) discard_fragment();
        return float4(base.rgb, alpha);
    }
    constexpr sampler comparison(filter::linear,compare_func::less_equal,address::clamp_to_edge);
    float3 N=normalize(in.normal), V=normalize(u.camera.xyz-in.world);
    if (m.normalMap.x > 0.5) {
        float2 normalUV = selectUV(in.uv, m.transforms.normal);
        float3 tangent = in.tangent.xyz;
        float sign = in.tangent.w;
        if (abs(sign) < 0.5) {
            float3 dx = dfdx(in.world), dy = dfdy(in.world);
            float2 u = dfdx(normalUV), v = dfdy(normalUV);
            float det = u.x*v.y-u.y*v.x;
            if (abs(det) > 1e-12) {
                tangent = (dx*v.y-dy*u.y)/det;
                float3 bitangent = (dy*u.x-dx*v.x)/det;
                sign = dot(cross(N,tangent),bitangent) < 0 ? -1.0 : 1.0;
            }
        }
        tangent -= N*dot(N,tangent);
        if (abs(sign) >= 0.5 && dot(tangent,tangent) > 1e-12) {
            float3 T = normalize(tangent), B = cross(N,T)*sign;
            float3 map = normalTexture.sample(normalSampler, transformUV(normalUV, m.transforms.normal)).rgb*2.0-1.0;
            map.xy *= m.normalMap.y;
            float3 mapped = T*map.x+B*map.y+N*map.z;
            if (dot(mapped,mapped) > 1e-12) N = normalize(mapped);
        }
    }
    if (!front) N = -N;
    if (m.alpha.x == 1.0 && base.a < m.alpha.y) discard_fragment();
    float nv=max(dot(N,V),0.001);
    float3 baseColor = base.rgb;
    float2 mr = m.factors.w > 0.5 ? mrTexture.sample(mrSampler, materialUV(in.uv, m.transforms.metallicRoughness)).bg : float2(1.0);
    float rough=clamp(m.factors.y*mr.y,0.045,1.0), metal=clamp(m.factors.x*mr.x,0.0,1.0);
    float a2=pow(rough,4.0);
    float k=pow(rough+1,2.0)/8;
    float3 F0=mix(float3(0.04),baseColor,metal);
    float3 direct = float3(0);
    for (uint i = 0; i < u.lightCount; ++i) {
        constant SceneLight& light = lights[i];
        float kind = light.positionAndKind.w;
        float3 L = -light.directionAndRange.xyz;
        float attenuation = 1.0;
        if (kind != 0.0) {
            float3 delta = light.positionAndKind.xyz - in.world;
            float distanceSquared = dot(delta, delta);
            if (distanceSquared <= 0.0) continue;
            L = delta * rsqrt(distanceSquared);
            attenuation = 1.0 / max(distanceSquared, 1e-6);
            float range = light.directionAndRange.w;
            if (range > 0.0) {
                float distance = sqrt(distanceSquared);
                if (distance >= range) continue;
                float ratio = distance / range;
                attenuation *= 1.0 - (ratio * ratio) * (ratio * ratio);
            }
            if (kind == 2.0) {
                float cosine = dot(-L, light.directionAndRange.xyz);
                float cone = saturate((cosine - light.coneCosines.y) /
                    max(light.coneCosines.x - light.coneCosines.y, 1e-6));
                attenuation *= cone * cone;
            }
        }
        float nl = dot(N,L);
        if (nl <= 0.0 || attenuation <= 0.0) continue;
        float3 halfVector = L + V;
        float3 H = halfVector * rsqrt(max(dot(halfVector, halfVector), 1e-12));
        float nh=max(dot(N,H),0.0), vh=max(dot(V,H),0.0);
        float denominator=nh*nh*(a2-1)+1;
        float D=a2/(M_PI_F*denominator*denominator+0.0001);
        float G=(nv/(nv*(1-k)+k))*(nl/(nl*(1-k)+k));
        float3 F=F0+(1-F0)*pow(1-vh,5.0);
        float3 specular=D*G*F/(4*nv*max(nl,0.001)+0.0001);
        float3 diffuse=(1-F)*(1-metal)*baseColor/M_PI_F;
        float visibility = 1.0;
        if (i == u.shadowLightIndex) {
            float3 coord=in.shadow.xyz/in.shadow.w;
            float2 uv=coord.xy*float2(0.5,-0.5)+0.5;
            if (all(uv >= 0.0) && all(uv <= 1.0) && coord.z >= 0 && coord.z <= 1)
                visibility=shadow.sample_compare(comparison,uv,coord.z-max(0.0005,0.002*(1-nl)));
        }
        if (light.coneCosines.z > 0.0) {
            uint slice = uint(light.coneCosines.z) - 1;
            if (kind == 1.0) slice += pointShadowFace(-L);
            float4 clip = localShadowMatrices[slice] * float4(in.world, 1);
            if (clip.w > 0.0) {
                float3 coord = clip.xyz / clip.w;
                float2 uv = coord.xy * float2(0.5, -0.5) + 0.5;
                if (all(uv >= -1e-5) && all(uv <= 1.00001) && coord.z >= 0.0 && coord.z <= 1.0)
                    visibility = localShadows.sample_compare(comparison, uv, slice, coord.z);
            }
        }
        direct += (diffuse+specular)*light.radiance.rgb*nl*visibility*attenuation;
    }
    float ao = m.occlusionStrength > 0.0
        ? mix(1.0, occlusionTexture.sample(occlusionSampler, materialUV(in.uv, m.transforms.occlusion)).r, m.occlusionStrength) : 1.0;
    float3 emission = m.emission.rgb;
    if (m.emission.w > 0.5) emission *= emissiveTexture.sample(emissiveSampler, materialUV(in.uv, m.transforms.emissive)).rgb;
    float3 color = direct + baseColor*(0.035*ao) + emission;
    return float4(color, alpha);
}
struct QuadOutput { float4 position [[position]]; float2 uv; };
vertex QuadOutput studioQuad(uint id [[vertex_id]]) {
    constexpr float2 p[]={float2(-1,-1),float2(3,-1),float2(-1,3)};
    return {float4(p[id],0,1),p[id]*float2(0.5,-0.5)+0.5};
}
fragment float4 studioComposite(QuadOutput in [[stage_in]], texture2d<float> scene [[texture(0)]],
    texture2d<float> video [[texture(1)]], texture2d<float> matte [[texture(2)]],
    texture2d<float,access::read> depth [[texture(3)]], texture2d<uint,access::read> confidence [[texture(4)]],
    texture3d<float> lut [[texture(5)]], texture2d<float> trimap [[texture(6)]], constant float4& options [[buffer(0)]],
    constant float4& depthParameters [[buffer(1)]], constant float4& lutMin [[buffer(2)]],
    constant float4& lutMax [[buffer(3)]], depth2d<float> sceneDepth [[texture(7)]],
    texture2d<float,access::read> liveDepth [[texture(8)]], texture2d<uint,access::read> liveConfidence [[texture(9)]],
    texture2d<float> cleanPlate [[texture(10)]], texture2d<float> backdrop [[texture(11)]],
    array<texture2d<float>, 4> titles [[texture(12)]], constant VideoParameters& videoParams [[buffer(4)]],
    constant float2& projectionDepth [[buffer(5)]], device atomic_uint* occlusionFlags [[buffer(6)]],
    constant float2& graphics [[buffer(7)]], constant float4* titleLayouts [[buffer(8)]]) {
    constexpr sampler s(filter::linear,address::clamp_to_edge);
    float2 sampleUV = in.uv;
    float mode = options.x;
    if (mode == 11) {
        // Each quadrant shows the full extent of the same normalized frame.
        bool right = sampleUV.x >= 0.5;
        bool bottom = sampleUV.y >= 0.5;
        sampleUV = fract(sampleUV * 2.0);
        if (right && !bottom) {
            if (options.w < 0.5) return float4(0.015, 0.015, 0.015, 1);
            float4 reference = cleanPlate.sample(s, sampleUV);
            return float4(clamp(reference.rgb, 0.0, 1.0) * reference.a, 1);
        }
        mode = bottom ? (right ? 0 : 3) : 2;
    }
    if (mode == 4 || mode == 5) {
        if (options.w < 0.5) return float4(0.015,0.015,0.015,1);
        float2 uv=sampleUV;
        float rawAspect=float(depth.get_width())/float(depth.get_height());
        float targetAspect=depthParameters.y;
        if (rawAspect > targetAspect) uv.y=(uv.y-0.5)*(rawAspect/targetAspect)+0.5;
        else uv.x=(uv.x-0.5)*(targetAspect/rawAspect)+0.5;
        if (any(uv < 0.0) || any(uv > 1.0)) return float4(0,0,0,1);
        uint2 point=min(uint2(uv*float2(depth.get_width(),depth.get_height())),uint2(depth.get_width()-1,depth.get_height()-1));
        uint c=confidence.read(point).r;
        if (mode == 5) return float4(c == 2 ? float3(0,1,0) : c == 1 ? float3(1,0.65,0) : float3(1,0,0),1);
        float meters=depth.read(point).r;
        if (!isfinite(meters) || meters <= 0 || c == 0) return float4(0,0,0,1);
        float t=clamp(meters/depthParameters.x,0.0,1.0);
        float3 color=float3(1-t,0.25+0.5*(1-abs(2*t-1)),t);
        return float4(color*(c == 2 ? 1.0 : 0.5),1);
    }
    if (options.y > 0.5) return float4(0.025,0.008,0.012,1);
    float4 cg = scene.sample(s, sampleUV);
    float3 background = cg.rgb;
    if (graphics.y > 0.0) {
        float aspect = float(backdrop.get_width()) / float(backdrop.get_height());
        float ratio = aspect / depthParameters.y;
        float2 uv = 0.5 + (sampleUV - 0.5) * min(float2(1.0), float2(1.0 / ratio, ratio));
        float4 photo = backdrop.sample(s, uv) * graphics.y;
        float3 backing = photo.rgb + float3(0.015, 0.02, 0.04) * (1.0 - photo.a);
        background += backing * (1.0 - cg.a);
    }
    float3 foreground=video.sample(s,sampleUV).rgb;
    float alpha=matte.sample(s,sampleUV).r;
    if (mode == 1) return float4(clamp(background,0.0,1.0),1);
    if (mode == 2) return float4(clamp(foreground,0.0,1.0),1);
    if (mode == 3) return float4(float3(alpha),1);
    if (mode == 9) {
        constexpr sampler nearest(filter::nearest,address::clamp_to_edge);
        return float4(float3(trimap.sample(nearest,sampleUV).r),1);
    }
    if (mode == 10) {
        if (sampleUV.x < 0.5) return float4(clamp(foreground, 0.0, 1.0), 1);
        if (options.w < 0.5) return float4(0.015, 0.015, 0.015, 1);
        float4 reference = cleanPlate.sample(s, sampleUV);
        return float4(clamp(reference.rgb, 0.0, 1.0) * reference.a, 1);
    }
    if (mode == 6 || mode == 7) {
        float valid = video.sample(s,sampleUV).a;
        return float4(clamp(foreground,0.0,1.0)*valid,1);
    }
    // The matte shapes where despill acts. Despill changes foreground RGB only.
    float spillWeight = (1.0 - alpha) * options.z;
    foreground.g = mix(foreground.g, min(foreground.g, max(foreground.r, foreground.b)), spillWeight);
    if (depthParameters.w > 0.5 && alpha > 0.0) {
        constexpr sampler nearest(filter::nearest,address::clamp_to_edge);
        float z = sceneDepth.sample(nearest,sampleUV);
        if (z >= 0.0 && z < 1.0) {
            // Invert the projection depth to positive axial distance in meters.
            float cgMeters = projectionDepth.y / (z + projectionDepth.x);
            uint2 imageSize = uint2(video.get_width(), video.get_height());
            uint2 pixel = min(uint2(sampleUV*float2(imageSize)), imageSize-1);
            bool lowConfidence = false;
            float liveMeters = reliableDepth(pixel, imageSize, videoParams, liveDepth, liveConfidence, lowConfidence);
            // Preserve the keyed composite where the depth order is uncertain.
            bool applied = liveMeters > 0.0 && isfinite(cgMeters) && cgMeters > 0.0 &&
                liveMeters-cgMeters > max(0.03, liveMeters*0.02);
            if (applied) alpha = 0.0;
            // The recorder crops odd dimensions; ignore pixels outside the saved area.
            if (depthParameters.w > 1.5 && all(pixel < (imageSize & ~1u))) {
                uint flag = applied ? 1u : lowConfidence ? 4u : liveMeters <= 0.0 ? 2u : 0u;
                if (flag && !(atomic_load_explicit(occlusionFlags, memory_order_relaxed) & flag)) {
                    atomic_fetch_or_explicit(occlusionFlags, flag, memory_order_relaxed);
                }
            }
        }
    }
    // Linear Rec.709/sRGB primaries; the sRGB render target performs the output transfer once.
    float3 composite = foreground*alpha+background*(1-alpha);
    if (depthParameters.z > 0.5) {
        float side = float(lut.get_width());
        float3 coordinate = clamp((composite-lutMin.xyz)/(lutMax.xyz-lutMin.xyz),0.0,1.0);
        composite = lut.sample(s,(coordinate*(side-1.0)+0.5)/side).rgb;
    }
    for (uint index = 0; index < uint(graphics.x); ++index) {
        float4 layout = titleLayouts[index];
        float aspect = float(titles[index].get_width()) / float(titles[index].get_height());
        float ratio = aspect / depthParameters.y;
        float2 extent = min(float2(1.0), float2(ratio, 1.0 / ratio)) * layout.z;
        float2 uv = (sampleUV - layout.xy) / extent + 0.5;
        if (all(uv >= 0.0) && all(uv <= 1.0)) {
            float4 graphic = titles[index].sample(s, uv) * layout.w;
            composite = graphic.rgb + composite * (1.0 - graphic.a);
        }
    }
    return float4(clamp(composite,0.0,1.0),1);
}

// A thread writes one 2×2 block to video-range, MSB-aligned 10-bit 4:2:0.
kernel void packCompositeMain10(texture2d<float, access::read> linearRGB [[texture(0)]],
    texture2d<float, access::write> luma [[texture(1)]],
    texture2d<float, access::write> chroma [[texture(2)]], uint2 block [[thread_position_in_grid]]) {
    if (block.x >= chroma.get_width() || block.y >= chroma.get_height()) return;
    constexpr float3 weights = float3(0.2126, 0.7152, 0.0722);
    constexpr float pack = 64.0 / 65535.0;
    float2 uv = float2(0);
    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 pixel = block * 2 + uint2(x, y);
            float3 rgb = clamp(linearRGB.read(pixel).rgb, 0.0, 1.0);
            rgb = select(4.5 * rgb, 1.099 * pow(rgb, float3(0.45)) - 0.099, rgb >= 0.018);
            float Y = dot(rgb, weights);
            luma.write(float4(round(64.0 + 876.0 * Y) * pack), pixel);
            uv += float2((rgb.b - Y) / 1.8556, (rgb.r - Y) / 1.5748);
        }
    }
    chroma.write(float4(round(512.0 + 224.0 * uv) * pack, 0, 1), block);
}
