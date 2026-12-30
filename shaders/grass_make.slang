// Looks through the ground that is drawn, cell by cell, and makes the blades that can be seen.
#include "common.slang"
#include "planet.slang"
#include "grass_common.slang"
#include "wind.slang"

ConstantBuffer<Frame>            frame;
ConstantBuffer<Grass_Numbers>    k;
StructuredBuffer<Patch>          patches;
StructuredBuffer<int4>           nodes;      // of each patch: its place in the quadtree. x, y, level
RWStructuredBuffer<Atomic<uint>> state;
RWStructuredBuffer<uint>         batches;
RWStructuredBuffer<Blade>        blades;     // one level after the other
RWStructuredBuffer<uint>         arguments;  // five for each level
Texture2DArray<float2>           heights;
Texture2DArray<float4>           normals;
Texture2DArray<float4>           albedos;
Texture2DArray<float4>           weights_low;
Texture2DArray<float4>           weights_high;
SamplerState                     linear_clamp;

static const uint INDICES[GRASS_LEVELS] = {39, 15, 3};

[shader("compute")]
[numthreads(16, 1, 1)]
void start(uint3 id : SV_DispatchThreadID) { state[id.x].store(id.x == 1 || id.x == 2 ? 1 : 0); }

// How many cells lie along a patch: they are the same ones whatever its level.
uint cells_of(int level) { return GRASS_CELLS >> uint(max(level - 16, 0)); }

struct Ground_Point {
    float3 place;   // relative to the camera
    float3 up;
    float2 uv;      // in the pictures of the tile
};

// A point on the triangles that are drawn there.
Ground_Point ground_point(Patch q, float2 along) {
    Ground_Point o;
    float3 offset = patch_offset(q, along * 2 - 1);
    o.up = normalize(q.dir.xyz + offset);
    float3 sphere = q.center.xyz + offset * q.angles.w;
    float  distance = length(sphere + o.up * (frame.view.z - q.angles.w));
    float  morph = saturate((distance / q.center.w - 0.85) / 0.15);
    float2 g = along * float(QUADS);
    int2   c = min(int2(g), int(QUADS) - 1);
    float2 f = g - float2(c);
    float2 b = heights.Load(int4(c + int2(1, 0), q.info.y, 0)), d = heights.Load(int4(c + int2(0, 1), q.info.y, 0));
    float2 h;
    if (f.x + f.y < 1) {
        float2 a = heights.Load(int4(c, q.info.y, 0));
        h = a + (b - a) * f.x + (d - a) * f.y;
    } else {
        float2 e = heights.Load(int4(c + 1, q.info.y, 0));
        h = e + (d - e) * (1 - f.x) + (b - e) * (1 - f.y);
    }
    o.place = sphere + o.up * lerp(h.x, h.y, morph);
    o.uv = (along * float(TEXELS - 1) + 0.5) / float(TEXELS);
    return o;
}

// Share of the blades that stand at a distance. Those that stay get wider, so the ground is covered as before.
float share_at(float d) { return d <= k.look.y ? 1 : pow(k.look.y / d, 1.35); }

bool inside(float3 middle, float radius) {
    for (int i = 0; i < 5; i++) if (dot(k.planes[i].xyz, middle) + k.planes[i].w < -radius) return false;
    return true;
}

// Whether the ground hides a cell, with everything on it up to a height. Follows the lines from the camera to the tips over its corners
// and its middle, and asks how high the ground is below them. Any doubt means no.
bool behind_hill(Patch own, float2 along, float n, float tall, float radius) {
    static const int   LINES = 5, STEPS = 16;
    static const float MARGIN = 0.25;  // metres that the ground has to stand above the line
    float3 ends[LINES];
    for (int i = 0; i < LINES; i++) {
        Ground_Point p = ground_point(own, along + (i == 0 ? float2(0) : float2(i & 1, i >> 1 & 1) * 2 - 1) * 0.5 / n);
        ends[i] = p.place + p.up * tall;
    }
    float last = 1 - 2 * radius / length(ends[0]);  // the cell does not hide itself
    if (last <= 0) return false;
    uint open = (1u << LINES) - 1;
    for (uint j = 0; j < uint(k.steps.w) && open != 0; j++) {
        Patch  q = patches[j];
        // Straight axes are enough for so small a piece of the planet.
        float3 x = patch_offset(q, float2(1, 0)) * q.angles.w, y = patch_offset(q, float2(0, 1)) * q.angles.w;
        x -= q.dir.xyz * dot(x, q.dir.xyz);
        y -= q.dir.xyz * dot(y, q.dir.xyz);
        float xx = dot(x, x), xy = dot(x, y), yy = dot(y, y), scale = 1 / (xx * yy - xy * xy);
        for (int i = 0; i < LINES; i++) for (int s = 0; s < STEPS && (open >> i & 1) != 0; s++) {
            float3 at = ends[i] * (last * (float(s) + 0.5) / float(STEPS));
            float  a = dot(at - q.center.xyz, x), b = dot(at - q.center.xyz, y);
            float2 there = float2(a * yy - b * xy, b * xx - a * xy) * scale;
            if (any(abs(there) > 1)) continue;
            Ground_Point g = ground_point(q, there * 0.5 + 0.5);
            if (dot(g.place - at, g.up) > MARGIN) open &= ~(1u << i);
        }
    }
    return open == 0;
}

