// Decides once per cell what stands where. The same place always gets the same.
#include "planet.slang"
#include "scatter_common.slang"

StructuredBuffer<Patch>      cells;     // info.y: slot, info.w: grid
StructuredBuffer<Spread>     spreads;   // info of the first: number of spreads in levels.w
RWStructuredBuffer<Instance> instances;

float next(inout uint h) {
    h = h * 1664525u + 1013904223u;
    uint v = h ^ (h >> 16);
    v *= 0x7feb352du;
    v ^= v >> 15;
    return float(v >> 8) / 16777216.0;
}

float water_over(int3 origin, float3 local) {
#ifdef MAPS
    return level_at(origin, local, MAX_OCTAVES).x;
#else
    return 0;
#endif
}

[shader("compute")]
[numthreads(8, 8, 1)]
void plant(uint3 id : SV_DispatchThreadID) {
    Patch q = cells[id.z];
    uint  at = uint(q.info.y) * CELL_SPOTS + id.y * 16 + id.x;
    int   grid = q.info.w;
    Instance o = {float4(0), uint2(0), 0, 0};
    instances[at] = o;

    uint h = hash3(q.origin.xyz, 977u * (id.y * 16 + id.x + 1) + uint(grid));
    float2 p = (float2(id.xy) + float2(next(h), next(h))) / 16 * 2 - 1;
    float3 offset = patch_offset(q, p);
    float3 local = offset * q.angles.w + q.snap.xyz;
    int3   origin = q.origin.xyz;
    float  height = height_at(origin, local, MAX_OCTAVES).x;
    float  over = height - water_over(origin, local);
    if (over <= 0) return;

    // The slope, over the width of a trunk's roots.
    float3 up = normalize(q.dir.xyz + offset);
    float3 a = normalize(cross(abs(up.z) < 0.9 ? float3(0, 0, 1) : float3(1, 0, 0), up)), b = cross(up, a);
    float  da = height_at(origin, local + a * 0.75, MAX_OCTAVES).x - height_at(origin, local - a * 0.75, MAX_OCTAVES).x;
    float  db = height_at(origin, local + b * 0.75, MAX_OCTAVES).x - height_at(origin, local - b * 0.75, MAX_OCTAVES).x;
    float3 n = normalize(up - (a * da + b * db) / 1.5);

    float4 cover = natural_cover(q, local, height);
#ifdef MAPS
    float weight;
    float4 known = cover_at(origin, local, MAX_OCTAVES, weight);
    if (weight > 0) cover = lerp(cover, known, weight);
#endif
    float inputs[8] = {acos(saturate(dot(n, up))) * (180 / 3.14159265), height, over, cover.x, cover.y, cover.z, cover.w, 0};
    // Clumps about 15 metres wide.
    float clump = saturate(0.5 + 1.6 * octave(origin, local, 18, 131u + uint(grid)) + 0.8 * octave(origin, local, 20, 137u + uint(grid)));

    float pick = next(h);
    int   count = spreads[0].levels.w;
    for (int i = 0; i < count; i++) {
        Spread s = spreads[i];
        if (int(s.chance.y) != grid) continue;
        float share = s.chance.x * lerp(1, 2 * clump * clump, s.levels.z * 0.01);
        for (int k = 0; k < 7; k++) {
            float2 ramp = (k & 1) == 0 ? s.ramps[k / 2].xy : s.ramps[k / 2].zw;
            if (ramp.x >= -1e8) share *= smoothstep(0, 1, (inputs[k] - ramp.x) * ramp.y);
        }
        if (pick >= share) {
            pick -= share;
            continue;
        }
        float  size = lerp(s.chance.z, s.chance.w, next(h));
        float3 stand = normalize(lerp(up, n, s.size.w));
        float  angle = next(h) * 2 * PI;
        float4 raise = float4(cross(float3(0, 1, 0), stand), 1 + stand.y);
        raise = raise.w < 1e-3 ? float4(1, 0, 0, 0) : normalize(raise);
        o.place = float4(offset * q.angles.w + up * height - stand * s.size.z * size, size);
        o.turn = pack_turn(combine(raise, float4(0, sin(angle / 2), 0, cos(angle / 2))));
        o.info = uint(i) | (uint(next(h) * 16777215.0) << 8);
        o.shelter = cover.x;
        instances[at] = o;
        return;
    }
}
