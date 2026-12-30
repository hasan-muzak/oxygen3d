// Finds which of a crowd a view sees, chooses their levels of detail and writes the draws. First whole chunks are looked at, then the
// places in those that are left. With LATE it also asks the depth of this frame what is hidden behind something, and
// remembers who was seen: the next frame draws those first.
#include "common.slang"
#include "crowd_common.slang"

struct Look {
    float4 planes[6];  // inside where dot(xyz, place relative to the camera) + w > 0
    float4 info;       // x: pixels of 1 m at 1 m, y: error that may show (pixels), z: error that may be there anyway (m), w: smallest thing (pixels)
    float4 sizes;      // x: instances there is room for, y: smallest thing (m), z: how much coarser than for the picture, w: pixels a plane is moved out
    uint4  kinds;      // x: flags it must have, y: flags it must not have, z: 1 for levels without fading, w: 1 for those seen last time, 2 for the rest
};

ConstantBuffer<Look>             look;
ConstantBuffer<Crowd_Eye>        eye;
StructuredBuffer<Chunk>          chunks;
StructuredBuffer<Placed>         placed;
StructuredBuffer<Shape>          shapes;
StructuredBuffer<Group>          flocks;
StructuredBuffer<Lot>            lots;
RWStructuredBuffer<Atomic<uint>> state;
RWStructuredBuffer<uint>         chosen;     // chunks to look into
RWStructuredBuffer<uint2>        found;      // place, then lot and fade
RWStructuredBuffer<uint2>        list;       // the same sorted by lot: place and fade
RWStructuredBuffer<uint>         arguments;  // five per lot
StructuredBuffer<uint>           seen;       // two words of bits for each chunk, from some frames ago
RWStructuredBuffer<uint>         seen_now;   // the same for this frame
#if LATE
ConstantBuffer<Frame>            frame;
Texture2D<float>                 farthest;   // depth, see farthest.slang
#endif

[shader("compute")]
[numthreads(64, 1, 1)]
void start(uint3 id : SV_DispatchThreadID) {
    if (id.x < STATE) state[id.x].store(id.x == CHUNK_GROUPS + 1 || id.x == CHUNK_GROUPS + 2 ? 1 : 0);
}

bool outside(float3 middle, float radius) {
    // The picture is shifted by a part of a pixel, so its edge moves by as much.
    float far = radius + length(middle) * look.sizes.w;
    for (int i = 0; i < 6; i++) if (dot(look.planes[i].xyz, middle) + look.planes[i].w < -far) return true;
    return false;
}

#if LATE
// Whether everything in a ball lies behind what is already drawn. Any doubt means no.
bool hidden(float3 middle, float radius) {
    float4 m = mul(frame.view_proj, float4(middle, 1));
    // The box around the ball, seen through the matrix.
    float4 x = float4(frame.view_proj[0].x, frame.view_proj[1].x, 0, frame.view_proj[3].x) * radius;
    float4 y = float4(frame.view_proj[0].y, frame.view_proj[1].y, 0, frame.view_proj[3].y) * radius;
    float4 z = float4(frame.view_proj[0].z, frame.view_proj[1].z, 0, frame.view_proj[3].z) * radius;
    float  nearest = m.w - length(frame.view_proj[3].xyz) * radius;
    if (nearest <= frame.view.y * 2) return false;  // reaches the camera
    float2 low = 1e9, high = -1e9;
    for (int i = 0; i < 8; i++) {
        float4 c = m + ((i & 1) != 0 ? x : -x) + ((i & 2) != 0 ? y : -y) + ((i & 4) != 0 ? z : -z);
        if (c.w <= frame.view.y) return false;
        low = min(low, c.xy / c.w);
        high = max(high, c.xy / c.w);
    }
    float2 size = float2(frame.size.xy);
    int2 a = int2(clamp(float2(low.x + 1, 1 - high.y) * 0.5 * size - 1, 0, size - 1)) >> 1;
    int2 b = int2(clamp(float2(high.x + 1, 1 - low.y) * 0.5 * size + 1, 0, size - 1)) >> 1;
    uint w, h, levels;
    farthest.GetDimensions(0, w, h, levels);
    int level = 0;
    while (any((b >> level) - (a >> level) > 1)) level++;
    if (level >= int(levels)) return false;
    // Where a size is odd, the last texel also stands for what is left over.
    int2 last = max(int2(w, h) >> level, 1) - 1;
    a = min(a >> level, last);
    b = min(b >> level, last);
    float behind = min(min(farthest.Load(int3(a, level)), farthest.Load(int3(b, level))), min(farthest.Load(int3(a.x, b.y, level)), farthest.Load(int3(b.x, a.y, level))));
    return frame.view.y / nearest < behind;
}
#endif

