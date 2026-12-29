// Lowest and highest shadow depth around each tile of texels.
#include "shadow_common.slang"

struct Slice {
    uint4 index;
};

ConstantBuffer<Slice>    slice;
Texture2DArray<float>    map;
Texture2DArray<float2>   tiles;
RWTexture2DArray<float2> output;

[shader("compute")]
[numthreads(8, 8, 1)]
void reduce(uint3 id : SV_DispatchThreadID) {
    float2 r = float2(1e9, -1e9);
    for (int y = 0; y < TILE; y++) {
        for (int x = 0; x < TILE; x++) {
            float d = map.Load(int4(int2(id.xy) * TILE + int2(x, y), slice.index.x, 0));
            r = float2(min(r.x, d), max(r.y, d));
        }
    }
    output[uint3(id.xy, slice.index.x)] = r;
}

// Widens each tile by the largest filter radius.
[shader("compute")]
[numthreads(8, 8, 1)]
void widen(uint3 id : SV_DispatchThreadID) {
    const int REACH = (int(MAX_BLUR) + TILE - 1) / TILE;
    float2 r = float2(1e9, -1e9);
    for (int y = -REACH; y <= REACH; y++) {
        for (int x = -REACH; x <= REACH; x++) {
            int2 t = clamp(int2(id.xy) + int2(x, y), 0, TILES - 1);
            float2 v = tiles.Load(int4(t, slice.index.x, 0));
            r = float2(min(r.x, v.x), max(r.y, v.y));
        }
    }
    output[uint3(id.xy, slice.index.x)] = r;
}
