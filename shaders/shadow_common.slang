// Cascaded sun shadows with penumbrae from the real size of the sun.
#ifndef OXYGEN_SHADOW
#define OXYGEN_SHADOW
#include "common.slang"

static const int   CASCADES = 6;
static const float SHADOW_SIZE = 2048;
static const float PENUMBRA = 0.00935;    // penumbra width per metre between blocker and receiver
static const float MAX_BLUR = 20;         // widest filter radius in texels
static const int   TILE = 8;              // texels per tile of the range map
static const int   TILES = 256;
// Distance bands overlap: the same blocker is a little nearer in one cascade
// than in the next, and would otherwise fall between the two.
static const float OVERLAP = 0.8;
static const float SHARP = 2 / PENUMBRA;  // blockers closer than this many texels cast a sharp edge

// Must match Cascade in engine/render/shadows.odin.
struct Cascade {
    float4 x;     // shadow map u = dot(xyz, camera-relative position) + w
    float4 y;     // shadow map v
    float4 z;     // depth, 1 is closest to the sun
    float4 info;  // x: texel size (m), y: metres per unit of depth, z: depth of the end nearest the sun that receives shadows
};

struct Shadows {
    Cascade cascade[CASCADES];
};

float3 to_cascade(Cascade c, float3 p) {
    return float3(dot(c.x.xyz, p) + c.x.w, dot(c.y.xyz, p) + c.y.w, dot(c.z.xyz, p) + c.z.w);
}

// Depth difference in metres to the blocker stored nearest to the sun.
float blocker_distance(Texture2DArray<float> map, Cascade c, int slice, float3 uvz, float2 offset) {
    int2 texel = int2(clamp(uvz.xy * SHADOW_SIZE + offset, 0.0, SHADOW_SIZE - 1));
    return (map.Load(int4(texel, slice, 0)) - uvz.z) * c.info.y;
}

// The same for blockers close by, measured from the receiver's own slope. The map
// stores one depth per texel, so without this a slope would shadow itself, or
// need a bias so large that light leaks onto slopes the sun only grazes.
float close_blocker(Texture2DArray<float> map, Cascade c, int slice, float3 uvz, float2 offset, float2 slope) {
    float2 at = uvz.xy * SHADOW_SIZE;
    int2 texel = int2(clamp(at + offset, 0.0, SHADOW_SIZE - 1));
    return (map.Load(int4(texel, slice, 0)) - uvz.z) * c.info.y - dot(slope, float2(texel) + 0.5 - at);
}

float2 disk(int i, int count, float angle) {
    float r = sqrt((i + 0.5) / count), a = i * 2.39996323 + angle;
    return r * float2(cos(a), sin(a));
}

// 1 in full sun, 0 in full shadow.
//
// Each cascade can only blur so far, so it handles the blockers whose penumbra
// fits, and leaves the ones farther away to the next, coarser cascade. `range`
// holds the lowest and highest depth within reach of the widest filter, which
// settles most pixels with one read.
//
// The map only knows the blocker nearest to the sun. Where the edge of a far
// mountain passes over a near one, some samples see the first and some the
// second. So a cascade only looks at its own blockers to decide whether and how
// far to blur, but then every blocked sample counts, whoever it belongs to.
float sun_shadow(Texture2DArray<float> map, Texture2DArray<float2> range, Shadows s,
                 float3 world, float3 normal, float3 sun, float noise) {
    float light = 1;
    float nearest = 0;
    bool  first = true;
    float angle = noise * 2 * PI;
    float facing = max(dot(normal, sun), 0.1);
    for (int i = 0; i < CASCADES; i++) {
        Cascade c = s.cascade[i];
        float texel = c.info.x;
        float3 uvz = to_cascade(c, world + (normal * 0.4 + sun * 0.4) * texel);
        float edge = max(abs(uvz.x - 0.5), abs(uvz.y - 0.5));
        if (edge > 0.485 - 0.04 * noise) continue; // noise hides the seam between cascades
        // Along the light it only reaches so far as well. Ground beyond that lacks
        // the blockers around it here, and belongs to a wider cascade.
        if (uvz.z < 0.01 * c.info.z || uvz.z > 0.99 * c.info.z) continue;

        // Metres towards the sun per texel, along the receiver's plane.
        float2 slope = -float2(dot(normal, c.x.xyz), dot(normal, c.y.xyz)) * (SHADOW_SIZE * texel * texel / facing);
        float farthest = i == CASCADES - 1 ? 1e9 : 2 * MAX_BLUR * texel / PENUMBRA;
        float2 near_far = (range.Load(int4(int2(uvz.xy * TILES), i, 0)) - uvz.z) * c.info.y;
        if (near_far.x > 0 && near_far.y < farthest) return 0;

        if (first && near_far.y > 0) {
            // Close blockers: the penumbra is under a texel wide.
            const int TAPS = 4;
            float lit = 0;
            bool close = false;
            for (int k = 0; k < TAPS; k++) {
                float d = close_blocker(map, c, i, uvz, disk(k, TAPS, angle), slope);
                lit += d > 0 ? 0 : 1;
                close = close || (d > 0 && d < SHARP * texel);
            }
            if (close) light = lit / TAPS;
            if (light <= 0) return 0;
        }
        nearest = max(nearest, OVERLAP * SHARP * texel);

        if (near_far.y > nearest) {
            const int SEARCH = 8, TAPS = 12;
            float sum = 0, found = 0;
            for (int k = 0; k < SEARCH; k++) {
                // Closer to the middle than an even disk: blockers whose penumbra
                // is only a few texels wide have to be found as well.
                float2 o = disk(k, SEARCH, angle);
                o *= dot(o, o) * MAX_BLUR;
                float d = blocker_distance(map, c, i, uvz, o);
                // A tap to the side only counts if its penumbra reaches back here.
                if (d > nearest && d < farthest && length(o) * texel < 0.5 * PENUMBRA * d + texel) { sum += d; found += 1; }
            }
            if (found > 0) {
                float radius = clamp(0.5 * PENUMBRA * sum / found / texel, 1.0, MAX_BLUR);
                float lit = 0;
                for (int k = 0; k < TAPS; k++) {
                    float2 o = disk(k, TAPS, angle) * radius;
                    // The ground around the receiver bends, so allow for more farther out.
                    lit += close_blocker(map, c, i, uvz, o, slope) > (1 + length(o)) * texel ? 0 : 1;
                }
                light = min(light, lit / TAPS);
                if (light <= 0) return 0;
            }
        }
        nearest = OVERLAP * farthest;
        first = false;
    }
    return light;
}

#endif