[shader("compute")]
[numthreads(64, 1, 1)]
void look_at_chunks(uint3 id : SV_DispatchThreadID) {
    if (id.x >= uint(eye.cell.w)) return;
    Chunk c = chunks[id.x];
    if (c.used == 0) return;
#if !LATE
    if (look.kinds.w == 1 && (seen[id.x * 2] | seen[id.x * 2 + 1]) == 0) return;
#endif
    float3 middle = from_cell(c.cell, c.middle, eye.cell, eye.spot);
    bool gone = outside(middle, c.radius);
#if LATE
    bool behind = !gone && hidden(middle, c.radius);
    if (gone || behind) {
        seen_now[id.x * 2] = 0;
        seen_now[id.x * 2 + 1] = 0;
        state[behind ? HIDDEN : OUTSIDE].add(c.used);
        return;
    }
#else
    if (gone) { state[OUTSIDE].add(c.used); return; }
#endif
    chosen[state[CHUNK_GROUPS].add(1)] = id.x;
}

groupshared Atomic<uint> own_count, own_outside, own_hidden, own_small, own_seen[2];
groupshared uint2        own_found[CHUNK * 2];
groupshared uint         own_first;

void emit(uint place, uint lot, float fade, bool holes) {
    own_found[own_count.add(1)] = uint2(place, lot | (uint(saturate(fade) * 255 + 0.5) | (holes ? 256u : 0u)) << 16);
}

// How much of something with this error may be seen: 0 while it shows too much of it, 1 when it does not matter any more.
float may_stand(float error, float distance) {
    float allowed = max(look.info.z, look.info.y * look.sizes.z * distance / look.info.x), share = error / allowed;
    return look.kinds.z != 0 ? (share < 1 ? 1 : 0) : saturate((1 - share) / 0.15);
}

