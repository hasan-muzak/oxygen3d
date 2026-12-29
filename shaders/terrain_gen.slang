// Fills terrain tiles. A tile is generated once and then reused until evicted.
#include "planet.slang"

static const uint BORDER = TEXELS + 2;

StructuredBuffer<Patch>    patches;
RWStructuredBuffer<float>  scratch;  // BORDER * BORDER heights per tile in the batch
RWTexture2DArray<float2>   heights;  // x: this level, y: what the parent level shows
RWTexture2DArray<float4>   normals;
RWTexture2DArray<float4>   albedos;  // rgb: sqrt of the albedo, a: 1 for water
#ifdef WATER
RWTexture2DArray<float2>   levels;   // water level, like heights
RWTexture2DArray<float4>   flows;    // what flow_at() returns, xy from 0 to 1

float2 water_at(int3 origin, float3 local, int octaves) {
#ifdef MAPS
    return level_at(origin, local, octaves);
#else
    return 0;
#endif
}

float2 vertex_level(Patch q, int2 v) {
    float2 p = float2(v) / float(QUADS) * 2 - 1;
    return water_at(q.origin.xyz, patch_offset(q, p) * q.angles.w + q.snap.xyz, q.origin.w);
}
#endif

#ifdef LAYERS
#include "material.slang"
StructuredBuffer<Ground_Rules> ground_rules;
RWTexture2DArray<float4>   weights_low;  // shares of layers 0 to 3
RWTexture2DArray<float4>   weights_high; // and 4 to 7

// Masks where no world says anything.
float4 natural_cover(Patch q, float3 local, float h) {
    float3 up = normalize(q.dir.xyz);
    float a = octave(q.origin.xyz, local, min(q.origin.w, 11), 81u) + 0.5 * octave(q.origin.xyz, local, min(q.origin.w, 14), 83u);
    float cold = 0.25 + 0.60 * smoothstep(0.1, 0.95, abs(up.z)) + h / 6000;
    float arid = smoothstep(0.35, 0.1, abs(abs(up.z) - 0.38) * 2 + a * 0.35);
    float forest = smoothstep(-0.05, 0.25, a) * smoothstep(6, 25, h) * smoothstep(0.80, 0.70, cold) * (1 - arid);
    return float4(forest, 1 - arid, saturate(cold), smoothstep(12, 4, h));
}
#endif

float2 vertex_height(Patch q, int2 v) {
    float2 p = float2(v) / float(QUADS) * 2 - 1;
    float3 local = patch_offset(q, p) * q.angles.w + q.snap.xyz;
    float2 h = height_at(q.origin.xyz, local, q.origin.w);
#ifndef WATER
    h = max(h, 0); // the sea is a part of the ground
#endif
    return h;
}

[shader("compute")]
[numthreads(11, 11, 1)]
void gen_height(uint3 id : SV_DispatchThreadID) {
    Patch q = patches[id.z];
    int2 v = int2(id.xy);
    float h = vertex_height(q, v).x;

    // The parent only has every second vertex; the rest lie on its triangle
    // edges. The diagonal here must match the index buffer.
    int2 odd = v & 1;
    float parent;
    if (odd.x == 0 && odd.y == 0) {
        parent = vertex_height(q, v).y;
    } else {
        int2 step = odd.x == 1 && odd.y == 1 ? int2(1, -1) : odd;
        parent = 0.5 * (vertex_height(q, v - step).y + vertex_height(q, v + step).y);
    }
    heights[uint3(id.xy, uint(q.info.y))] = float2(h, parent);

#ifdef WATER
    float level = vertex_level(q, v).x;
    if (odd.x == 0 && odd.y == 0) {
        parent = vertex_level(q, v).y;
    } else {
        int2 step = odd.x == 1 && odd.y == 1 ? int2(1, -1) : odd;
        parent = 0.5 * (vertex_level(q, v - step).y + vertex_level(q, v + step).y);
    }
    levels[uint3(id.xy, uint(q.info.y))] = float2(level, parent);
    float4 flow = float4(0, 0, 0, 1);
#ifdef MAPS
    float3 local = patch_offset(q, float2(v) / float(QUADS) * 2 - 1) * q.angles.w + q.snap.xyz;
    flow = flow_at(q.origin.xyz, local, q.origin.w);
#endif
    flows[uint3(id.xy, uint(q.info.y))] = float4(flow.xy * 0.5 + 0.5, flow.zw);
#endif
}