// One group for each patch and quarter of 8 x 8 cells.
[shader("compute")]
[numthreads(8, 8, 1)]
void find_cells(uint3 id : SV_DispatchThreadID) {
    if (id.z >= uint(k.steps.w)) return;
    Patch q = patches[id.z];
    uint  n = cells_of(nodes[id.z].z);
    if (any(id.xy >= n)) return;
    float2 along = (float2(id.xy) + 0.5) / float(n);
    Ground_Point p = ground_point(q, along);
    float radius = q.angles.z * q.angles.w / float(n) * 1.5 + 1.6 * k.look.w;
    float near = max(length(p.place) - radius, 0);
    if (near >= k.look.x || !inside(p.place, radius)) return;
    // Somewhere in it something has to grow.
    float most = 0, tall = 0;
    for (int i = 0; i < 5; i++) {
        float2 at = along + (i == 0 ? float2(0) : float2(i & 1, i >> 1 & 1) * 2 - 1) * 0.45 / float(n);
        float3 uvw = float3((at * float(TEXELS - 1) + 0.5) / float(TEXELS), q.info.y);
        float4 low = weights_low.SampleLevel(linear_clamp, uvw, 0), high = weights_high.SampleLevel(linear_clamp, uvw, 0);
        for (int j = 0; j < 8; j++) if ((j < 4 ? low[j] : high[j - 4]) > 0.02) {
            most = max(most, k.kinds[j].shape.x);
            tall = max(tall, k.kinds[j].shape.z);
        }
    }
    if (most <= 0) return;
    if (k.hills.x > 0 && behind_hill(q, along, float(n), tall * 1.1 * k.look.w, radius)) {
        state[CELLS_HIDDEN].add(1);
        return;
    }
    state[CELLS_SEEN].add(1);
    float wide = 2 * q.angles.z * q.angles.w / float(n);
    uint  count = (uint(wide * wide * k.steps.z * k.look.z * share_at(near)) + GRASS_BATCH) / GRASS_BATCH;
    count = min(count, 1024);
    uint  at = state[BATCHES].add(count);
    for (uint b = 0; b < count && at + b < uint(k.most.w); b++) batches[at + b] = id.z << 20 | id.x << 15 | id.y << 10 | b;
}

[shader("compute")]
[numthreads(1, 1, 1)]
void limit() { state[BATCHES].min(uint(k.most.w)); }

