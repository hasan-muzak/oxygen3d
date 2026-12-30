// The layers of the ground, mixed once and kept: pages of a plane that touches the planet, drawn from above when they are
// first seen; see engine/render/ground_pages.odin. What binds follows whatever was declared before it was included.

// Must match Ground_Numbers in engine/render/ground_pages.odin.
struct Ground_Numbers {
    float4 info;               // x: levels to be off by, y: pixels that one metre at 1 m covers, z: noise step for wishes, w: pages along a layer of the pool
    float4 levels[12];         // xy: the camera, in pages, starting again every GROUND_AROUND, z: pages in a metre
};
ConstantBuffer<Ground_Numbers>   ground_numbers;
StructuredBuffer<uint>           ground_table;   // place in the pool + 1, or 0
#if WISH
RWStructuredBuffer<Atomic<uint>> ground_wishes;  // a bit for every entry of the table
#else
Texture2DArray<float4>           ground_colors;  // against the mean of the layers there: square root of an eighth of that
Texture2DArray<float2>           ground_bumps;   // see bump_axes
Texture2DArray<float2>           ground_rest;    // roughness, occlusion
#endif

static const int   GROUND_LEVELS = 12;  // GROUND_LEVELS in ground_pages.odin
static const int   GROUND_AROUND = 64;  // pages of a level in each direction, a power of two. GROUND_AROUND there
static const float GROUND_PAGE = 128;   // pixels without the border
static const float GROUND_SIDE = 136;   // and with it

struct Ground_Spot {
    float3 place;
    float2 gx, gy;
    bool   there;
};

// `p` lies on the plane, relative to the camera.
Ground_Spot find_ground(float2 p, float2 px, float2 py, float noise) {
    Ground_Spot o = {float3(0), float2(0), float2(0), false};
    // As in find_page. Between two levels, one is taken by chance, which the filter over time mixes.
    float a = dot(px, px), b = dot(py, py);
    float texel = ground_numbers.levels[0].z * GROUND_PAGE;
    float level = 0.5 * log2(max(max(min(a, b), max(a, b) / 16) * texel * texel, 1e-12)) + ground_numbers.info.x;
#if WISH
    level -= 3;  // a pixel stands for 8
#endif
    int l = int(floor(max(level, 0) + 0.25 + 0.5 * noise));
    // Coarser ones stand in for what is not there yet.
    for (l = min(l, GROUND_LEVELS - 1); l < GROUND_LEVELS; l++) {
        float4 n = ground_numbers.levels[l];
        float2 q = p * n.z;
        if (any(abs(q) > float(GROUND_AROUND / 2 - 2))) continue;
        q += n.xy;
        int2 cell = int2(floor(q));
        uint number = uint((l * GROUND_AROUND + (cell.y & (GROUND_AROUND - 1))) * GROUND_AROUND + (cell.x & (GROUND_AROUND - 1)));
#if WISH
        ground_wishes[number >> 5].or(1u << (number & 31));
        o.there = true;
        return o;
#else
        uint slot = ground_table[number];
        if (slot == 0) continue;
        slot -= 1;
        uint  side = uint(ground_numbers.info.w);
        float whole = float(side) * GROUND_SIDE;
        float2 at = float2(slot % side, slot / side % side) * GROUND_SIDE + 4 + (q - float2(cell)) * GROUND_PAGE;
        o.place = float3(at / whole, float(slot / (side * side)));
        o.gx = px * n.z * GROUND_PAGE / whole;
        o.gy = py * n.z * GROUND_PAGE / whole;
        o.there = true;
        return o;
#endif
    }
    return o;
}
