// Planet surface shared by tile generation and drawing.
// height_at() must stay identical to engine/planet/height.odin.
#ifndef OXYGEN_PLANET
#define OXYGEN_PLANET

static const uint  QUADS       = 32;   // quads along a patch edge
static const uint  TEXELS      = 128;  // surface texels along a patch edge; 129 would more than double the memory
static const float UNITS       = 256;  // fixed-point units per metre
static const int   MAX_OCTAVES = 23;   // the last octave is 1 m wide
static const float RIDGE_REST  = 0.6;  // see engine/planet/height.odin

// Must match Patch in engine/planet/planet.odin.
struct Patch {
    float4 center;  // xyz: patch centre relative to the camera (m), w: distance where the parent takes over
    float4 dir;     // xyz: unit direction of the patch centre, w: length before normalisation
    float4 angles;  // xy: tan of the centre angles, z: half angle of the patch, w: planet radius (m)
    float4 snap;    // xyz: exact centre minus the fixed-point origin (m)
    int4   origin;  // xyz: patch centre in fixed point, w: octaves for vertices
    int4   info;    // x: cube face, y: tile slot, z: level, w: parent tile slot * 4 + quarter, or -1
};

void face_axes(int face, out float3 n, out float3 u, out float3 v) {
    switch (face) {
    case 0:  n = float3( 1, 0, 0); u = float3(0, 1, 0); v = float3(0, 0, 1); break;
    case 1:  n = float3(-1, 0, 0); u = float3(0, 0, 1); v = float3(0, 1, 0); break;
    case 2:  n = float3(0,  1, 0); u = float3(0, 0, 1); v = float3(1, 0, 0); break;
    case 3:  n = float3(0, -1, 0); u = float3(1, 0, 0); v = float3(0, 0, 1); break;
    case 4:  n = float3(0, 0,  1); u = float3(1, 0, 0); v = float3(0, 1, 0); break;
    default: n = float3(0, 0, -1); u = float3(0, 1, 0); v = float3(1, 0, 0); break;
    }
}

// The GPU's own tan() has a fixed absolute error, which is larger than a whole
// patch once the angles get tiny.
float2 exact_tan(float2 x) {
    float2 x2 = x * x;
    float2 series = x * (1 + x2 * (1.0 / 3.0 + x2 * (2.0 / 15.0)));
    return select(abs(x) < 0.05, series, tan(x));
}

// Offset on the unit sphere from the patch centre, for p in [-1, 1].
// Written so no two nearly equal numbers are subtracted: 32-bit floats stay
// exact to a tiny fraction of the patch, whatever its size.
float3 patch_offset(Patch q, float2 p) {
    float3 n, u, v;
    face_axes(q.info.x, n, u, v);
    float2 td = exact_tan(p * q.angles.z);
    float2 t0 = q.angles.xy;
    float2 dt = td * (1 + t0 * t0) / (1 - t0 * td);
    float3 dq = dt.x * u + dt.y * v;
    float  len = q.dir.w;
    float3 q0 = q.dir.xyz * len;
    float  s = (2 * dot(q0, dq) + dot(dq, dq)) / (len * len);
    float  r = sqrt(1 + s);
    float  f = -s / (r * (1 + r));
    return (dq + f * (q0 + dq)) / len;
}

uint hash3(int3 c, uint seed) {
    uint h = uint(c.x) * 0x8da6b343u ^ uint(c.y) * 0xd8163841u ^ uint(c.z) * 0xcb1ab31fu ^ seed * 0x9e3779b9u;
    h ^= h >> 15; h *= 0x2c1b3c6du;
    h ^= h >> 12; h *= 0x297a2d39u;
    h ^= h >> 15;
    return h;
}

float corner(int3 c, float3 f, uint seed) {
    uint h = hash3(c, seed);
    float3 g = float3(h & 1023u, (h >> 10) & 1023u, (h >> 20) & 1023u) * (2.0 / 1023.0) - 1;
    return dot(g, f);
}

