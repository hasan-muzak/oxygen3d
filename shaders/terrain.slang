// Draws the ground into the G-buffer.
#include "terrain_vertex.slang"
#include "lighting_common.slang"

ConstantBuffer<Frame>     frame;
StructuredBuffer<Patch>   patches;
Texture2DArray<float4>    heights;
Texture2DArray<float4>    albedos;    // a: how much forest stands on it
Texture2DArray<float4>    normals;
SamplerState              linear_clamp;
#if LAYERS
#include "material.slang"
ConstantBuffer<Ground_Layers> ground;
Texture2DArray<float4>    weights_low;
Texture2DArray<float4>    weights_high;
Texture2DArray<float4>    layer_colors;
Texture2DArray<float4>    layer_details;
SamplerState              tiling;
#endif

struct Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;  // relative to the camera
    float2 uv       : TEXCOORD1;
    nointerpolation uint slot : TEXCOORD2;
    nointerpolation int  parent : TEXCOORD3;
    float  morph    : TEXCOORD4;
#if SIDE
    float  clip     : SV_ClipDistance;
#endif
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Patch q = patches[instance];
    Ground g = ground_vertex(frame, q, heights, vertex);
    Varyings o;
    o.position = mul(frame.view_proj, float4(g.world, 1));
    o.world = g.world;
    o.uv = (float2(g.grid) * float(TEXELS - 1) / float(QUADS) + 0.5) / float(TEXELS);
    o.slot = uint(q.info.y);
    o.parent = q.info.w;
    o.morph = g.morph;
#if SIDE
    o.clip = dot(frame.clip.xyz, g.world) + frame.clip.w;
#endif
    return o;
}

#if LAYERS
struct Detail {
    float3 color;
    float3 normal;
    float  roughness, occlusion;
};

// Textures of the strongest layers. One side of the ground and one size of the
// texture are picked by chance for every pixel; the temporal filter mixes them.
Detail ground_detail(Weights w, float3 world, float3 n, float3 dx, float3 dy, float noise) {
    float3x3 plane = float3x3(ground.east.xyz, ground.north.xyz, ground.up.xyz);
    float3 p = mul(plane, world), px = mul(plane, dx), py = mul(plane, dy), m = mul(plane, n);
    float  distance = length(world);

    float3 sides = pow(abs(m), 4);
    sides /= sides.x + sides.y + sides.z;
    float  pick = frac(noise + 0.61803);
    int    side = pick < sides.z ? 2 : pick < sides.z + sides.x ? 0 : 1;
    int3   axes = side == 2 ? int3(0, 1, 2) : side == 0 ? int3(1, 2, 0) : int3(0, 2, 1);

    // Copies four times as large take over with distance, so the ground never
    // turns into a grid of equal tiles.
    float  far = clamp(log2(max(distance, 1) / 14) * 0.5 + noise - 0.5, 0, 4);
    float  shrink = exp2(-2 * floor(far + 0.5));

    // The three strongest layers.
    int3   best = int3(-1);
    float3 share = 0;
    for (int i = 0; i < MAX_LAYERS; i++) {
        float s = layer_weight(w, i);
        if (s > share.x)      { share = float3(s, share.xy); best = int3(i, best.xy); }
        else if (s > share.y) { share = float3(share.x, s, share.y); best = int3(best.x, i, best.y); }
        else if (s > share.z) { share.z = s; best.z = i; }
    }

    float4 colors[3], details[3];
    float3 high = -1;
    for (int k = 0; k < 3; k++) {
        colors[k] = 0;
        details[k] = 0;
        // A weak layer would lose against the height of the others anyway.
        if (share[k] * 1.5 + 1 < share.x * 1.5 - 0.25 || share[k] < 0.12) continue;
        Layer  l = ground.layers[best[k]];
        float  scale = l.average.w * shrink;
        float2 uv = float2(l.offset[axes.x], l.offset[axes.y]) * shrink + float2(p[axes.x], p[axes.y]) * scale;
        float2 gx = float2(px[axes.x], px[axes.y]) * scale, gy = float2(py[axes.x], py[axes.y]) * scale;
        uv.y = -uv.y; gx.y = -gx.y; gy.y = -gy.y; // pictures start at the top
        colors[k] = layer_colors.SampleGrad(tiling, float3(uv, best[k]), gx, gy);
        details[k] = layer_details.SampleGrad(tiling, float3(uv, best[k]), gx, gy);
        details[k].xy = (details[k].xy * 2 - 1) * l.offset.w;
        high[k] = share[k] * 1.5 + colors[k].a;
    }
    // Stones stick out of the grass instead of fading into it.
    float3 blend = max(high - (max(high.x, max(high.y, high.z)) - 0.25), 0);
    blend /= blend.x + blend.y + blend.z;

    Detail o = {float3(0), float3(0), 0, 0};
    float2 bump = 0;
    for (int j = 0; j < 3; j++) {
        o.color += colors[j].rgb * colors[j].rgb * blend[j];
        bump += details[j].xy * blend[j];
        o.roughness += details[j].z * blend[j];
        o.occlusion += details[j].w * blend[j];
    }
    // The texture tilts the ground along the two axes it lies on.
    m[axes.x] += bump.x * abs(m[axes.z]);
    m[axes.y] += bump.y * abs(m[axes.z]);
    o.normal = normalize(mul(m, plane));
    return o;
}
#endif

[shader("fragment")]
GBuffer fragment_main(Varyings i) {
    float3 uvw = float3(i.uv, i.slot);
    float4 a = albedos.Sample(linear_clamp, uvw);
    float3 packed = normals.Sample(linear_clamp, uvw).xyz;
    if (i.morph > 0 && i.parent >= 0) {
        // Fade to the parent's surface, or tiles of different detail meet in a line.
        float2 along = (i.uv * TEXELS - 0.5) / (TEXELS - 1);
        along = 0.5 * (along + float2(i.parent & 1, (i.parent >> 1) & 1));
        float3 above = float3((along * (TEXELS - 1) + 0.5) / TEXELS, i.parent >> 2);
        a = lerp(a, albedos.SampleLevel(linear_clamp, above, 0), i.morph);
        packed = lerp(packed, normals.SampleLevel(linear_clamp, above, 0).xyz, i.morph);
    }
    Surface s;
    s.albedo = a.rgb * a.rgb;
    s.normal = normalize(packed * 2 - 1);
    s.roughness = 0.9;
    s.kind = SOLID;
    // Under trees little of the sky is left. Where the trees end, the ground stands for their crowns.
    s.occlusion = canopy_light(a.a * saturate(4 - length(i.world) / 375), 0);
#if LAYERS
    Weights w;
    w.low = weights_low.Sample(linear_clamp, uvw);
    w.high = weights_high.Sample(linear_clamp, uvw);
    // The tiles know the light and dark of the land, the textures the rest.
    float3 land = s.albedo / max(average_color(ground.layers, w), 1e-3);
    Detail d = ground_detail(w, i.world, s.normal, ddx(i.world) * frame.jitter.w, ddy(i.world) * frame.jitter.w, pixel_noise(i.position.xy, frame.size.z));
    s.albedo = land * d.color;
    s.normal = d.normal;
    s.roughness = d.roughness;
    s.occlusion *= d.occlusion;
#endif
    return pack_surface(s);
}