float2 texel_to_patch(int2 t) {
    return float2(t) / float(TEXELS - 1) * 2 - 1;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void gen_surface_height(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= BORDER)) return;
    Patch q = patches[id.z];
    float2 p = texel_to_patch(int2(id.xy) - 1);
    float3 local = patch_offset(q, p) * q.angles.w + q.snap.xyz;
    scratch[(id.z * BORDER + id.y) * BORDER + id.x] = height_at(q.origin.xyz, local, q.origin.w + 2).x;
}

float3 surface_point(Patch q, uint tile, int2 t, out float h) {
    h = scratch[(tile * BORDER + uint(t.y + 1)) * BORDER + uint(t.x + 1)];
    float3 offset = patch_offset(q, texel_to_patch(t));
#ifndef WATER
    float raise = max(h, 0);
#else
    float raise = h;
#endif
    return offset * q.angles.w + normalize(q.dir.xyz + offset) * raise;
}

float3 land_color(float h, float slope, float latitude, float variation) {
    float3 sand  = float3(0.36, 0.29, 0.19);
    float3 grass = float3(0.055, 0.085, 0.025);
    float3 dry   = float3(0.175, 0.138, 0.085);
    float3 rock  = float3(0.165, 0.137, 0.105);
    float3 snow  = float3(0.80, 0.82, 0.86);

    float arid = smoothstep(0.35, 0.1, abs(abs(latitude) - 0.38) * 2 + variation * 0.35);
    float3 c = lerp(grass, dry, arid);
    c = lerp(sand, c, smoothstep(2, 14, h + variation * 6));
    c = lerp(c, dry * 0.8, smoothstep(1200, 2200, h + variation * 500));
    c = lerp(c, rock, smoothstep(0.36, 0.78, slope + variation * 0.12));
    float snow_line = lerp(4300, -200, smoothstep(0.25, 0.95, abs(latitude))) + variation * 450;
    c = lerp(c, snow, smoothstep(0, 350, h - snow_line) * smoothstep(0.95, 0.6, slope));
    return c;
}

#ifdef MAPS
// The same from what a world says about its ground. `cover` is forest, moisture,
// cold and sand.
float3 cover_color(float h, float slope, float4 cover, float variation) {
    float3 sand   = float3(0.42, 0.34, 0.22);
    float3 dry    = float3(0.165, 0.140, 0.060);
    float3 meadow = float3(0.062, 0.095, 0.022);
    float3 leaves = float3(0.026, 0.046, 0.011);
    float3 needle = float3(0.018, 0.033, 0.014);
    float3 heath  = float3(0.120, 0.105, 0.062);
    float3 rock   = float3(0.170, 0.150, 0.128);
    float3 snow   = float3(0.80, 0.83, 0.87);

    float cold = cover.z + variation * 0.035;
    float3 c = lerp(dry, meadow, smoothstep(0.15, 0.55, cover.y + variation * 0.12));
    c = lerp(c, heath, smoothstep(0.58, 0.74, cold));
    c = lerp(c, lerp(leaves, needle, smoothstep(0.50, 0.62, cold)), smoothstep(0.25, 0.65, cover.x + variation * 0.15));
    c *= 1 + 0.25 * variation;
    c = lerp(c, sand, smoothstep(0.25, 0.6, cover.w + variation * 0.1));
    c = lerp(c, rock * (1 + 0.3 * variation), smoothstep(0.30, 0.55, slope + variation * 0.10));
    c = lerp(c, snow, smoothstep(0.80, 0.88, cold) * smoothstep(0.62, 0.38, slope + variation * 0.08));
    return c;
}
#endif

