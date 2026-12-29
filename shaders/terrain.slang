#include "atmosphere_common.slang"
#include "terrain_vertex.slang"
#if SHADOWS
#include "shadow_common.slang"
#endif

ConstantBuffer<Frame>     frame;
StructuredBuffer<Patch>   patches;
#if SHADOWS
ConstantBuffer<Shadows>   shadows;
#endif
Texture2DArray<float4>    heights;
Texture2DArray<float4>    normals;
Texture2DArray<float4>    albedos;
#if SHADOWS
Texture2DArray<float>     shadow_map;
Texture2DArray<float2>    shadow_range;
#endif
SamplerState              linear_clamp;
#if ATMOSPHERE
Texture2D<float4>         transmittance;
Texture2D<float4>         multi;
#endif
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
    float3 up       : TEXCOORD1;
    float2 uv       : TEXCOORD2;
    nointerpolation uint slot : TEXCOORD3;
    nointerpolation int  parent : TEXCOORD4;
    float  morph    : TEXCOORD5;
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Patch q = patches[instance];
    Ground g = ground_vertex(frame, q, heights, vertex);
    Varyings o;
    o.position = mul(frame.view_proj, float4(g.world, 1));
    o.world = g.world;
    o.up = g.up;
    o.uv = (float2(g.grid) * float(TEXELS - 1) / float(QUADS) + 0.5) / float(TEXELS);
    o.slot = uint(q.info.y);
    o.parent = q.info.w;
    o.morph = g.morph;
    return o;
}

float ggx(float3 n, float3 v, float3 l, float roughness, float f0) {
    float3 h = normalize(v + l);
    float a = roughness * roughness, a2 = a * a;
    float nh = saturate(dot(n, h)), nl = saturate(dot(n, l)), nv = max(1e-3, dot(n, v));
    float d = a2 / (PI * pow(nh * nh * (a2 - 1) + 1, 2));
    float vis = 0.5 / max(1e-4, nl * sqrt(nv * nv * (1 - a2) + a2) + nv * sqrt(nl * nl * (1 - a2) + a2));
    float f = f0 + (1 - f0) * pow(1 - saturate(dot(v, h)), 5);
    return d * vis * f;
}

#if LAYERS
struct Detail {
    float3 color;     // relative to the mean of its layers
    float3 normal;
    float  roughness;
    float  occlusion;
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
        high[k] = share[k] * 1.5 + colors[k].a;
    }
    // Stones stick out of the grass instead of fading into it.
    float3 blend = max(high - (max(high.x, max(high.y, high.z)) - 0.25), 0);
    blend /= blend.x + blend.y + blend.z;

    Detail o = {float3(0), float3(0), 0, 0};
    float2 tilt = 0;
    for (int j = 0; j < 3; j++) {
        if (blend[j] <= 0) continue;
        Layer l = ground.layers[best[j]];
        o.color += colors[j].rgb * colors[j].rgb * blend[j];
        tilt += (details[j].xy * 2 - 1) * l.offset.w * blend[j];
        o.roughness += details[j].z * blend[j];
        o.occlusion += details[j].w * blend[j];
    }
    float3 across = plane[axes.x], along = plane[axes.y];
    o.normal = normalize(n + (across * tilt.x + along * tilt.y) * 1.1);
    return o;
}
#endif

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    float3 uvw = float3(i.uv, i.slot);
    float3 packed = normals.Sample(linear_clamp, uvw).xyz;
    float4 a = albedos.Sample(linear_clamp, uvw);
    if (i.morph > 0 && i.parent >= 0) {
        // Fade to the parent's surface, or tiles of different detail meet in a line.
        float2 along = (i.uv * TEXELS - 0.5) / (TEXELS - 1);
        along = 0.5 * (along + float2(i.parent & 1, (i.parent >> 1) & 1));
        float3 above = float3((along * (TEXELS - 1) + 0.5) / TEXELS, i.parent >> 2);
        packed = lerp(packed, normals.SampleLevel(linear_clamp, above, 0).xyz, i.morph);
        a = lerp(a, albedos.SampleLevel(linear_clamp, above, 0), i.morph);
    }
    float3 n = normalize(packed * 2 - 1);
    float  roughness = 1, occlusion = 1;
    float3 albedo = a.rgb * a.rgb;
    float water = a.a;
    float3 up = normalize(i.up);
    float3 view = -normalize(i.world);
#if LAYERS
    [branch] if (water < 0.5) {
        Weights w;
        w.low = weights_low.Sample(linear_clamp, uvw);
        w.high = weights_high.Sample(linear_clamp, uvw);
        // The tiles know the light and dark of the land, the textures the rest.
        float3 land = albedo / max(average_color(ground.layers, w), 1e-3);
        Detail d = ground_detail(w, i.world, n, ddx(i.world), ddy(i.world), pixel_noise(i.position.xy, frame.size.z));
        albedo = lerp(d.color * land, albedo, water);
        n = d.normal;
        roughness = d.roughness;
        occlusion = d.occlusion;
    }
#endif
    float3 sun = frame.sun_dir.xyz;

    float3 sun_light = frame.sun_color.rgb, sky_light = frame.sun_color.rgb * 0.05;
#if ATMOSPHERE
    {
        float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
        float3 p = up * (bottom + 0.01 + max(0, length(i.world - frame.ground_center.xyz) * 1e-3 - bottom));
        sun_light *= sun_transmittance(transmittance, linear_clamp, p, sun, bottom, top);
        // Rough sky irradiance until real global illumination arrives.
        float3 ms = multi_scatter(multi, linear_clamp, p, sun, bottom, top);
        sky_light = frame.sun_color.rgb * ms * PI * float3(1.0, 1.0, 1.05) * 2.6;
    }
#endif

    float nl = saturate(dot(n, sun));
#if SHADOWS
    if (nl > 0 && any(sun_light > 0)) {
        // Offsets follow the real triangles, not the finer normal map.
        float3 flat = normalize(cross(ddx(i.world), ddy(i.world)));
        if (dot(flat, up) < 0) flat = -flat;
        float noise = pixel_noise(i.position.xy, frame.size.z);
        sun_light *= sun_shadow(shadow_map, shadow_range, shadows, i.world, flat, sun, noise);
    }
#endif
    float ambient = 0.55 + 0.45 * dot(n, up);
    float3 color = albedo / PI * (sun_light * nl + sky_light * ambient * occlusion);
#if LAYERS
    if (nl > 0) color += sun_light * nl * ggx(n, view, sun, max(roughness, 0.25), 0.04);
#endif

    if (water > 0.01) {
        float fresnel = 0.02 + 0.98 * pow(1 - saturate(dot(up, view)), 5);
        float3 sea = sun_light * nl * ggx(up, view, sun, 0.28, 0.02) + sky_light / PI * fresnel;
        color += sea * water;
    }
    return float4(color, 1);
}
