// Draws the ground into the G-buffer.
#ifndef PAGES
#define PAGES 0 // pictures of the layers lie in memory in pages, instead of with all their pixels
#endif
#ifndef VIEWS
#define VIEWS 0 // shows which pages it reads, instead of colours. A shader of its own, since even unused it cost 0.17 ms
#endif
#ifndef WISH
#define WISH 0  // draws nothing, only notes which pages it would read
#endif
#ifndef GROUND
#define GROUND 0 // the layers were mixed before, into pages of their own
#endif
#ifndef BAKE
#define BAKE 0  // draws such a page, from above
#endif
#define GLASS 0
#define DECAL 0
#define PREVIEW BAKE // it says which pages it needs, like all that is drawn without a pass for wishes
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
#if PAGES
#define PAGE_LIGHT 0  // no layer of the ground does
#include "pages.slang"
#if GROUND
#include "ground_pages.slang"
#endif
#if BAKE
// Must match Bake_Numbers in engine/render/ground_pages.odin.
struct Bake_Numbers {
    float2 middle;   // of the page on the plane, relative to the camera
    float  wide;     // half of the page with its border (m)
    float  distance; // from which one looks at pixels of this size
    uint   slot, a, b, c;
};
ConstantBuffer<Bake_Numbers>     bake;
RWStructuredBuffer<Atomic<uint>> bake_late;  // of each place in the pool: whether something finer is still to come for it
#endif
#else
Texture2DArray<float4>    layer_colors;
Texture2DArray<float4>    layer_details;
SamplerState              tiling;
#endif
#endif

struct Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;  // relative to the camera
    float2 uv       : TEXCOORD1;
    nointerpolation uint slot : TEXCOORD2;
    nointerpolation int  parent : TEXCOORD3;
    nointerpolation int  level  : TEXCOORD5;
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
#if BAKE
    float2 on_plane = float2(dot(g.world, ground.east.xyz), dot(g.world, ground.north.xyz));
    o.position = float4((on_plane - bake.middle) / bake.wide * float2(1, -1), 0.5, 1);
#else
    o.position = mul(frame.view_proj, float4(g.world, 1));
#endif
#if WISH
    o.position.xy += float2(asfloat(sheets[0].first[2]), asfloat(sheets[0].first[3])) * o.position.w;
#endif
    o.world = g.world;
    o.uv = (float2(g.grid) * float(TEXELS - 1) / float(QUADS) + 0.5) / float(TEXELS);
    o.slot = uint(q.info.y);
    o.parent = q.info.w;
    o.level = q.origin.w;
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

// Two directions along a surface, from its normal on the plane of the pictures. Pages hold how far bumps tilt it towards each.
float2x3 bump_axes(float3 m) {
    float3 t = normalize(float3(m.z, 0, -m.x) + float3(1e-6, 0, 0));
    return float2x3(t, cross(m, t));
}

#if GROUND
// The colour is relative to the mean of the layers, which the tiles know better than a page that lies flat before the eye.
Detail ground_from_pages(float3 world, float3 n, float3 dx, float3 dy, float noise) {
    float3x3 plane = float3x3(ground.east.xyz, ground.north.xyz, ground.up.xyz);
    Ground_Spot g = find_ground(mul(plane, world).xy, mul(plane, dx).xy, mul(plane, dy).xy, noise);
    Detail o = {float3(1), n, 0.9, 1};
#if !WISH
    if (g.there) {
        float3 c = ground_colors.SampleGrad(page_sampler, g.place, g.gx, g.gy).rgb;
        float2 bump = ground_bumps.SampleGrad(page_sampler, g.place, g.gx, g.gy) * 2 - 1, rest = ground_rest.SampleGrad(page_sampler, g.place, g.gx, g.gy);
        float3 m = mul(plane, n);
        o.color = c * c * 8;
        o.normal = normalize(mul(m + mul(bump, bump_axes(m)), plane));
        o.roughness = rest.x;
        o.occlusion = rest.y;
    }
#endif
    return o;
}
#endif

// The ground is divided into triangles, and every corner has a place and a turn of its own in the texture, so nothing repeats
// (Heitz and Neyret, 2018; Mikkelsen, 2022). Instead of three samples, one corner is picked by chance, the nearer the more often.
struct Turned {
    float2 uv, along;  // along: cosine and sine of the turn
};

// The three corners around a place, and the share of each.
float3 corners_of(float2 uv, out int2 c[3]) {
    float2 skew = float2(uv.x - uv.y * 0.57735027, uv.y * 1.15470054) * 1.7;
    float2 base = floor(skew), f = skew - base;
    float3 w = f.x + f.y < 1 ? float3(1 - f.x - f.y, f.x, f.y) : float3(f.x + f.y - 1, 1 - f.y, 1 - f.x);
    int2   a = int2(base);
    c[0] = f.x + f.y < 1 ? a : a + 1;
    c[1] = a + int2(1, 0);
    c[2] = a + int2(0, 1);
    w = w * w * w;
    w = w * w; // narrow borders, or two pictures would lie over each other everywhere
    return w / (w.x + w.y + w.z);
}

