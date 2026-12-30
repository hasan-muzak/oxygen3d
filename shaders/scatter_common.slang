// Models spread over the ground; see engine/render/scatter.odin.
#ifndef OXYGEN_SCATTER
#define OXYGEN_SCATTER
#include "common.slang"

static const uint CELL_SPOTS  = 256;     // instances per cell, on 16 x 16 places
static const uint MAX_BUCKETS = 256;     // levels of detail of all models

// These match engine/render/scatter.odin.
struct Instance {
    float4 place;    // xyz: from the middle of the cell (m), w: scale, 0 where nothing stands
    uint2  turn;     // quaternion, four 16-bit numbers
    uint   info;     // low byte: spread, the rest: a random number
    float  shelter;  // how dense the forest around it is
};

struct Spread {
    float4 size;     // x: height, y: half the width, z: depth below the ground (m), w: share of the slope it follows
    float4 chance;   // x: share of the places, y: grid, zw: scale from and to
    float4 steps;    // height on the screen down to which each level of detail is used
    int4   levels;   // x: first bucket, y: number of levels, z: how much it grows in clumps, in percent
    float4 ramps[4]; // the first six inputs of material.slang
};

struct Grid_Set {
    float4 reach[4]; // per grid. x: distance where the last one goes, y: where they start to thin out (m)
};

// One part of one level of detail; the last buffer of every draw.
struct Draw {
    uint  bucket;
    int   layer;       // pictures
    int   second;      // pictures that take over where alpha says so, or -1
    float cutoff;      // 0 for solid things
    uint  first_index;
    uint  index_count;
    uint  count;       // of all draws, in the first
    uint  tiles;       // of a picture from all sides, see impostor.slang; 0 for a mesh
};

struct Vertex {
    float x, y, z;
    uint  normal;
    float2 uv, uv2;
};

// Where the parts of the state buffer begin.
static const uint COUNTS  = 0;
static const uint OFFSETS = MAX_BUCKETS;
static const uint FILLED  = 2 * MAX_BUCKETS;
static const uint TOTAL   = 3 * MAX_BUCKETS;      // number found
static const uint GROUPS  = 3 * MAX_BUCKETS + 1;  // for the indirect dispatch
static const uint STATE   = 3 * MAX_BUCKETS + 4;

static const float NEAR_STEPS = 65536;  // of the numbers that say how near things come; see mips.odin

float4 unpack_turn(uint2 v) {
    int4 i = int4(int(v.x << 16) >> 16, int(v.x) >> 16, int(v.y << 16) >> 16, int(v.y) >> 16);
    return normalize(float4(i) / 32767.0);
}

uint2 pack_turn(float4 q) {
    int4 i = int4(round(clamp(q, -1.0, 1.0) * 32767.0));
    return uint2(uint(i.x & 0xffff) | uint(i.y & 0xffff) << 16, uint(i.z & 0xffff) | uint(i.w & 0xffff) << 16);
}

float3 rotate(float4 q, float3 v) {
    float3 t = 2 * cross(q.xyz, v);
    return v + q.w * t + cross(q.xyz, t);
}

float4 combine(float4 a, float4 b) {
    return float4(a.w * b.xyz + b.w * a.xyz + cross(a.xyz, b.xyz), a.w * b.w - dot(a.xyz, b.xyz));
}

float random_of(uint info) {
    return float(info >> 8) / 16777216.0;
}

// An instance chosen for a view: its number, how much of it shows, and how much of its size it has. Two levels
// of detail that change over cover each other's holes.
uint pack_fade(float fade, bool holes, float grown) {
    return uint(saturate(fade) * 255 + 0.5) | (holes ? 256u : 0u) | uint(saturate(grown) * 127 + 0.5) << 9;
}

float grown_of(uint fade) { return float(fade >> 9 & 127u) / 127; }
#endif
