// Ocean waves after Tessendorf 2001: a spectrum of thousands of waves turns in
// time, and inverse Fourier transforms make a surface that repeats without seams.
#include "water_common.slang"

ConstantBuffer<Water>      water;
StructuredBuffer<float4>   spectrum;  // xy: wave at k, zw: conjugate of the wave at -k
RWStructuredBuffer<float4> field;     // two per sample: four complex numbers, eight real maps
RWStructuredBuffer<float>  foam;      // stays for a while where waves broke
RWTexture2DArray<float4>   waves;     // xyz: movement east, north and up (m), w: foam
RWTexture2DArray<float4>   slopes;    // xy: slope east and north, zw: their squares

static const int N = WAVE_SIZE;

uint sample_at(uint x, uint y, uint cascade) {
    return (cascade * N + y) * N + x;
}

float2 mul_i(float2 a) { return float2(-a.y, a.x); }
float2 mul_c(float2 a, float2 b) { return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }

[shader("compute")]
[numthreads(8, 8, 1)]
void turn(uint3 id : SV_DispatchThreadID) {
    int2 n = select(int2(id.xy) < N / 2, int2(id.xy), int2(id.xy) - N);
    float2 k = float2(n) * (2 * 3.14159265 / water.offset[id.z].z);
    float  length_k = max(length(k), 1e-6);
    uint   i = sample_at(id.x, id.y, id.z);

    float4 s = spectrum[i];
    float  sine, cosine;
    sincos(sqrt(9.81 * length_k) * water.east.w, sine, cosine);
    float2 h = mul_c(s.xy, float2(cosine, sine)) + mul_c(s.zw, float2(cosine, -sine));

    float2 dir = k / length_k;
    float2 ih = mul_i(h);
    float2 move_x = ih * dir.x, move_y = ih * dir.y;
    float2 slope_x = ih * k.x, slope_y = ih * k.y;
    float2 xx = -h * k.x * dir.x, yy = -h * k.y * dir.y, xy = -h * k.x * dir.y;
    // The transform of a + ib holds two real maps.
    field[i * 2]     = float4(move_x + mul_i(move_y), h + mul_i(xy));
    field[i * 2 + 1] = float4(slope_x + mul_i(slope_y), xx + mul_i(yy));
}

groupshared float4 line_a[2][N];
groupshared float4 line_b[2][N];

float4 turn_both(float4 v, float2 w) {
    return float4(mul_c(v.xy, w), mul_c(v.zw, w));
}

// One line of samples, `start` and `step` in samples. Stockham's order needs no
// reversal of bits; every thread does one butterfly per stage.
void transform(uint thread, uint start, uint step) {
    uint half_n = N / 2;
    for (uint side = 0; side < 2; side++) {
        uint j = thread + side * half_n;
        line_a[0][j] = field[(start + j * step) * 2];
        line_b[0][j] = field[(start + j * step) * 2 + 1];
    }
    uint from = 0;
    for (uint size = 1; size < uint(N); size *= 2) {
        GroupMemoryBarrierWithGroupSync();
        uint  k = thread & (size - 1);
        float angle = 3.14159265 * float(k) / float(size);
        float2 w = float2(cos(angle), sin(angle));
        uint  to = (thread - k) * 2 + k;
        float4 a = line_a[from][thread], b = turn_both(line_a[from][thread + half_n], w);
        line_a[1 - from][to] = a + b;
        line_a[1 - from][to + size] = a - b;
        a = line_b[from][thread];
        b = turn_both(line_b[from][thread + half_n], w);
        line_b[1 - from][to] = a + b;
        line_b[1 - from][to + size] = a - b;
        from = 1 - from;
    }
    GroupMemoryBarrierWithGroupSync();
    for (uint s = 0; s < 2; s++) {
        uint j = thread + s * half_n;
        field[(start + j * step) * 2] = line_a[from][j];
        field[(start + j * step) * 2 + 1] = line_b[from][j];
    }
}

[shader("compute")]
[numthreads(128, 1, 1)]
void rows(uint3 group : SV_GroupID, uint3 id : SV_GroupThreadID) {
    transform(id.x, sample_at(0, group.y, group.z), 1);
}

[shader("compute")]
[numthreads(128, 1, 1)]
void columns(uint3 group : SV_GroupID, uint3 id : SV_GroupThreadID) {
    transform(id.x, sample_at(group.y, 0, group.z), N);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void finish(uint3 id : SV_DispatchThreadID) {
    uint i = sample_at(id.x, id.y, id.z);
    float4 a = field[i * 2], b = field[i * 2 + 1];
    // How much the surface is squeezed together: crests that fold over break.
    float squeeze = (1 + b.z) * (1 + b.w) - a.w * a.w;
    float old = foam[i] * exp(-0.55 * water.north.w);
    float f = max(old, saturate((0.62 - squeeze) * 1.7));
    foam[i] = f;
    waves[id] = float4(a.x, a.y, a.z, f);
    slopes[id] = float4(b.xy, b.xy * b.xy);
}