[shader("compute")]
[numthreads(8, 8, 1)]
void gen_surface(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= TEXELS)) return;
    Patch q = patches[id.z];
    int2 t = int2(id.xy);
    uint3 texel = uint3(id.xy, uint(q.info.y));

    float h, unused;
    float3 here = surface_point(q, id.z, t, h);
    float3 du = surface_point(q, id.z, t + int2(1, 0), unused) - surface_point(q, id.z, t - int2(1, 0), unused);
    float3 dv = surface_point(q, id.z, t + int2(0, 1), unused) - surface_point(q, id.z, t - int2(0, 1), unused);
    float3 up = normalize(q.dir.xyz + patch_offset(q, texel_to_patch(t)));
    float3 n = normalize(cross(du, dv));
    if (dot(n, up) < 0) n = -n;

    float3 color;
    float  water = 0;
#ifndef WATER
    if (h <= 0) {
        // Without the water system: a flat sea that gets darker with depth.
        n = up;
        color = lerp(float3(0.012, 0.055, 0.062), float3(0.004, 0.013, 0.028), smoothstep(0, -160, h));
        water = 1;
    } else
#endif
    {
        float3 local = (here - up * h) + q.snap.xyz;
        float variation = octave(q.origin.xyz, local, min(q.origin.w, 12), 71u)
                        + 0.5 * octave(q.origin.xyz, local, min(q.origin.w + 1, 17), 73u);
        float slope = 1 - dot(n, up) * dot(n, up);
#ifdef WATER
        float over = h - water_at(q.origin.xyz, local, q.origin.w + 2).x;
#else
        float over = h;
#endif
#ifdef LAYERS
        float4 cover = natural_cover(q, local, h);
#ifdef MAPS
        float weight;
        float4 known = cover_at(q.origin.xyz, local, q.origin.w + 2, weight);
        if (weight > 0) cover = lerp(cover, known, weight);
#endif
        float degrees = acos(saturate(dot(n, up))) * (180 / 3.14159265);
        Weights w = ground_weights(ground_rules[0], float3(degrees, h, over), cover, variation);
        if (all((id.xy & 1) == 0)) {
            weights_low[uint3(id.xy / 2, texel.z)] = w.low;
            weights_high[uint3(id.xy / 2, texel.z)] = w.high;
        }
        color = average_color(ground_rules[0].layers, w) * (1 + 0.2 * variation);
#else
        color = land_color(h, slope, up.z, variation);
#ifdef MAPS
        float weight;
        float4 cover = cover_at(q.origin.xyz, local, q.origin.w + 2, weight);
        if (weight > 0) color = lerp(color, cover_color(h, slope, cover, variation), weight);
#endif
#endif
#ifdef WATER
#ifndef LAYERS
        float3 bed = lerp(float3(0.20, 0.165, 0.11), float3(0.085, 0.080, 0.065), smoothstep(-3, -25, over)) * (1 + 0.3 * variation);
        color = lerp(color, bed, smoothstep(0.3, -0.6, over));
#endif
        color *= lerp(0.45, 1, smoothstep(0.0, 0.9, over + variation * 0.2)); // wet
        // Seen from so far that the surface of a river has no triangle of its own.
        water = smoothstep(16, 40, 2 * q.angles.z * q.angles.w / float(QUADS)) * smoothstep(0, -1, over);
        color = lerp(color, float3(0.012, 0.034, 0.036), water);
        n = normalize(lerp(n, up, water));
#endif
    }
    normals[texel] = float4(n * 0.5 + 0.5, 0);
    albedos[texel] = float4(sqrt(color), water);
}
