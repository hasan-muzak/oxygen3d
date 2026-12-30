// Finds what a view can see, picks levels of detail and writes the draws.
#include "scatter_common.slang"

struct Look {
    float4 planes[5]; // inside where dot(xyz, camera-relative position) + w > 0
    float4 info;      // x: height on the screen of 1 m at 1 m, y: number of cells, z: finest level to use, w: lowest thing worth drawing (m)
    float4 most;      // x: instances there is room for
};

ConstantBuffer<Look>           look;
ConstantBuffer<Grid_Set>       grids;
StructuredBuffer<uint>         slots;      // cells to look through
StructuredBuffer<float4>       centers;    // of every slot, relative to the camera
StructuredBuffer<Instance>     instances;
StructuredBuffer<Spread>       spreads;
StructuredBuffer<Draw>         draws;
RWStructuredBuffer<Atomic<uint>> state;
RWStructuredBuffer<uint2>      found;      // instance, then bucket and fade
RWStructuredBuffer<uint2>      list;       // the same sorted by bucket: instance and fade
RWStructuredBuffer<uint>       arguments;  // five per draw
RWStructuredBuffer<Atomic<uint>> near;     // scale over distance of the nearest one of each bucket

[shader("compute")]
[numthreads(64, 1, 1)]
void start(uint3 id : SV_DispatchThreadID) {
    if (id.x < STATE) state[id.x].store(0);
}

void emit(uint instance, int bucket, uint fade, float close) {
    near[uint(bucket)].max(uint(min(close, 1000) * NEAR_STEPS));
    uint at = state[TOTAL].add(1);
    if (at >= uint(look.most.x)) return;
    found[at] = uint2(instance, uint(bucket) | fade << 16);
    state[COUNTS + uint(bucket)].add(1);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void select_visible(uint3 id : SV_DispatchThreadID) {
    uint cell = id.x / CELL_SPOTS;
    if (cell >= uint(look.info.y)) return;
    uint slot = slots[cell];
    uint at = slot * CELL_SPOTS + id.x % CELL_SPOTS;
    Instance o = instances[at];
    if (o.place.w <= 0) return;
    Spread s = spreads[o.info & 255u];

    float  tall = s.size.x * o.place.w;
    if (max(tall, s.size.y * o.place.w * 2) < look.info.w) return;
    float3 middle = centers[slot].xyz + o.place.xyz + rotate(unpack_turn(o.turn), float3(0, tall * 0.5, 0));
    float  radius = length(float2(tall * 0.5, s.size.y * o.place.w));
    for (int i = 0; i < 5; i++) if (dot(look.planes[i].xyz, middle) + look.planes[i].w < -radius) return;

    // Fewer with distance, until none are left where the grid ends.
    float d = max(length(middle) - radius * 0.5, 0.1);
    float2 reach = grids.reach[int(s.chance.y)].xy;
    float keep = min(1, pow(reach.y / d, 1.2)) * saturate((reach.x - d) / (0.2 * reach.x));
    // The last ones get smaller until they are gone. Whoever stands still would see through half transparent ones for ever.
    float grown = saturate((keep * (1 + 1 / 12.0) - random_of(o.info)) * 12);
    if (grown < 0.03) return;

    float close = o.place.w / max(length(middle) - radius, 0.3);
    float screen = tall / d * look.info.x;
    int   level = 0, finest = min(int(look.info.z), s.levels.y - 1);
    while (level < s.levels.y - 1 && screen < s.steps[level]) level++;
    if (level <= finest) {
        emit(at, s.levels.x + finest, pack_fade(1, false, grown), close);
        return;
    }
    if (screen < s.steps[level - 1] && screen > s.steps[level - 1] * 0.88) {
        float finer = (screen / s.steps[level - 1] - 0.88) / 0.12;
        emit(at, s.levels.x + level - 1, pack_fade(finer, false, grown), close);
        emit(at, s.levels.x + level, pack_fade(1 - finer, true, grown), close);
        return;
    }
    emit(at, s.levels.x + level, pack_fade(1, false, grown), close);
}

[shader("compute")]
[numthreads(1, 1, 1)]
void arrange() {
    uint sum = 0;
    for (uint b = 0; b < MAX_BUCKETS; b++) {
        state[OFFSETS + b].store(sum);
        sum += state[COUNTS + b].load();
    }
    state[GROUPS].store((sum + 63) / 64);
    state[GROUPS + 1].store(1);
    state[GROUPS + 2].store(1);
    uint count = draws[0].unused.x;
    for (uint i = 0; i < count; i++) {
        Draw d = draws[i];
        arguments[i * 5] = d.index_count;
        arguments[i * 5 + 1] = state[COUNTS + d.bucket].load();
        arguments[i * 5 + 2] = d.first_index;
        arguments[i * 5 + 3] = 0;
        arguments[i * 5 + 4] = 0;
    }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void sort(uint3 id : SV_DispatchThreadID) {
    if (id.x >= min(state[TOTAL].load(), uint(look.most.x))) return;
    uint2 f = found[id.x];
    uint  bucket = f.y & 0xffffu;
    list[state[OFFSETS + bucket].load() + state[FILLED + bucket].add(1)] = uint2(f.x, f.y >> 16);
}
