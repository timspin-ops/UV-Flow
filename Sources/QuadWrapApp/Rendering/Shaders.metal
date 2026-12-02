#include <metal_stdlib>
using namespace metal;

struct FrameUniforms {
    float4x4 mvp;
    float4x4 modelView;
    float3 lightDir;
    float time;
    uint flags; // bit0: heatmap, bit1: wireframe, bit2: texture, bit3: validationMode
    float morphProgress; // 0.0 = 3D wrapped, 1.0 = flat UV unwrapped
    float flatScale;
    float _pad2;
};

struct MeshVertexIn {
    float3 position      [[attribute(0)]];
    float3 normal        [[attribute(1)]];
    float2 uv            [[attribute(2)]];
    float3 barycentric   [[attribute(3)]];
    float  distortionCls [[attribute(4)]]; // 0=Good, 1=Moderate, 2=Severe, 3=Compressed
    float  stretchMetric [[attribute(5)]];
    float3 flatPosition  [[attribute(6)]]; // Target unwrapped 2D/2.5D position
    float3 flatNormal    [[attribute(7)]];
    float2 triIslandID   [[attribute(8)]]; // x = triIndex + 1, y = islandID + 1
};

struct MeshVertexOut {
    float4 position      [[position]];
    float3 viewNormal;
    float2 uv;
    float3 barycentric;
    float  distortionCls;
    float  stretchMetric;
    float2 triIslandID;
};

struct SeamVertexIn {
    float3 position [[attribute(0)]];
    float4 color    [[attribute(1)]];
};

struct SeamVertexOut {
    float4 position [[position]];
    float4 color;
};

inline float3 evaluateMorphedPosition(float3 pos3D, float3 flatPos, float3 norm3D, float morphT) {
    float t = clamp(morphT, 0.0f, 1.0f);
    float eased = t * t * (3.0f - 2.0f * t);
    // Subtle outward peel lift mid-animation to reduce island self-intersection
    float peelArc = sin(eased * 3.14159265f) * 0.12f;
    return mix(pos3D, flatPos, eased) + norm3D * peelArc;
}

vertex MeshVertexOut meshVertex(
    MeshVertexIn in [[stage_in]],
    constant FrameUniforms& u [[buffer(1)]]
) {
    MeshVertexOut out;
    float t = clamp(u.morphProgress, 0.0f, 1.0f);
    float eased = t * t * (3.0f - 2.0f * t);
    float3 morphedPos = evaluateMorphedPosition(in.position, in.flatPosition, in.normal, t);
    float3 morphedNorm = normalize(mix(in.normal, in.flatNormal, eased));
    out.position = u.mvp * float4(morphedPos, 1.0);
    out.viewNormal = normalize((u.modelView * float4(morphedNorm, 0.0)).xyz);
    out.uv = in.uv;
    out.barycentric = in.barycentric;
    out.distortionCls = in.distortionCls;
    out.stretchMetric = in.stretchMetric;
    out.triIslandID = in.triIslandID;
    return out;
}

/// Phase 2 GPU UV-ID Hit Buffer fragment shader (outputs exact UV, triIndex+1, islandID+1 at any morphT).
fragment float4 uvIdFragment(MeshVertexOut in [[stage_in]]) {
    return float4(in.uv.x, in.uv.y, in.triIslandID.x, in.triIslandID.y);
}

inline float3 heatmapColor(float cls) {
    if (cls < 0.5) {
        return float3(0.18, 0.80, 0.44); // Green: Good
    } else if (cls < 1.5) {
        return float3(0.95, 0.77, 0.06); // Yellow: Moderate Stretch
    } else if (cls < 2.5) {
        return float3(0.91, 0.30, 0.24); // Red: Severe Stretch
    } else {
        return float3(0.20, 0.60, 0.86); // Blue: Compression
    }
}

