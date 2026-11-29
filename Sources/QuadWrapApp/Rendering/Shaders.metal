#include <metal_stdlib>
using namespace metal;

struct FrameUniforms {
    float4x4 mvp;
    float4x4 modelView;
    float3 lightDir;
    float time;
    uint flags; // bit0: heatmap, bit1: wireframe, bit2: texture, bit3: validationMode
    float _pad0;
    float _pad1;
    float _pad2;
};

struct MeshVertexIn {
    float3 position      [[attribute(0)]];
    float3 normal        [[attribute(1)]];
    float2 uv            [[attribute(2)]];
    float3 barycentric   [[attribute(3)]];
    float  distortionCls [[attribute(4)]]; // 0=Good, 1=Moderate, 2=Severe, 3=Compressed
    float  stretchMetric [[attribute(5)]];
};

struct MeshVertexOut {
    float4 position      [[position]];
    float3 viewNormal;
    float2 uv;
    float3 barycentric;
    float  distortionCls;
    float  stretchMetric;
};

struct SeamVertexIn {
    float3 position [[attribute(0)]];
    float4 color    [[attribute(1)]];
};

struct SeamVertexOut {
    float4 position [[position]];
    float4 color;
};

vertex MeshVertexOut meshVertex(
    MeshVertexIn in [[stage_in]],
    constant FrameUniforms& u [[buffer(1)]]
) {
    MeshVertexOut out;
    out.position = u.mvp * float4(in.position, 1.0);
    out.viewNormal = normalize((u.modelView * float4(in.normal, 0.0)).xyz);
    out.uv = in.uv;
    out.barycentric = in.barycentric;
    out.distortionCls = in.distortionCls;
    out.stretchMetric = in.stretchMetric;
    return out;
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
