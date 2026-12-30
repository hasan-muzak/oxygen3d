// Noise in space, from whole numbers, so that it is the same on every GPU. All of it lies between 0 and 1 unless it says so.
#ifndef OXYGEN_MATERIAL_NOISE
#define OXYGEN_MATERIAL_NOISE

// Jarzynski and Olano 2020.
uint3 mix_bits(uint3 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    return v;
}

float3 random3(int3 cell) { return float3(mix_bits(uint3(cell)) >> 8u) / 16777216.0; }
float  random_number(float3 p) { return random3(int3(floor(p))).x; }

float value_noise(float3 p) {
    float3 c = floor(p), f = p - c;
    int3   i = int3(c);
    f = f * f * f * (f * (f * 6 - 15) + 10);
    float4 low, high;
    low.x = random3(i).x;                  low.y = random3(i + int3(1, 0, 0)).x;
    low.z = random3(i + int3(0, 1, 0)).x;  low.w = random3(i + int3(1, 1, 0)).x;
    high.x = random3(i + int3(0, 0, 1)).x; high.y = random3(i + int3(1, 0, 1)).x;
    high.z = random3(i + int3(0, 1, 1)).x; high.w = random3(i + int3(1, 1, 1)).x;
    float4 a = lerp(low, high, f.z);
    float2 b = lerp(a.xy, a.zw, f.y);
    return lerp(b.x, b.y, f.x);
}

float slope_at(int3 cell, float3 d) {
    uint h = mix_bits(uint3(cell)).x >> 28u;
    float u = h < 8u ? d.x : d.y, v = h < 4u ? d.y : (h == 12u || h == 14u) ? d.x : d.z;
    return ((h & 1u) == 0u ? u : -u) + ((h & 2u) == 0u ? v : -v);
}

// Perlin 2002, moved from -1..1 to 0..1.
float gradient_noise(float3 p) {
    float3 c = floor(p), f = p - c;
    int3   i = int3(c);
    float3 w = f * f * f * (f * (f * 6 - 15) + 10);
    float4 low, high;
    low.x = slope_at(i, f);                                      low.y = slope_at(i + int3(1, 0, 0), f - float3(1, 0, 0));
    low.z = slope_at(i + int3(0, 1, 0), f - float3(0, 1, 0));    low.w = slope_at(i + int3(1, 1, 0), f - float3(1, 1, 0));
    high.x = slope_at(i + int3(0, 0, 1), f - float3(0, 0, 1));   high.y = slope_at(i + int3(1, 0, 1), f - float3(1, 0, 1));
    high.z = slope_at(i + int3(0, 1, 1), f - float3(0, 1, 1));   high.w = slope_at(i + int3(1, 1, 1), f - float3(1, 1, 1));
    float4 a = lerp(low, high, w.z);
    float2 b = lerp(a.xy, a.zw, w.y);
    return saturate(lerp(b.x, b.y, w.x) * 0.5 + 0.5);
}

// Four corners instead of eight.
float simplex_noise(float3 p) {
    float3 c = floor(p + dot(p, float3(1.0 / 3))), x0 = p - c + dot(c, float3(1.0 / 6));
    float3 g = step(x0.yzx, x0), l = 1 - g, i1 = min(g, l.zxy), i2 = max(g, l.zxy);
    float3 x1 = x0 - i1 + 1.0 / 6, x2 = x0 - i2 + 1.0 / 3, x3 = x0 - 0.5;
    int3   i = int3(c);
    float4 w = max(0.6 - float4(dot(x0, x0), dot(x1, x1), dot(x2, x2), dot(x3, x3)), 0);
    w *= w;
    float4 s = float4(slope_at(i, x0), slope_at(i + int3(i1), x1), slope_at(i + int3(i2), x2), slope_at(i + 1, x3));
    return saturate(dot(w * w, s) * 16 + 0.5);
}

// How much of a wave is left when pixels are this far apart: all up to a third of its length, nothing beyond one.
float wave_left(float pixel) { return saturate(1.5 - 1.5 * pixel); }

// Layers after the first `drawn` count with what they are on average, so that leaving them out makes nothing brighter
// or darker.
float fractal_noise(float3 p, float3 px, float3 py, float octaves, float drawn, float rough, float finer) {
    float pixel = max(length(px), length(py)), sum = 0, all_ = 0, part = 1;
    int   count = int(octaves);
    for (int i = 0; i < count; i++) {
        float left = i < int(drawn) ? wave_left(pixel) : 0;
        all_ += part;
        sum += part * (left > 0 ? lerp(0.5, gradient_noise(p + float(i) * 13.7), left) : 0.5);
        p *= finer; pixel *= finer; part *= rough;
    }
    return sum / max(all_, 1e-6);
}

float ridged_noise(float3 p, float3 px, float3 py, float octaves, float drawn, float rough, float finer) {
    float pixel = max(length(px), length(py)), sum = 0, all_ = 0, part = 1, above = 1;
    int   count = int(octaves);
    for (int i = 0; i < count; i++) {
        float left = i < int(drawn) ? wave_left(pixel) : 0, r = 0.6;
        if (left > 0) r = lerp(0.6, 1 - abs(gradient_noise(p + float(i) * 13.7) * 2 - 1), left);
        r *= r;
        all_ += part;
        sum += part * r * above;
        above = saturate(r * 2);
        p *= finer; pixel *= finer; part *= rough;
    }
    return saturate(sum / max(all_, 1e-6));
}

// x: distance to the nearest point, y: to the border with the next, z: a number for the cell.
float3 cell_noise(float3 p, float disorder) {
    float3 c = floor(p), f = p - c, best = 0;
    int3   i = int3(c), which = i;
    float  least = 1e9;
    for (int k = 0; k < 27; k++) {
        int3   o = int3(k % 3, k / 3 % 3, k / 9) - 1;
        float3 d = float3(o) + lerp(float3(0.5), random3(i + o), saturate(disorder)) - f;
        float  l = dot(d, d);
        if (l < least) { least = l; best = d; which = i + o; }
    }
    float edge = 1e9;
    for (int j = 0; j < 27; j++) {
        int3   o = int3(j % 3, j / 3 % 3, j / 9) - 1;
        float3 d = float3(o) + lerp(float3(0.5), random3(i + o), saturate(disorder)) - f, way = d - best;
        float  l = dot(way, way);
        if (l > 1e-6) edge = min(edge, dot(0.5 * (best + d), way * rsqrt(l)));
    }
    return float3(sqrt(least), max(edge, 0), random3(which + 91).y);
}

float3 noise_slope(float3 p) {
    const float E = 0.05;
    float a = gradient_noise(p);
    return float3(gradient_noise(p + float3(E, 0, 0)) - a, gradient_noise(p + float3(0, E, 0)) - a, gradient_noise(p + float3(0, 0, E)) - a) / E;
}

// Two gradients, one across the other, have no source or sink. Not between 0 and 1 but around 0.
float3 curl_noise(float3 p) { return cross(noise_slope(p), noise_slope(p + 31.4)); }
#endif
