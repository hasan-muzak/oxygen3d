// Many stiff things whose places live on the GPU; see engine/render/crowd.odin, which these match.
#ifndef OXYGEN_CROWD
#define OXYGEN_CROWD

static const uint  CHUNK      = 64;    // places in a chunk, all from the same cell
static const float CELL       = 64;    // width of a cell (m)
static const uint  MAX_LOTS   = 1024;  // of levels of detail of all shapes, whole ones and fading ones apart

// What the choice of the visible ones reads, and nothing else.
struct Chunk {
    int3   cell;
    uint   used;    // places up to the last one in use
    float3 middle;  // of a ball around all of it, from the middle of the cell
    float  radius;
};

struct Placed {
    float3 at;      // from the middle of the cell (m)
    uint   kind;    // low 12 bits: shape plus one, 0 for a free place; then the flags below
    uint2  turn;    // quaternion, four 16-bit numbers
    uint   wide;    // stretch in x and y, two 16-bit floats; may be negative
    uint   more;    // stretch in z, and the group it can be drawn with from far away
};

static const uint NO_SHADOW = 1u << 12, NO_PROBE = 1u << 13, MOVES = 1u << 14, STANDS_FOR_ALL = 1u << 15;

struct Paint {
    uint2  color;   // rgb and roughness, 16-bit floats
    uint   info;    // as Body.info.w in things_common.slang
    uint   unused;
    float4 own;
};

struct Shape {
    float4 ball;    // around it, in metres of the model
    uint   first;   // lot of its finest level
    uint   levels;
    float  reach;   // it is not drawn from farther away than this (m); 0 for no limit
    uint   unused;
    float4 errors[2];  // how far each level is from the finest at most, in metres of the model
};

// Things far away are drawn as one shape for all of them. The members and that shape decide with the same numbers.
struct Group {
    int3   cell;
    float  error;   // of the shape that stands for all (m)
    float3 middle;
    float  radius;
};

// Where the camera is, in cells.
struct Crowd_Eye {
    int4   cell;         // w: number of chunks
    float4 spot;         // from the middle of its cell; w: 1 when places of the last frame are known
    int4   cell_before;  // in the last frame
    float4 spot_before;
};

struct Lot {
    uint lot, first_index, index_count, more;  // more: level of detail, and in the first one also 256 times the number of lots
};

// Where the parts of the state begin.
static const uint COUNTS = 0, OFFSETS = MAX_LOTS, FILLED = 2 * MAX_LOTS, TOTAL = 3 * MAX_LOTS;
static const uint SORT_GROUPS = TOTAL + 1, CHUNK_GROUPS = TOTAL + 4;
static const uint SEEN_CHUNKS = TOTAL + 7;  // chunks that were looked into
static const uint TESTED = TOTAL + 8, OUTSIDE = TOTAL + 9, HIDDEN = TOTAL + 10, SMALL = TOTAL + 11, TRIANGLES = TOTAL + 12;
static const uint STATS = 13;               // of them from TOTAL on
static const uint STATE = 3 * MAX_LOTS + 16;

float3 from_cell(int3 cell, float3 at, int4 eye, float4 spot) { return float3(cell - eye.xyz) * CELL + (at - spot.xyz); }

float4 placed_turn(uint2 v) {
    return normalize(float4(int4(int(v.x << 16) >> 16, int(v.x) >> 16, int(v.y << 16) >> 16, int(v.y) >> 16)) / 32767.0);
}

float3 placed_stretch(Placed p) { return float3(f16tof32(p.wide), f16tof32(p.wide >> 16), f16tof32(p.more)); }

float3 turned(float4 q, float3 v) {
    float3 t = 2 * cross(q.xyz, v);
    return v + q.w * t + cross(q.xyz, t);
}
#endif
