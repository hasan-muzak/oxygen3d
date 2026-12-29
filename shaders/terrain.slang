// Draws the ground in its own colours; there is no light yet.
#include "terrain_vertex.slang"

ConstantBuffer<Frame>     frame;
StructuredBuffer<Patch>   patches;
Texture2DArray<float4>    heights;
Texture2DArray<float4>    albedos;
SamplerState              linear_clamp;
#if LAYERS
#include "material.slang"
ConstantBuffer<Ground_Layers> ground;
Texture2DArray<float4>    normals;
Texture2DArray<float4>    weights_low;
Texture2DArray<float4>    weights_high;
Texture2DArray<float4>    layer_colors;
SamplerState              tiling;
#endif

struct Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;  // relative to the camera
    float2 uv       : TEXCOORD1;
    nointerpolation uint slot : TEXCOORD2;
    nointerpolation int  parent : TEXCOORD3;
    float  morph    : TEXCOORD4;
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
    return o;
}

#if LAYERS
// Textures of the strongest layers. One side of the ground and one size of the
// texture are picked by chance for every pixel; the temporal filter mixes them.
// The result is relative to the mean of the layers.
float3 ground_detail(Weights w, float3 world, float3 n, float3 dx, float3 dy, float noise) {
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

    float4 colors[3];
    float3 high = -1;
    for (int k = 0; k < 3; k++) {
        colors[k] = 0;
        // A weak layer would lose against the height of the others anyway.
        if (share[k] * 1.5 + 1 < share.x * 1.5 - 0.25 || share[k] < 0.12) continue;
        Layer  l = ground.layers[best[k]];
        float  scale = l.average.w * shrink;
        float2 uv = float2(l.offset[axes.x], l.offset[axes.y]) * shrink + float2(p[axes.x], p[axes.y]) * scale;
        float2 gx = float2(px[axes.x], px[axes.y]) * scale, gy = float2(py[axes.x], py[axes.y]) * scale;
        uv.y = -uv.y; gx.y = -gx.y; gy.y = -gy.y; // pictures start at the top
        colors[k] = layer_colors.SampleGrad(tiling, float3(uv, best[k]), gx, gy);
        high[k] = share[k] * 1.5 + colors[k].a;
    }
    // Stones stick out of the grass instead of fading into it.
    float3 blend = max(high - (max(high.x, max(high.y, high.z)) - 0.25), 0);
    blend /= blend.x + blend.y + blend.z;

    float3 color = 0;
    for (int j = 0; j < 3; j++) color += colors[j].rgb * colors[j].rgb * blend[j];
    return color;
}
#endif

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    float3 uvw = float3(i.uv, i.slot);
    float3 a = albedos.Sample(linear_clamp, uvw).rgb;
#if LAYERS
    float3 packed = normals.Sample(linear_clamp, uvw).xyz;
#endif
    if (i.morph > 0 && i.parent >= 0) {
        // Fade to the parent's surface, or tiles of different detail meet in a line.
        float2 along = (i.uv * TEXELS - 0.5) / (TEXELS - 1);
        along = 0.5 * (along + float2(i.parent & 1, (i.parent >> 1) & 1));
        float3 above = float3((along * (TEXELS - 1) + 0.5) / TEXELS, i.parent >> 2);
        a = lerp(a, albedos.SampleLevel(linear_clamp, above, 0).rgb, i.morph);
#if LAYERS
        packed = lerp(packed, normals.SampleLevel(linear_clamp, above, 0).xyz, i.morph);
#endif
    }
    float3 albedo = a * a;
#if LAYERS
    Weights w;
    w.low = weights_low.Sample(linear_clamp, uvw);
    w.high = weights_high.Sample(linear_clamp, uvw);
    // The tiles know the light and dark of the land, the textures the rest.
    float3 land = albedo / max(average_color(ground.layers, w), 1e-3);
    albedo = land * ground_detail(w, i.world, normalize(packed * 2 - 1), ddx(i.world), ddy(i.world), pixel_noise(i.position.xy, frame.size.z));
#endif
    return float4(albedo * SURFACE_BRIGHTNESS, 1);
}