[shader("compute")]
[numthreads(GRASS_BATCH, 1, 1)]
void make_blades(uint3 group : SV_GroupID, uint one : SV_GroupIndex) {
    uint  batch = batches[group.x];
    uint  number = batch >> 20;
    Patch q = patches[number];
    int4  node = nodes[number];
    int   n = int(cells_of(node.z));
    int2  cell = int2(batch >> 15 & 31, batch >> 10 & 31);
    int2  home = node.xy * n + cell;  // the same for this place whatever is drawn there
    uint  index = (batch & 1023) * GRASS_BATCH + one;
    uint  h = grass_hash(home, q.info.x, index);
    float2 inner = two_of(h);
    float wide = 2 * q.angles.z * q.angles.w / float(n);
    Ground_Point p = ground_point(q, (float2(cell) + inner) / float(n));

    float d = length(p.place);
    // Its rank among all of its cell says how far it can be seen from.
    float rank = (float(index) + 0.5) / max(wide * wide * k.steps.z * k.look.z, 1);
    float share = share_at(d) * saturate((k.look.x - d) / (0.25 * k.look.x));
    if (rank >= share) return;
    // They grow out of the ground instead of being there at once.
    float grown = saturate((share - rank) / (0.2 * share));

    // What grows here, by chance as often as the ground says.
    float3 uvw = float3(p.uv, q.info.y);
    float4 low = weights_low.SampleLevel(linear_clamp, uvw, 0), high = weights_high.SampleLevel(linear_clamp, uvw, 0);
    h = next_hash(h);
    float2 dice = two_of(h);
    int    kind = -1;
    float  left = dice.x * (low.x + low.y + low.z + low.w + high.x + high.y + high.z + high.w);
    for (int j = 0; j < 8 && kind < 0; j++) {
        left -= j < 4 ? low[j] : high[j - 4];
        if (left < 0) kind = j;
    }
    if (kind < 0) return;
    Grass_Kind g = k.kinds[kind];

    // Tufts: each blade belongs to the nearest of the middles that lie about 0.6 m apart, and does as the others there.
    const int TUFTS = 8;
    float2 t = inner * float(TUFTS);
    int2   first = int2(floor(t));
    float  best = 1e9;
    uint   tuft = 0;
    float2 away = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        int2   c = first + int2(x, y);
        uint   own = grass_hash(home * TUFTS + c, q.info.x, 7919u);
        float2 to = float2(c) + 0.15 + 0.7 * two_of(own) - t;
        float  far = dot(to, to);
        if (far < best) {
            best = far;
            tuft = own;
            away = -to;
        }
    }
    // Thick and thin places, some metres across.
    float2 wide_place = float2(home & 0xffff) + inner;
    float  patchy = 0;
    float  weight = 0.6;
    for (int o = 0; o < 2; o++) {
        float2 w = wide_place * (o == 0 ? 0.37 : 1.13), fl = floor(w), f = w - fl;
        f = f * f * (3 - 2 * f);
        float4 v;
        for (int c = 0; c < 4; c++) v[c] = two_of(grass_hash(int2(fl) + int2(c & 1, c >> 1), q.info.x, 101u + uint(o))).x;
        patchy += weight * lerp(lerp(v.x, v.y, f.x), lerp(v.z, v.w, f.x), f.y);
        weight = 0.4;
    }
    float4 land = albedos.SampleLevel(linear_clamp, uvw, 0);
    float3 normal = normalize(normals.SampleLevel(linear_clamp, uvw, 0).xyz * 2 - 1);
    float  level = dot(normal, p.up);
    float  thick = g.shape.x / k.steps.z * smoothstep(0.62, 0.8, level) * lerp(0.35, 1.15, smoothstep(0.25, 0.6, patchy)) * lerp(1, 0.35, land.a);
    if (dice.y >= thick) return;

    h = next_hash(h);
    float2 own = two_of(h), of_tuft = two_of(next_hash(tuft));
    float  height = lerp(g.shape.y, g.shape.z, saturate(0.55 * of_tuft.x + 0.45 * own.x)) * lerp(0.6, 1.1, patchy) * k.look.w * grown;
    if (height < 0.01) return;
    if (!inside(p.place + p.up * height * 0.5, height)) return;
    // Out from the middle of the tuft, but not all of them.
    float turn = atan2(away.y, away.x) + (own.y - 0.5) * 3.2 + of_tuft.y * 1.5;
    float width = g.shape.w * lerp(0.7, 1.2, two_of(next_hash(h)).x) * min(pow(1 / share_at(d), 0.75), 8);

    uint lod = d < k.steps.x ? 0 : d < k.steps.y ? 1 : 2;
    uint at = state[BLADES + lod].add(1);
    if (at >= uint(k.most[lod])) return;
    uint base = lod == 0 ? 0 : lod == 1 ? uint(k.most.x) : uint(k.most.x + k.most.y);
    Blade b;
    b.foot = p.place;
    b.shape = uint(frac(turn / (2 * PI)) * 255.99) | uint(saturate(height / 1.6) * 255 + 0.5) << 8 | uint(saturate(width / 0.08) * 255 + 0.5) << 16
            | uint(saturate(0.25 + 0.5 * own.x + 0.25 * of_tuft.y) * 255 + 0.5) << 24;
    uint2 oct = uint2((to_octahedron(normal) * 0.5 + 0.5) * 255 + 0.5);
    b.look = uint(kind) | (next_hash(tuft ^ h) & 31u) << 3 | uint(canopy(land.a) * 255 + 0.5) << 8 | oct.x << 16 | oct.y << 24;
    uint3 c = uint3(land.rgb * 255 + 0.5);
    b.land = c.x | c.y << 8 | c.z << 16 | uint(saturate(lerp(0.45, 1, smoothstep(0.1, 0.85, d / k.look.x))) * 255 + 0.5) << 24;
    // Once for the whole blade: it is far smaller than a gust.
    float3 there = frame.place.xyz + p.place / 512;
    float  now = length(frame.wind.xyz) * gust_at(there, frame.gusts.xyz), before = length(frame.wind_before.xyz) * gust_at(there, frame.gusts_before.xyz);
    b.wind = f32tof16(now) | f32tof16(before) << 16;
    blades[base + at] = b;
}

// As canopy_light in lighting_common.slang, on the ground.
float canopy(float cover) { return exp(-1.05 * cover); }

[shader("compute")]
[numthreads(1, 1, 1)]
void arrange() {
    uint first = 0;
    for (uint i = 0; i < GRASS_LEVELS; i++) {
        arguments[i * 5] = INDICES[i];
        arguments[i * 5 + 1] = min(state[BLADES + i].load(), uint(k.most[i]));
        arguments[i * 5 + 2] = first;
        arguments[i * 5 + 3] = 0;
        arguments[i * 5 + 4] = 0;
        first += INDICES[i];
    }
}
