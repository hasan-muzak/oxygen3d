// Light that the ground sends up again. Maps show the ground around the camera from above, with the
// light that leaves it. Probes above the ground hold how much their surroundings differ from an
// open sky over a plain, so the light of the sky stays what it is and nothing counts twice.
#ifndef OXYGEN_INDIRECT
#define OXYGEN_INDIRECT
#include "common.slang"

static const int RELIEF_MAPS = 5, PROBE_GRIDS = 4, PROBE_LAYERS = 3;

// Must match Relief_Constants in engine/render/indirect.odin.
struct Relief {
    float4 east, north, up;       // axes of the maps
    float4 maps[RELIEF_MAPS];     // xy: the camera in the map, z: 1 / width, w: width (m)
    float4 heights[RELIEF_MAPS];  // x: height of depth 0 above the camera (m), y: from depth 0 to 1 (m), z: 1 when it can be used
    float4 grids[PROBE_GRIDS];    // xy: the camera in widths of the grid, z: 1 / width, w: distance between probes (m)
    float4 before[PROBE_GRIDS];   // xy: movement of the camera since the last update of the grid, in widths, z: 1 to forget everything
    float4 info;                  // x: map or grid that has its turn, y: rays of a probe, z: probes along a side, w: texels along a side of a map
};

// Places are given as (east, north, up) from the camera.
float3 to_relief(Relief r, float3 p) { return float3(dot(p, r.east.xyz), dot(p, r.north.xyz), dot(p, r.up.xyz)); }

float2 relief_uv(Relief r, int k, float2 at) { return r.maps[k].xy + float2(at.x, -at.y) * r.maps[k].z; }

float relief_height(Relief r, Texture2DArray<float> depths, SamplerState linear_clamp, int k, float2 at) {
    return r.heights[k].x + r.heights[k].y * depths.SampleLevel(linear_clamp, float3(relief_uv(r, k, at), k), 0);
}

// The finest map that holds a place and whose texels are no smaller than `texel`. -1 for none.
int relief_map(Relief r, float2 at, float texel) {
    for (int k = 0; k < RELIEF_MAPS; k++) {
        if (r.heights[k].z <= 0) continue;
        float2 away = abs(relief_uv(r, k, at) - 0.5);
        if (max(away.x, away.y) < 0.49 && (r.maps[k].w >= texel * r.info.w || k == RELIEF_MAPS - 1)) return k;
    }
    return -1;
}

struct Ground_Hit {
    int    map;  // -1 when the ray leaves for the sky
    float2 at;
    float  t;
};

// Marches the maps with steps that grow; far from its start, a ray looks at coarser maps.
Ground_Hit find_ground(Relief r, Texture2DArray<float> depths, SamplerState linear_clamp, float3 p, float3 d, float start, float grow, int steps) {
    Ground_Hit o = {-1, float2(0), 1e9};
    float t = start, last_t = 0, last_gap = 1;
    for (int i = 0; i < steps; i++) {
        float3 q = p + d * t;
        int k = relief_map(r, q.xy, t * 0.03);
        if (k < 0) return o;
        float gap = q.z - relief_height(r, depths, linear_clamp, k, q.xy);
        if (gap < 0) {
            o.t = lerp(last_t, t, last_gap / max(last_gap - gap, 1e-4));
            o.at = p.xy + d.xy * o.t;
            o.map = k;
            return o;
        }
        last_t = t; last_gap = gap;
        t *= grow;
    }
    return o;
}

// What the surroundings add to the light at a place, or take away, for a sun of 1 lux. From this, the
// light on a plane of any direction follows. Four numbers each for red, green and blue.
struct Bounced {
    float4 c[3];
};

float3 bounced_on_plane(Relief r, Bounced b, float3 n) {
    float4 m = float4(1, to_relief(r, n));
    return float3(dot(b.c[0], m), dot(b.c[1], m), dot(b.c[2], m));
}

// The probes stand in three layers, at 0.3, 1.2 and 4.8 times their distance above the ground.
Bounced bounced_at(Relief r, Texture2DArray<float> depths, Texture3D<float4> probes[3], SamplerState linear_clamp, SamplerState tiling, float3 p, float3 n) {
    float3 q = to_relief(r, p), m = to_relief(r, n);
    float  side = max(abs(q.x), abs(q.y)), left = 1;
    Bounced sum = {{float4(0), float4(0), float4(0)}};
    for (int g = 0; g < PROBE_GRIDS && left > 0.01; g++) {
        float mine = left * smoothstep(0.47, 0.30, side * r.grids[g].z);
        if (mine <= 0.01) continue;
        left -= mine;
        float space = r.grids[g].w;
        // Away from the surface, so that probes behind it count less.
        float2 at = q.xy + m.xy * space * 0.35;
        int    k = relief_map(r, q.xy, space * 0.1);
        float  above = k < 0 ? 0 : q.z - relief_height(r, depths, linear_clamp, k, q.xy) + m.z * space * 0.2;
        float  layer = clamp(log2(max(above / (0.3 * space), 1)) * 0.5, 0, PROBE_LAYERS - 1);
        float3 uvw = float3(r.grids[g].xy + at * r.grids[g].z, (layer + 0.5 + g * PROBE_LAYERS) / (PROBE_GRIDS * PROBE_LAYERS));
        for (int c = 0; c < 3; c++) sum.c[c] += mine * probes[c].SampleLevel(tiling, uvw, 0);
    }
    return sum;
}
#endif
