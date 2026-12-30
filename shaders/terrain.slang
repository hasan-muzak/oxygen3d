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

// The ground is divided into triangles, and every corner has a place and a turn of its own in the texture, so nothing repeats
// (Heitz and Neyret, 2018; Mikkelsen, 2022). Instead of three samples, one corner is picked by chance, the nearer the more often.
struct Turned {
    float2 uv, along;  // along: cosine and sine of the turn
};

Turned pick_corner(float2 uv, float pick, uint seed) {
    float2 skew = float2(uv.x - uv.y * 0.57735027, uv.y * 1.15470054) * 1.7;
    float2 base = floor(skew), f = skew - base;
    float3 w = f.x + f.y < 1 ? float3(1 - f.x - f.y, f.x, f.y) : float3(f.x + f.y - 1, 1 - f.y, 1 - f.x);
    int2   a = int2(base);
    int2   c0 = f.x + f.y < 1 ? a : a + 1, c1 = a + int2(1, 0), c2 = a + int2(0, 1);
    w = w * w * w;
    w = w * w; // narrow borders, or two pictures would lie over each other everywhere
    w /= w.x + w.y + w.z;
    int2  c = pick < w.x ? c0 : pick < w.x + w.y ? c1 : c2;
    // Places in the texture come back after 256 tiles, and so must this.
    int2  whole = int2(c.x & 0xffff, c.y & 0xffff);
    uint  h = hash3(int3(whole, int(seed)), 211u);
    float turn = float(h & 1023u) * (2 * PI / 1024);
    Turned t;
    t.along = float2(cos(turn), sin(turn));
    t.uv = float2(uv.x * t.along.x - uv.y * t.along.y, uv.x * t.along.y + uv.y * t.along.x) + float2((h >> 10) & 1023u, (h >> 20) & 1023u) / 1024.0;
    return t;
}

float2 turned(float2 v, float2 along) { return float2(v.x * along.x - v.y * along.y, v.x * along.y + v.y * along.x); }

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

    float3 colors[3];
    Turned turns[3];
    float3 high = -1;
    float  top = 0; // the highest so far
    for (int k = 0; k < 3; k++) {
        colors[k] = 0;
        // Even with its highest stones this layer would stay below the others.
        if (share[k] * 1.5 + 1 <= top - 0.25 || (k > 0 && share[k] < 0.12)) continue;
        Layer  l = ground.layers[best[k]];
        float  scale = l.average.w * shrink;
        float2 uv = float2(l.offset[axes.x], l.offset[axes.y]) * shrink + float2(p[axes.x], p[axes.y]) * scale;
        float2 gx = float2(px[axes.x], px[axes.y]) * scale, gy = float2(py[axes.x], py[axes.y]) * scale;
        uv.y = -uv.y; gx.y = -gx.y; gy.y = -gy.y; // pictures start at the top
        Turned t = pick_corner(uv, frac(noise * 3.7 + 0.37), uint(best[k]));
        gx = turned(gx, t.along);
        gy = turned(gy, t.along);
        turns[k] = t;
        float4 c = layer_colors.SampleGrad(tiling, float3(t.uv, best[k]), gx, gy);
        colors[k] = c.rgb;
        high[k] = share[k] * 1.5 + c.a;
        top = max(top, high[k]);
    }
    // Stones stick out of the grass instead of fading into it.
    float3 blend = max(high - (top - 0.25), 0);
    blend /= blend.x + blend.y + blend.z;

    Detail o = {float3(0), float3(0), 0, 0};
    float2 bump = 0;
    for (int j = 0; j < 3; j++) {
        if (blend[j] <= 0) continue; // so it needs no details either
        Layer  l = ground.layers[best[j]];
        float  scale = l.average.w * shrink;
        float2 gx = float2(px[axes.x], -px[axes.y]) * scale, gy = float2(py[axes.x], -py[axes.y]) * scale;
        float4 detail = layer_details.SampleGrad(tiling, float3(turns[j].uv, best[j]), turned(gx, turns[j].along), turned(gy, turns[j].along));
        o.color += colors[j] * colors[j] * blend[j];
        // Normals count upwards, pictures downwards: the way back is the same turn there.
        bump += turned((detail.xy * 2 - 1) * l.offset.w, turns[j].along) * blend[j];
        o.roughness += detail.z * blend[j];
        o.occlusion += detail.w * blend[j];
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
