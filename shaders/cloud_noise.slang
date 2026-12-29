// Noise that clouds are made of, computed once. Both textures tile.
#include "common.slang"

RWStructuredBuffer<uint>  histogram;
RWStructuredBuffer<float> raw;
RWTexture3D<float>        output;

static const int SHAPE = 128, DETAIL = 64, BINS = 4096;

uint3 mix3(uint3 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    v ^= v >> 16;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    return v;
}

float3 random3(int3 c, int period, uint seed) {
    c = ((c % period) + period) % period;
    return float3(mix3(uint3(c) + uint3(seed, seed * 7u, seed * 13u)) >> 8) / 16777216.0;
}

// 1 at the middle of a cell, 0 far from all.
float worley(float3 p, int period, uint seed) {
    p *= period;
    int3 c = int3(floor(p));
    float3 f = p - float3(c);
    float best = 1;
    for (int z = -1; z <= 1; z++) for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        float3 d = float3(x, y, z) + random3(c + int3(x, y, z), period, seed) - f;
        best = min(best, dot(d, d));
    }
    return 1 - sqrt(best);
}

float slope(int3 c, float3 f, int period, uint seed) {
    float3 g = random3(c, period, seed) * 2 - 1;
    return dot(g, f);
}

float perlin(float3 p, int period, uint seed) {
    p *= period;
    int3 c = int3(floor(p));
    float3 f = p - float3(c), w = f * f * f * (f * (f * 6 - 15) + 10);
    float r[2];
    for (int z = 0; z < 2; z++) {
        float a = lerp(slope(c + int3(0, 0, z), f - float3(0, 0, z), period, seed), slope(c + int3(1, 0, z), f - float3(1, 0, z), period, seed), w.x);
        float b = lerp(slope(c + int3(0, 1, z), f - float3(0, 1, z), period, seed), slope(c + int3(1, 1, z), f - float3(1, 1, z), period, seed), w.x);
        r[z] = lerp(a, b, w.y);
    }
    return lerp(r[0], r[1], w.z);
}

float worley_octaves(float3 p, int period, uint seed) {
    return worley(p, period, seed) * 0.625 + worley(p, period * 2, seed + 1) * 0.25 + worley(p, period * 4, seed + 2) * 0.125;
}

// Perlin noise joins the round shapes of Worley noise into larger bodies (Schneider and Vos 2015).
[shader("compute")]
[numthreads(4, 4, 4)]
void make_shape(uint3 id : SV_DispatchThreadID) {
    float3 p = (float3(id) + 0.5) / SHAPE;
    float smooth = 0, weight = 0;
    for (int i = 0; i < 5; i++) {
        float a = exp2(-0.9 * i);
        smooth += a * perlin(p, 3 << i, 17u + uint(i)); weight += a;
    }
    smooth = saturate(smooth / weight * 1.4 + 0.5);
    float round = worley_octaves(p, 5, 31u);
    float joined = lerp(round, 1, smooth) * 0.55 + smooth * 0.45;
    float v = saturate(joined * 0.75 + worley_octaves(p, 11, 57u) * 0.25);
    raw[(id.z * SHAPE + id.y) * SHAPE + id.x] = v;
    InterlockedAdd(histogram[uint(v * (BINS - 1))], 1);
}

[shader("compute")]
[numthreads(1, 1, 1)]
void add_up() {
    uint sum = 0;
    for (int i = 0; i < BINS; i++) {
        sum += histogram[i];
        histogram[i] = sum;
    }
}

// Makes every value equally common, so a cover of 30 percent fills 30 percent of the sky.
[shader("compute")]
[numthreads(4, 4, 4)]
void even_out(uint3 id : SV_DispatchThreadID) {
    float v = raw[(id.z * SHAPE + id.y) * SHAPE + id.x] * (BINS - 1);
    int i = int(v);
    float below = i > 0 ? float(histogram[i - 1]) : 0;
    output[id] = lerp(below, float(histogram[i]), frac(v)) / float(SHAPE * SHAPE * SHAPE);
}

[shader("compute")]
[numthreads(4, 4, 4)]
void make_detail(uint3 id : SV_DispatchThreadID) {
    float3 p = (float3(id) + 0.5) / DETAIL;
    output[id] = saturate((worley_octaves(p, 5, 91u) - 0.25) * 1.6);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void clear(uint3 id : SV_DispatchThreadID) { histogram[id.x] = 0; }