// Gradient noise, roughly in [-1, 1].
float noise(int3 cell, float3 f, uint seed) {
    float3 fl = floor(f);
    int3 c = cell + int3(fl);
    f -= fl;
    float3 w = f * f * f * (f * (f * 6 - 15) + 10);
    float x00 = lerp(corner(c, f, seed), corner(c + int3(1, 0, 0), f - float3(1, 0, 0), seed), w.x);
    float x10 = lerp(corner(c + int3(0, 1, 0), f - float3(0, 1, 0), seed), corner(c + int3(1, 1, 0), f - float3(1, 1, 0), seed), w.x);
    float x01 = lerp(corner(c + int3(0, 0, 1), f - float3(0, 0, 1), seed), corner(c + int3(1, 0, 1), f - float3(1, 0, 1), seed), w.x);
    float x11 = lerp(corner(c + int3(0, 1, 1), f - float3(0, 1, 1), seed), corner(c + int3(1, 1, 1), f - float3(1, 1, 1), seed), w.x);
    return lerp(lerp(x00, x10, w.y), lerp(x01, x11, w.y), w.z) * 1.4;
}

// Octave i has a wavelength of 2^(30 - i) fixed-point units. The cell comes from
// integers and only the small remainder is a float, so detail never degrades.
float octave(int3 origin, float3 local, int i, uint seed) {
    int  shift = 30 - i;
    int  size  = 1 << shift;
    int3 cell  = origin >> shift;
    float3 f   = (float3(origin & (size - 1)) + local * UNITS) / float(size);
    return noise(cell, f, seed);
}

#ifdef MAPS
// Height maps laid over the planet. Must stay identical to engine/planet/maps.odin,
// which explains them.
static const int   MAX_MAPS = 16;
static const float DETAIL   = 0.012;

struct Height_Map {
    int4   origin;  // xyz: centre at sea level in fixed point, w: offset of the values in words
    float4 east;    // xyz: unit vector, w: half the size along it (m)
    float4 south;   // xyz: unit vector, w: half the size along it (m)
    float4 scale;   // x: metres for 0, y: metres from 0 to 1, z: pixels per metre, w: width of the fade (m)
    int4   pixels;  // xy: size, z: number of mips, w: bits per value, 16 or 32
    float4 detail;  // x: roughness, y: octaves whose detail one pixel can hold
    int4   layers;  // offsets in words, 0 for none. x: water level, y: cover, z: flow
};

struct Map_Set {
    int4       info;  // x: number of maps, y: 1 when there is procedural ground around them
    Height_Map maps[MAX_MAPS];
};

StructuredBuffer<Map_Set> map_set;
StructuredBuffer<uint>    map_values;

struct Map_Point {
    int2   cell;
    float2 rest;
    float  weight;
};

Map_Point map_point(int k, int3 origin, float3 local) {
    Map_Point p = {int2(0), float2(0), 0};
    Height_Map m = map_set[0].maps[k];
    float3 center = float3(m.origin.xyz);
    if (dot(float3(origin), center) < 0.8 * dot(center, center)) return p;
    float3 base = float3(origin - m.origin.xyz) / UNITS;
    float2 at   = float2(dot(base, m.east.xyz), dot(base, m.south.xyz));
    float2 step = float2(dot(local, m.east.xyz), dot(local, m.south.xyz));
    float2 half_size = float2(m.east.w, m.south.w);
    float2 inside = half_size - abs(at + step);
    float  edge = min(inside.x, inside.y);
    if (edge <= 0) return p;
    p.weight = smoothstep(0, m.scale.w, edge);
    float2 whole = (at + half_size) * m.scale.z - 0.5;
    float2 fl = floor(whole);
    p.cell = int2(fl);
    p.rest = whole - fl + step * m.scale.z;
    return p;
}

float map_value(int at, int2 size, int bits, int x, int y) {
    int i = clamp(y, 0, size.y - 1) * size.x + clamp(x, 0, size.x - 1);
    if (bits == 16) {
        uint word = map_values[at + i / 2];
        return float((i & 1) == 0 ? word & 0xffffu : word >> 16) * (1.0 / 65535.0);
    }
    return asfloat(map_values[at + i]);
}

float cubic(float a, float b, float c, float d, float t) {
    return b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)));
}

float map_height(int k, Map_Point p, int octaves) {
    Height_Map m = map_set[0].maps[k];
    int  mip = clamp(int(m.detail.y) - octaves, 0, m.pixels.z - 1);
    int  at = m.origin.w, bits = m.pixels.w;
    int2 size = m.pixels.xy;
    for (int i = 0; i < mip; i++) {
        at += bits == 16 ? (size.x * size.y + 1) / 2 : size.x * size.y;
        size = (size + 1) / 2;
    }
    float2 f = (float2(p.cell & ((1 << mip) - 1)) + p.rest + 0.5) / float(1 << mip) - 0.5;
    float2 fl = floor(f);
    f -= fl;
    int2 c = (p.cell >> mip) + int2(fl);
    float rows[4];
    for (int r = 0; r < 4; r++) {
        int y = c.y + r - 1;
        rows[r] = cubic(map_value(at, size, bits, c.x - 1, y), map_value(at, size, bits, c.x, y),
                        map_value(at, size, bits, c.x + 1, y), map_value(at, size, bits, c.x + 2, y), f.x);
    }
    return m.scale.x + m.scale.y * cubic(rows[0], rows[1], rows[2], rows[3], f.y);
}

