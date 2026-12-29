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

// x: height with `octaves` octaves, y: height with one octave less (what the
// parent patch shows), both in metres above sea level.
float2 height_at(int3 origin, float3 local, int octaves) {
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

#endif