Turned turn_corner(float2 uv, int2 c, uint seed) {
    // Places in the texture come back after 256 tiles, and so must this.
    int2  whole = int2(c.x & 0xffff, c.y & 0xffff);
    uint  h = hash3(int3(whole, int(seed)), 211u);
    float turn = float(h & 1023u) * (2 * PI / 1024);
    Turned t;
    t.along = float2(cos(turn), sin(turn));
    t.uv = float2(uv.x * t.along.x - uv.y * t.along.y, uv.x * t.along.y + uv.y * t.along.x) + float2((h >> 10) & 1023u, (h >> 20) & 1023u) / 1024.0;
    return t;
}

Turned pick_corner(float2 uv, float pick, uint seed) {
    int2   c[3];
    float3 w = corners_of(uv, c);
    return turn_corner(uv, pick < w.x ? c[0] : pick < w.x + w.y ? c[1] : c[2], seed);
}

float2 turned(float2 v, float2 along) { return float2(v.x * along.x - v.y * along.y, v.x * along.y + v.y * along.x); }

// The three strongest layers and their shares. Returns how softly they meet.
float strongest_layers(Weights w, out int3 best, out float3 share) {
    best = int3(-1);
    share = 0;
    for (int i = 0; i < MAX_LAYERS; i++) {
        float s = layer_weight(w, i);
        if (s > share.x)      { share = float3(s, share.xy); best = int3(i, best.xy); }
        else if (s > share.y) { share = float3(share.x, s, share.y); best = int3(best.x, i, best.y); }
        else if (s > share.z) { share.z = s; best.z = i; }
    }

    // Between a hard edge and a soft one the wish of the stronger layer counts more, so nothing jumps where they change places.
    float soft = 0, all = 0;
    for (int a = 0; a < 3; a++) if (best[a] >= 0) { soft += ground.layers[best[a]].more.x * share[a]; all += share[a]; }
    return max(soft / max(all, 1e-4), 0.01);
}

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

    int3   best;
    float3 share;
    float  soft = strongest_layers(w, best, share);

    float3 colors[3];
    Turned turns[3];
#if PAGES
    Page_Spot spots[3];