// x: all octaves, y: without the last one.
float2 map_detail(int k, int3 origin, float3 local, int octaves) {
    float4 detail = map_set[0].maps[k].detail;
    float2 sum = 0;
    if (detail.x <= 0) return sum;
    for (int i = max(int(detail.y) - 1, 0); i < min(octaves, MAX_OCTAVES); i++) {
        float add = DETAIL * float(1 << max(22 - i, 0)) * octave(origin, local, i, 97u);
        sum.x += add;
        if (i < octaves - 1) sum.y += add;
    }
    return sum * detail.x;
}

// Where a point lies in a layer that is 2^shrink times smaller than the heights,
// `mip` halvings further down.
struct Layer_Point {
    int    at;
    int2   size;
    int2   cell;
    float2 rest;
};

Layer_Point layer_point(int at, int2 size, int bits, Map_Point p, int shrink, int mip) {
    for (int i = 0; i < mip; i++) {
        at += bits == 16 ? (size.x * size.y + 1) / 2 : size.x * size.y;
        size = (size + 1) / 2;
    }
    int shift = shrink + mip;
    float2 f = (float2(p.cell & ((1 << shift) - 1)) + p.rest + 0.5) / float(1 << shift) - 0.5;
    float2 fl = floor(f);
    Layer_Point l = {at, size, (p.cell >> shift) + int2(fl), f - fl};
    return l;
}

// Level of the water, on straight lines between the pixels.
float map_level(int k, Map_Point p, int octaves) {
    Height_Map m = map_set[0].maps[k];
    if (m.layers.x == 0) return 0;
    int bits = m.pixels.w;
    Layer_Point l = layer_point(m.layers.x, m.pixels.xy, bits, p, 0, clamp(int(m.detail.y) - octaves, 0, m.pixels.z - 1));
    float top = lerp(map_value(l.at, l.size, bits, l.cell.x, l.cell.y), map_value(l.at, l.size, bits, l.cell.x + 1, l.cell.y), l.rest.x);
    float low = lerp(map_value(l.at, l.size, bits, l.cell.x, l.cell.y + 1), map_value(l.at, l.size, bits, l.cell.x + 1, l.cell.y + 1), l.rest.x);
    return m.scale.x + m.scale.y * lerp(top, low, l.rest.y);
}

float4 layer_value(int at, int2 size, int2 cell) {
    cell = clamp(cell, int2(0), size - 1);
    uint v = map_values[at + cell.y * size.x + cell.x];
    return float4(v & 255u, (v >> 8) & 255u, (v >> 16) & 255u, v >> 24) * (1.0 / 255.0);
}

// Four channels of a layer at half the size of the heights.
float4 map_layer(int k, int at, Map_Point p, int octaves) {
    Height_Map m = map_set[0].maps[k];
    Layer_Point l = layer_point(at, m.pixels.xy / 2, 8, p, 1, clamp(int(m.detail.y) - 1 - octaves, 0, m.pixels.z - 2));
    float4 top = lerp(layer_value(l.at, l.size, l.cell), layer_value(l.at, l.size, l.cell + int2(1, 0)), l.rest.x);
    float4 low = lerp(layer_value(l.at, l.size, l.cell + int2(0, 1)), layer_value(l.at, l.size, l.cell + int2(1, 1)), l.rest.x);
    return lerp(top, low, l.rest.y);
}

// x: level at this detail, y: at the parent's. Sea level where no map says otherwise.
float2 level_at(int3 origin, float3 local, int octaves) {
    float2 level = 0;
    for (int k = 0; k < map_set[0].info.x; k++) {
        Map_Point p = map_point(k, origin, local);
        if (p.weight > 0) level = lerp(level, float2(map_level(k, p, octaves), map_level(k, p, octaves - 1)), p.weight);
    }
    return level;
}

// Cover of the topmost map that has one; `weight` is 0 where there is none.
float4 cover_at(int3 origin, float3 local, int octaves, out float weight) {
    float4 cover = 0;
    weight = 0;
    for (int k = 0; k < map_set[0].info.x; k++) {
        Map_Point p = map_point(k, origin, local);
        if (p.weight <= 0) continue;
        int at = map_set[0].maps[k].layers.y;
        if (at > 0) cover = map_layer(k, at, p, octaves);
        weight = lerp(weight, at > 0 ? 1 : 0, p.weight);
    }
    return cover;
}

