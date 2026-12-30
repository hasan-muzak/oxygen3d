// The sun's shadow maps: squares around the camera, each a few times wider than the
// one before; see engine/render/shadows.odin.
#ifndef OXYGEN_SHADOW_COMMON
#define OXYGEN_SHADOW_COMMON
#include "common.slang"

static const int MAX_CASCADES = 8;

// Turns a position relative to the camera into a place in one map. x and y run from 0
// to 1 over the map; z is 1 nearest to the sun and 0 farthest from it.
struct Cascade {
    float4 x, y, z;
    float4 info;  // x: width of a texel (m), y: metres from z = 0 to 1, z: 1 when it can be used
};

// Must match Shadow_Constants in engine/render/shadows.odin.
struct Shadows {
    Cascade cascades[MAX_CASCADES + 1];  // after the last one, that of the things that move, if there are any
    int4    count;    // x: cascades, y: the one that looks for far blockers, z: texels across a map, w: 1 when there are any, 2 with that of the things
    float4  filter;   // x: tangent of the sun's angular radius, y: distance where blockers count as far (m),
                      // z: samples of the search, w: samples of the filter
    float4  contact;  // x: steps on the screen, y: length at 1 m distance (m)
};

float3 cascade_place(Cascade c, float3 world) {
    return float3(dot(c.x.xyz, world) + c.x.w, dot(c.y.xyz, world) + c.y.w, dot(c.z.xyz, world) + c.z.w);
}

// Share of the way from the middle to the edge of a map. Beyond the far end of its box, a map
// knows nothing: everything there is flattened onto the end and would shade itself.
float cascade_edge(Cascade c, float3 world) {
    float3 q = cascade_place(c, world);
    float2 p = abs(q.xy * 2 - 1);
    return q.z <= 0 ? 2 : max(p.x, p.y);
}

// The finest map that covers a place. `noise` blends one into the next. -1 beyond all.
int choose_cascade(Shadows s, float3 world, float noise) {
    for (int i = 0; i < s.count.x; i++) {
        if (s.cascades[i].info.z > 0 && cascade_edge(s.cascades[i], world) < 0.96 - 0.12 * noise) return i;
    }
    return -1;
}

// Four texels at once: whether each is in front of `z`, blended by distance.
float compare_texels(Texture2DArray<float> maps, SamplerState s, float2 uv, int layer, float z, float size) {
    float4 d = maps.Gather(s, float3(uv, layer));
    float4 lit = select(d > z, float4(0), float4(1));
    float2 f = frac(uv * size - 0.5);
    return lerp(lerp(lit.w, lit.z, f.x), lerp(lit.x, lit.y, f.x), f.y);
}

// One plain lookup, for air and other soft things.
float sunlit_simple(Shadows s, Texture2DArray<float> maps, SamplerState linear_clamp, float3 world, int first) {
    for (int i = first; i < s.count.x; i++) {
        Cascade c = s.cascades[i];
        if (c.info.z <= 0 || cascade_edge(c, world) > 0.97) continue;
        float3 p = cascade_place(c, world);
        return compare_texels(maps, linear_clamp, p.xy, i, p.z + c.info.x * 2 / c.info.y, float(s.count.z));
    }
    return 1;
}
#endif