fragment float4 meshFragment(
    MeshVertexOut in [[stage_in]],
    constant FrameUniforms& u [[buffer(1)]],
    texture2d<float> paintedTex [[texture(0)]],
    sampler texSampler [[sampler(0)]]
) {
    bool showHeatmap = (u.flags & 1u) != 0u;
    bool showWire = (u.flags & 2u) != 0u;
    bool showTex = (u.flags & 4u) != 0u;
    bool validationMode = (u.flags & 8u) != 0u;

    // Two-tone studio clay / matcap lighting tailored for A10 TBDR
    float3 n = normalize(in.viewNormal);
    float ndotl = saturate(dot(n, normalize(u.lightDir)));
    float rim = pow(1.0 - saturate(abs(n.z)), 2.2) * 0.22;
    float light = 0.28 + ndotl * 0.66 + rim;

    float3 baseColor = float3(0.76, 0.78, 0.82);

    if (showTex) {
        float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
        float4 texSample = paintedTex.sample(texSampler, uv);
        baseColor = mix(float3(0.85), texSample.rgb, texSample.a);
    }

    if (showHeatmap) {
        float3 hCol = heatmapColor(in.distortionCls);
        baseColor = showTex ? mix(baseColor, hCol, 0.55) : mix(float3(0.22), hCol, 0.82);
    }

    float3 lit = baseColor * light;

    if (validationMode && in.stretchMetric > 0.15) {
        float pulse = 0.5 + 0.5 * sin(u.time * 5.0);
        lit = mix(lit, float3(0.95, 0.18, 0.15), 0.45 * pulse);
    }

    if (showWire) {
        float3 d = fwidth(in.barycentric);
        float3 a3 = smoothstep(float3(0.0), d * 1.25, in.barycentric);
        float edgeFactor = min(min(a3.x, a3.y), a3.z);
        float3 wireCol = showHeatmap ? float3(0.08, 0.09, 0.11) : float3(0.14, 0.18, 0.24);
        lit = mix(wireCol, lit, edgeFactor);
    }

    return float4(lit, 1.0);
}

vertex SeamVertexOut seamVertex(
    SeamVertexIn in [[stage_in]],
    constant FrameUniforms& u [[buffer(1)]]
) {
    SeamVertexOut out;
    float4 p = u.mvp * float4(in.position, 1.0);
    p.z -= 0.0006 * p.w; // Depth bias to prevent z-fighting on curved geometry
    out.position = p;
    out.color = in.color;
    return out;
}

fragment float4 seamFragment(SeamVertexOut in [[stage_in]]) {
    return in.color;
}

/// Phase 3 GPU Compute Brush Stamp Kernel (supports hardness, pressure/flow, erase, and procedural stencils).
struct BrushStampUniforms {
    float2 centerUV;
    float  radiusUV;
    float  hardness;
    float4 color;      // rgba
    float  opacity;
    uint   mode;       // 0=brush, 1=airbrush, 2=erase
    uint   stencil;    // 0=none, 1=dots, 2=stripes, 3=checker
    uint   _pad;
};

kernel void paintBrushKernel(
    texture2d<float, access::read_write> layerTex [[texture(0)]],
    constant BrushStampUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = layerTex.get_width();
    uint h = layerTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 uv = float2((float(gid.x) + 0.5f) / float(w), 1.0f - (float(gid.y) + 0.5f) / float(h));
    float d = length(uv - u.centerUV);
    if (d > u.radiusUV) return;

    // Optional procedural stencil mask
    if (u.stencil == 1u) {
        float2 cell = fmod(float2(gid), 32.0f) - 16.0f;
        if (dot(cell, cell) > 81.0f) return;
    } else if (u.stencil == 2u) {
        if (fmod(float(gid.x + gid.y), 28.0f) >= 13.0f) return;
    } else if (u.stencil == 3u) {
        if (((gid.x / 24u) + (gid.y / 24u)) & 1u) return;
    }

    float inner = u.radiusUV * clamp(u.hardness, 0.05f, 0.98f);
    float falloff = 1.0f - smoothstep(inner, u.radiusUV, d);
    float flow = (u.mode == 1u) ? 0.22f : 1.0f;
    float alpha = clamp(u.opacity * flow * falloff, 0.0f, 1.0f);

    float4 dst = layerTex.read(gid);
    float4 outCol;
    if (u.mode == 2u) {
        outCol = float4(dst.rgb, dst.a * (1.0f - alpha));
    } else {
        float outA = alpha + dst.a * (1.0f - alpha);
        float3 outRGB = outA > 1e-5f
            ? (u.color.rgb * alpha + dst.rgb * dst.a * (1.0f - alpha)) / outA
            : dst.rgb;
        outCol = float4(outRGB, outA);
    }
    layerTex.write(outCol, gid);
}
