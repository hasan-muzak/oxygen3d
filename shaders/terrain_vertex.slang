// Places one terrain vertex. The picture and the shadow maps share this, so
// ground never shadows itself because of a different shape.
#ifndef OXYGEN_TERRAIN_VERTEX
#define OXYGEN_TERRAIN_VERTEX
#include "common.slang"
#include "planet.slang"

struct Ground {
    float3 world;  // relative to the camera
    float3 up;
    int2   grid;
    float  morph;  // 0: this level of detail, 1: the parent's
};

// A vertex on the sphere, before it is raised to a height.
struct Spot {
    float3 offset; // from the patch centre on the unit sphere
    float3 up;
    int2   grid;
    float  morph;
    float  skirt;
};

Spot patch_vertex(Frame frame, Patch q, uint vertex) {
    int2 v;
    float skirt = 0;
    const uint GRID = (QUADS + 1) * (QUADS + 1);
    if (vertex < GRID) {
        v = int2(vertex % (QUADS + 1), vertex / (QUADS + 1));
    } else {
        // Skirts hang below the patch edge, counter-clockwise from the corner,
        // and cover hairline gaps between neighbouring patches.
        int side = int(vertex - GRID) / int(QUADS), along = int(vertex - GRID) % int(QUADS), n = int(QUADS);
        v = side == 0 ? int2(along, 0) : side == 1 ? int2(n, along) : side == 2 ? int2(n - along, n) : int2(0, n - along);
        // Ground drawn only as a shadow has bigger steps to its neighbours.
        skirt = q.center.w > 1e29 ? 0.1 : 0.01;
    }

    // LOD distance is measured to the bare sphere raised to the ground under the
    // camera. It does not depend on the patch, so neighbours always agree.
    float2 p = float2(v) / float(QUADS) * 2 - 1;
    float3 offset = patch_offset(q, p);
    float3 on_sphere = q.center.xyz + offset * q.angles.w;
    float3 up = normalize(q.dir.xyz + offset);
    float distance = length(on_sphere + up * (frame.ground_center.w - q.angles.w));
    float morph = saturate((distance / q.center.w - 0.85) / 0.15);

    // Slide odd vertices onto the parent's edges while the height blends.
    if (morph > 0) {
        int2 odd = v & 1;
        int2 step = odd.x == 1 && odd.y == 1 ? int2(1, -1) : odd;
        float3 a = patch_offset(q, float2(v - step) / float(QUADS) * 2 - 1);
        float3 b = patch_offset(q, float2(v + step) / float(QUADS) * 2 - 1);
        offset = lerp(offset, 0.5 * (a + b), morph);
    }
    Spot s = {offset, up, v, morph, skirt};
    return s;
}

Ground ground_vertex(Frame frame, Patch q, Texture2DArray<float4> heights, uint vertex) {
    Spot s = patch_vertex(frame, q, vertex);
    float2 h = heights.Load(int4(s.grid, q.info.y, 0)).xy;
    float height = lerp(h.x, h.y, s.morph) - s.skirt * q.angles.z * q.angles.w;

    Ground g;
    g.world = q.center.xyz + s.offset * q.angles.w + s.up * height;
    g.up = s.up;
    g.grid = s.grid;
    g.morph = s.morph;
    return g;
}

#endif