// Flow east and south from -1 to 1, roughness, and strength of the waves.
float4 flow_at(int3 origin, float3 local, int octaves) {
    float4 flow = float4(0, 0, 0, 1);
    for (int k = 0; k < map_set[0].info.x; k++) {
        Map_Point p = map_point(k, origin, local);
        int at = map_set[0].maps[k].layers.z;
        if (p.weight <= 0 || at == 0) continue;
        float4 v = map_layer(k, at, p, octaves);
        flow = lerp(flow, float4(v.xy * (255.0 / 127.5) - 1, v.zw), p.weight);
    }
    return flow;
}
#endif

struct Height_Sum {
    float land;      // continents
    float mountain;  // ridged ranges
    float hill;      // rolling detail
    float mask;      // where the ranges are
    float rest;      // what the missing ridge octaves add on average
};

float finish_height(Height_Sum s) {
    float base = s.land * 5200 + 150;
    float inland = smoothstep(-100, 900, base);
    float ranges = smoothstep(0.02, 0.42, s.mask) * inland;
    float ground = base < 0 ? base : base * 0.35;
    return ground + ranges * (s.mountain + s.rest) * 5200 + s.hill * lerp(60, 260, ranges) * inland;
}

// See height_at() below.
float2 procedural_height(int3 origin, float3 local, int octaves) {
    Height_Sum s = {0, 0, 0, 0, RIDGE_REST};
    float amp = 0.5, ridge_amp = 0.5, hill_amp = 0.5, mask_amp = 0.6, weight = 1;
    float previous = 0;
    for (int i = 0; i < min(octaves, MAX_OCTAVES); i++) {
        previous = finish_height(s);
        if (i < 12) {
            s.land += amp * octave(origin, local, i, 11u);
            amp *= 0.5;
        }
        if (i >= 2 && i < 8) {
            s.mask += mask_amp * octave(origin, local, i, 23u);
            mask_amp *= 0.5;
        }
        if (i >= 8) {
            float r = 1 - abs(octave(origin, local, i, 37u));
            r *= r;
            s.mountain += ridge_amp * r * weight;
            weight = saturate(r * weight * 1.6);
            ridge_amp *= 0.5;
            s.rest = RIDGE_REST * 2 * ridge_amp * weight;
        }
        if (i >= 9) {
            s.hill += hill_amp * octave(origin, local, i, 53u);
            hill_amp *= 0.48;
        }
    }
    return float2(finish_height(s), previous);
}

// x: height with `octaves` octaves, y: height with one octave less (what the
// parent patch shows), both in metres above sea level.
float2 height_at(int3 origin, float3 local, int octaves) {
#ifdef MAPS
    Map_Point points[MAX_MAPS];
    int   count = map_set[0].info.x;
    float bare = 1;
    for (int i = 0; i < count; i++) {
        points[i] = map_point(i, origin, local);
        bare *= 1 - points[i].weight;
    }
    float2 height = -60;
    if (map_set[0].info.y != 0 && bare > 0) height = procedural_height(origin, local, octaves);
    for (int k = 0; k < count; k++) {
        if (points[k].weight <= 0) continue;
        float2 over = float2(map_height(k, points[k], octaves), map_height(k, points[k], octaves - 1));
        height = lerp(height, over + map_detail(k, origin, local, octaves), points[k].weight);
    }
    return height;
#elif defined(SEA)
    return -60;
#else
    return procedural_height(origin, local, octaves);
#endif
}

// Masks where no world says anything.
float4 natural_cover(Patch q, float3 local, float h) {
    float3 up = normalize(q.dir.xyz);
    float a = octave(q.origin.xyz, local, min(q.origin.w, 11), 81u) + 0.5 * octave(q.origin.xyz, local, min(q.origin.w, 14), 83u);
    float cold = 0.25 + 0.60 * smoothstep(0.1, 0.95, abs(up.z)) + h / 6000;
    float arid = smoothstep(0.35, 0.1, abs(abs(up.z) - 0.38) * 2 + a * 0.35);
    float forest = smoothstep(-0.05, 0.25, a) * smoothstep(6, 25, h) * smoothstep(0.80, 0.70, cold) * (1 - arid);
    return float4(forest, 1 - arid, saturate(cold), smoothstep(12, 4, h));
}

#endif
