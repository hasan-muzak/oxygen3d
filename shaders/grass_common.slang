// Grass around the camera. It has no memory: every frame the GPU makes it anew from the patches of ground that are drawn, always the
// same blade at the same place. See engine/render/grass.odin.
#ifndef OXYGEN_GRASS
#define OXYGEN_GRASS

static const uint GRASS_CELLS = 32;    // along a patch of level 16; a cell is 4.8 m wide
static const uint GRASS_BATCH = 64;    // blades that one group makes
static const uint GRASS_LEVELS = 3;    // of detail

// Counters in `state`, for GRASS_LEVELS levels each where it says so.
static const uint BATCHES = 0;         // and the other two numbers of an indirect dispatch
static const uint BLADES = 4;          // of each level
static const uint CELLS_SEEN = 8;
static const uint CELLS_HIDDEN = 9;    // behind the ground
static const uint GRASS_STATE = 16;

// Must match Grass_Kind in engine/render/grass.odin. One for each layer of the ground.
struct Grass_Kind {
    float4 shape;  // x: blades on a square metre, yz: height from and to (m), w: width (m)
    float4 tip;    // rgb: colour, w: how much of it is dry straw
    float4 root;   // rgb: colour, w: stiffness, 1 as usual
};

// Must match Grass_Numbers in engine/render/grass.odin.
struct Grass_Numbers {
    float4     planes[5];  // through the camera, pointing inwards
    float4     look;       // x: how far it reaches (m), y: from where it gets thinner (m), z: density, w: height
    float4     most;       // xyz: blades there is room for in each level, w: batches
    float4     steps;      // xy: where the levels change (m), z: densest of all kinds, w: number of patches
    float4     hills;      // x: 1 when they hide what is behind them
    Grass_Kind kinds[8];
};

struct Grass_Batch {
    uint patch;  // number in the bits from 20 on, then the cell: 5 bits each for x and y, then the number of the batch
};

// 28 bytes.
struct Blade {
    float3 foot;    // relative to the camera
    uint   shape;   // 8 bits each: direction it faces, height (of 1.6 m), width (of 8 cm), how far it hangs over
    uint   look;    // kind in 3 bits, 5 bits own number, 8 bits sky it sees, 16 bits normal of the ground
    uint   land;    // rgb: square root of the colour of the ground, a: how much of that it takes
    uint   wind;    // two halves: how fast it blows there now, and in the last frame (m/s)
};

uint grass_hash(int2 cell, int face, uint seed) {
    uint h = uint(cell.x) * 0x8da6b343u ^ uint(cell.y) * 0xd8163841u ^ uint(face) * 0xcb1ab31fu ^ seed * 0x9e3779b9u;
    h ^= h >> 15; h *= 0x2c1b3c6du;
    h ^= h >> 12; h *= 0x297a2d39u;
    return h ^ (h >> 15);
}

float2 two_of(uint h) { return float2(h & 0xffffu, h >> 16) / 65536.0; }

uint next_hash(uint h) {
    h = h * 1664525u + 1013904223u;
    h ^= h >> 16; h *= 0x7feb352du;
    return h ^ (h >> 15);
}

float2 to_octahedron(float3 n) {
    n /= abs(n.x) + abs(n.y) + abs(n.z);
    float2 fold = (1 - abs(n.yx)) * select(n.xy >= 0, float2(1), float2(-1));
    return n.z >= 0 ? n.xy : fold;
}

#endif