#endif
    float3 high = -1;
    float  top = 0; // the highest so far
    for (int k = 0; k < 3; k++) {
        colors[k] = 0;
        // Even with its highest stones this layer would stay below the others.
#if PAGES
        spots[k] = {float3(0), float2(0), float2(0), 0, false};
#endif
        if (share[k] * 1.5 + 1 <= top - soft || (k > 0 && share[k] < 0.12)) continue;
        Layer  l = ground.layers[best[k]];
        float  scale = l.average.w * shrink;
        float2 uv = float2(l.offset[axes.x], l.offset[axes.y]) * shrink + float2(p[axes.x], p[axes.y]) * scale;
        float2 gx = float2(px[axes.x], px[axes.y]) * scale, gy = float2(py[axes.x], py[axes.y]) * scale;
        uv.y = -uv.y; gx.y = -gx.y; gy.y = -gy.y; // pictures start at the top
        Turned t = pick_corner(uv, frac(noise * 3.7 + 0.37), uint(best[k]));
        gx = turned(gx, t.along);
        gy = turned(gy, t.along);
        turns[k] = t;
#if PAGES
        spots[k] = find_page(uint(l.more.y), t.uv, gx, gy, page_asks);
        float4 c = read_color_page(spots[k]);
        // Before its first page has come a layer has its mean colour, as from far away.
        colors[k] = spots[k].there ? min(c.rgb * c.rgb * l.tint.rgb, 1) : l.average.rgb;
#else
        float4 c = layer_colors.SampleGrad(tiling, float3(t.uv, best[k]), gx, gy);
        colors[k] = c.rgb * c.rgb;
#endif
        high[k] = share[k] * 1.5 + c.a;
        top = max(top, high[k]);
    }
    // Stones stick out of the grass instead of fading into it.
    float3 blend = max(high - (top - soft), 0);
    blend /= blend.x + blend.y + blend.z;

    Detail o = {float3(0), float3(0), 0, 0};
    float2 bump = 0;
    for (int j = 0; j < 3; j++) {
        if (blend[j] <= 0) continue; // so it needs no details either
        Layer  l = ground.layers[best[j]];
#if PAGES
        float4 detail = read_detail_page(spots[j]);
#else
        float  scale = l.average.w * shrink;
        float2 gx = float2(px[axes.x], -px[axes.y]) * scale, gy = float2(py[axes.x], -py[axes.y]) * scale;
        float4 detail = layer_details.SampleGrad(tiling, float3(turns[j].uv, best[j]), turned(gx, turns[j].along), turned(gy, turns[j].along));
#endif
        o.color += colors[j] * blend[j];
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

#if BAKE
struct Baked {
    float4 color : SV_Target0, detail : SV_Target1;
};

// What ground_detail comes to on average over time, seen from above: nothing is left to chance here, since it stays.
Baked bake_layers(Weights w, float3 p, float3 px, float3 py, float3 m) {
    int3   best;
    float3 share;
    float  soft = strongest_layers(w, best, share);
    float  far = clamp(log2(max(bake.distance, 1) / 14) * 0.5, 0, 4), low = floor(far), upper = far - low;
    float3 sides = pow(abs(m), 4);
    sides /= sides.x + sides.y + sides.z;
    float4 colors[3];
    float3 bumps[3];
    float2 rest[3];
    float3 high = -1;
    float  top = 0;
    for (int k = 0; k < 3; k++) {
        colors[k] = 0;
        bumps[k] = 0;
        rest[k] = 0;
        if (best[k] < 0 || share[k] * 1.5 + 1 <= top - soft || (k > 0 && share[k] < 0.12)) continue;
        Layer l = ground.layers[best[k]];
        float all = 0;
        for (int n = 0; n < 6; n++) {
            int   side = n >> 1;
            float much = sides[side] * ((n & 1) == 0 ? 1 - upper : upper);
            if (much < 0.02) continue;
            int3   axes = side == 2 ? int3(0, 1, 2) : side == 0 ? int3(1, 2, 0) : int3(0, 2, 1);
            float  shrink = exp2(-2 * (low + float(n & 1))), scale = l.average.w * shrink;
            float2 down = float2(1, -1);  // pictures start at the top
            float2 uv = (float2(l.offset[axes.x], l.offset[axes.y]) * shrink + float2(p[axes.x], p[axes.y]) * scale) * down;
            float2 gx = float2(px[axes.x], px[axes.y]) * scale * down, gy = float2(py[axes.x], py[axes.y]) * scale * down;
            int2   c[3];
            float3 part = corners_of(uv, c);
            for (int i = 0; i < 3; i++) {
                if (part[i] < 0.02) continue;
                Turned    t = turn_corner(uv, c[i], uint(best[k]));
                Page_Spot s = find_page(uint(l.more.y), t.uv, turned(gx, t.along), turned(gy, t.along), page_asks);
                if (page_asks && s.late > 0) bake_late[bake.slot].or(1);
                float4 a = read_color_page(s), d = read_detail_page(s);
                float  x = much * part[i];
                float2 bump = turned((d.xy * 2 - 1) * l.offset.w, t.along) * abs(m[axes.z]) * x;
                colors[k] += float4(s.there ? min(a.rgb * a.rgb * l.tint.rgb, 1) : l.average.rgb, a.a) * x;
                bumps[k][axes.x] += bump.x;
                bumps[k][axes.y] += bump.y;
                rest[k] += d.zw * x;
                all += x;
            }
        }
        colors[k] /= all;
        bumps[k] /= all;
        rest[k] /= all;
        high[k] = share[k] * 1.5 + colors[k].a;
        top = max(top, high[k]);
    }
    float3 blend = max(high - (top - soft), 0);
    blend /= blend.x + blend.y + blend.z;
    float3 bump = bumps[0] * blend.x + bumps[1] * blend.y + bumps[2] * blend.z;
    Baked o;
    float3 color = colors[0].rgb * blend.x + colors[1].rgb * blend.y + colors[2].rgb * blend.z;
    o.color = float4(sqrt(saturate(color / max(average_color(ground.layers, w), 1e-3) / 8)), 1);
    float2 tilt = mul(bump_axes(m), bump) / max(1 + dot(m, bump), 0.2);
    o.detail = float4(saturate(tilt * 0.5 + 0.5), rest[0] * blend.x + rest[1] * blend.y + rest[2] * blend.z);
    return o;
}
#endif

// What the views of the ground in lighting.odin show, from 39 to 44.
float3 ground_view(float3 world, float2 uv, int level, float3 n, float4 low, float4 high) {
    int show = int(frame.debug.x) - 39;
    if (show <= 1) {
        float3 c = 0.5 + 0.45 * cos(float(level) * 2.4 + float3(0, 2.1, 4.2));
        float2 g = uv * float(TEXELS) - 0.5, wide = fwidth(g);
        g /= float(TEXELS - 1);
        wide /= float(TEXELS - 1);
        float2 edge = min(g, 1 - g) / wide;
        if (show == 0) return c * (min(edge.x, edge.y) < 1.2 ? 0.25 : 1);
        float2 q = g * QUADS, w = wide * QUADS, line = min(frac(q), 1 - frac(q)) / w;
        float  slant = abs(frac(q.x - q.y + 0.5) - 0.5) / fwidth(q.x - q.y);
        return min(min(line.x, line.y), slant) < 0.7 ? c * 0.25 : c;
    }
    float3 up = frame.up.xyz;
    if (show == 2) {
        float along = dot(world, up);
        float h = frame.view.x + along + (dot(world, world) - along * along) / (2 * 6371000.0); // the planet falls away
        float2 off = abs(frac(h / float2(10, 100) + 0.5) - 0.5) * float2(10, 100) / max(fwidth(h), 1e-4);
        float3 c = lerp(float3(0.1, 0.35, 0.2), float3(0.85, 0.75, 0.6), saturate(h / 900));
        return off.y < 1.2 ? float3(0.02) : off.x < 0.7 ? c * 0.55 : c;
    }
    if (show == 3) {
        float d = acos(saturate(dot(n, normalize(up + world / 6371000.0)))) * (180 / PI);
        return lerp(lerp(float3(0.1, 0.5, 0.15), float3(0.9, 0.8, 0.1), saturate((d - 10) / 15)), float3(0.8, 0.1, 0.05), saturate((d - 25) / 20));
    }
    float top = max(max(max(low.x, low.y), max(low.z, low.w)), max(max(high.x, high.y), max(high.z, high.w)));
    if (show == 4) {
        int count = 0;
        for (int k = 0; k < 8; k++) {
            float s = k < 4 ? low[k] : high[k - 4];
            count += s == top || (s >= 0.12 && s * 1.5 + 1 > top * 1.5 - 0.25) ? 1 : 0;
        }
        return count <= 1 ? float3(0.1, 0.25, 0.8) : count == 2 ? float3(0.1, 0.65, 0.2) : float3(0.85, 0.15, 0.1);
    }
    int layer = clamp(int(frame.debug.y), 0, 7);
    return float3(layer < 4 ? low[layer] : high[layer - 4]);
}

#if BAKE
[shader("fragment")]
Baked fragment_main(Varyings i) {
    pages_seen_from(i.position);
    float3 uvw = float3(i.uv, i.slot);
    Weights w;
    w.low = weights_low.Sample(linear_clamp, uvw);
    w.high = weights_high.Sample(linear_clamp, uvw);
    float3x3 plane = float3x3(ground.east.xyz, ground.north.xyz, ground.up.xyz);
    float3 n = normalize(normals.Sample(linear_clamp, uvw).xyz * 2 - 1);
    return bake_layers(w, mul(plane, i.world), mul(plane, ddx(i.world)), mul(plane, ddy(i.world)), mul(plane, n));
}
#elif WISH
[shader("fragment")]
[earlydepthstencil]
void fragment_main(Varyings i) {
    page_asks = true;
    float3 uvw = float3(i.uv, i.slot);
    Weights w;
    w.low = weights_low.Sample(linear_clamp, uvw);
    w.high = weights_high.Sample(linear_clamp, uvw);
    float3 n = normalize(normals.Sample(linear_clamp, uvw).xyz * 2 - 1);
    // Other sides, sizes and corners by chance in every frame, whether or not the picture itself changes them.
#if GROUND
    ground_from_pages(i.world, n, ddx(i.world) * frame.jitter.w, ddy(i.world) * frame.jitter.w, pixel_noise(i.position.xy, sheets[0].first[0]));
#else
    ground_detail(w, i.world, n, ddx(i.world) * frame.jitter.w, ddy(i.world) * frame.jitter.w, pixel_noise(i.position.xy, sheets[0].first[0]));
#endif
}
#else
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
#if GROUND
    Detail d = ground_from_pages(i.world, s.normal, ddx(i.world) * frame.jitter.w, ddy(i.world) * frame.jitter.w, pixel_noise(i.position.xy, frame.size.z));
    s.albedo *= d.color;
    s.normal = d.normal;
    s.roughness = d.roughness;
    s.occlusion *= d.occlusion;
#elif LAYERS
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
#if PAGES && VIEWS
    [branch] if (frame.debug.x >= SHOW_PICTURES) {
        page_watch = true;
        ground_detail(w, i.world, normalize(packed * 2 - 1), ddx(i.world) * frame.jitter.w, ddy(i.world) * frame.jitter.w, pixel_noise(i.position.xy, frame.size.z));
        s.albedo = page_view();
    } else
#endif
    if (frame.debug.x >= 39) s.albedo = ground_view(i.world, i.uv, i.level, normalize(packed * 2 - 1), w.low, w.high);
#else
    if (frame.debug.x >= 39) s.albedo = ground_view(i.world, i.uv, i.level, s.normal, float4(1, 0, 0, 0), 0);
#endif
    return pack_surface(s);
}
#endif