void look_at(uint chunk, uint index) {
    Chunk  c = chunks[chunk];
    uint   place = chunk * CHUNK + index;
    Placed p = placed[place];
    if (index >= c.used || (p.kind & 4095u) == 0) return;
    if ((p.kind & look.kinds.x) != look.kinds.x || (p.kind & look.kinds.y) != 0) return;
    Shape  s = shapes[(p.kind & 4095u) - 1];
    float3 stretch = placed_stretch(p);
    float  size = max(abs(stretch.x), max(abs(stretch.y), abs(stretch.z))), radius = s.ball.w * size;
    float3 middle = from_cell(c.cell, p.at + turned(placed_turn(p.turn), s.ball.xyz * stretch), eye.cell, eye.spot);
    if (outside(middle, radius)) { own_outside.add(1); return; }
    float distance = max(length(middle) - radius, 0.05);
    // Thinner than a part of a pixel, and out of reach.
    float shown = look.info.w > 0 ? saturate(2 * radius / distance * look.info.x / look.info.w - 1) : 1;
    if (s.reach > 0) shown *= saturate((s.reach - distance) / (0.1 * s.reach));
    if (radius * 2 < look.sizes.y) shown = 0;
    if (look.kinds.z != 0) shown = shown > 0.5 ? 1 : 0;
    // The shape that stands for the whole group takes over where its own error does not show.
    uint flock = p.more >> 16;
    bool stands = (p.kind & STANDS_FOR_ALL) != 0;
    if (flock != 0) {
        Group g = flocks[flock - 1];
        float3 there = from_cell(g.cell, g.middle, eye.cell, eye.spot);
        float  together = may_stand(g.error, max(length(there) - g.radius, 0.05));
        shown *= stands ? together : 1 - together;
    }
    if (shown <= 0) { own_small.add(1); return; }
#if LATE
    if (hidden(middle, radius)) { own_hidden.add(1); return; }
    own_seen[index >> 5].or(1u << (index & 31));
    if ((seen[chunk * 2 + (index >> 5)] & (1u << (index & 31))) != 0) return;  // drawn already
#else
    if (look.kinds.w == 1 && (seen[chunk * 2 + (index >> 5)] & (1u << (index & 31))) == 0) return;
#endif
    for (int level = int(s.levels) - 1; level >= 0; level--) {
        float share = level == 0 ? 1 : may_stand(s.errors[level >> 2][level & 3] * size, distance);
        if (share <= 0) continue;
        uint lot = s.first + uint(level);
        if (share >= 1) {
            if (shown >= 1) emit(place, lot, 1, false);
            else emit(place, lot + MAX_LOTS / 2, shown, stands);  // fills the holes the members leave
            return;
        }
        // Two levels share the pixels until the finer one is not needed any more.
        emit(place, lot + MAX_LOTS / 2, share * shown, true);
        emit(place, lot - 1 + MAX_LOTS / 2, (1 - share) * shown, false);
        return;
    }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void look_at_places(uint3 group : SV_GroupID, uint index : SV_GroupIndex) {
    if (index == 0) {
        own_count.store(0); own_outside.store(0); own_hidden.store(0); own_small.store(0);
        own_seen[0].store(0); own_seen[1].store(0);
    }
    GroupMemoryBarrierWithGroupSync();
    uint chunk = chosen[group.x];
    look_at(chunk, index);
    GroupMemoryBarrierWithGroupSync();
    uint count = own_count.load();
    if (index == 0) {
        own_first = count > 0 ? state[TOTAL].add(count) : 0;
        state[TESTED].add(chunks[chunk].used);
        uint n = own_outside.load(); if (n > 0) state[OUTSIDE].add(n);
        n = own_hidden.load(); if (n > 0) state[HIDDEN].add(n);
        n = own_small.load(); if (n > 0) state[SMALL].add(n);
#if LATE
        seen_now[chunk * 2] = own_seen[0].load();
        seen_now[chunk * 2 + 1] = own_seen[1].load();
#endif
    }
    GroupMemoryBarrierWithGroupSync();
    for (uint i = index; i < count; i += CHUNK) {
        uint at = own_first + i;
        if (at >= uint(look.sizes.x)) return;  // told in the numbers, and there is more room in the next frames
        found[at] = own_found[i];
        state[COUNTS + (own_found[i].y & 0xffffu)].add(1);
    }
}

[shader("compute")]
[numthreads(1, 1, 1)]
void arrange() {
    uint sum = 0, count = lots[0].more >> 8;  // only those that shapes use, or this would be most of the work
    for (uint b = 0; b < count; b++) {
        uint lot = lots[b].lot;
        state[OFFSETS + lot].store(sum);
        sum += state[COUNTS + lot].load();
    }
    state[SORT_GROUPS].store((sum + 63) / 64);
    state[SORT_GROUPS + 1].store(1);
    state[SORT_GROUPS + 2].store(1);
    state[SEEN_CHUNKS].store(state[CHUNK_GROUPS].load());
    uint triangles = 0;
    for (uint i = 0; i < count; i++) {
        Lot l = lots[i];
        triangles += l.index_count / 3 * state[COUNTS + l.lot].load();
        arguments[i * 5] = l.index_count;
        arguments[i * 5 + 1] = state[COUNTS + l.lot].load();
        arguments[i * 5 + 2] = l.first_index;
        arguments[i * 5 + 3] = 0;
        arguments[i * 5 + 4] = 0;
    }
    state[TRIANGLES].store(triangles);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void sort(uint3 id : SV_DispatchThreadID) {
    if (id.x >= min(state[TOTAL].load(), uint(look.sizes.x))) return;
    uint2 f = found[id.x];
    uint  lot = f.y & 0xffffu;
    list[state[OFFSETS + lot].load() + state[FILLED + lot].add(1)] = uint2(f.x, f.y >> 16);
}
