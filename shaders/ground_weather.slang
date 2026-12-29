// What the weather does to surfaces: water, puddles and snow. Applied where surfaces are lit, so
// everything in the world gets it, whatever drew it.
#ifndef OXYGEN_GROUND_WEATHER
#define OXYGEN_GROUND_WEATHER
#include "weather_common.slang"
#include "lighting_common.slang"

float snow_depth(float4 snow, float h) {
    float k = clamp(h < 2000 ? h / 1000 : 2 + (h - 2000) / 2000, 0, 3);
    return k < 1 ? lerp(snow.x, snow.y, k) : k < 2 ? lerp(snow.y, snow.z, k - 1) : lerp(snow.z, snow.w, k - 2);
}

// Rings that drops make on standing water: the slope of the surface.
float2 ripples(float2 at, float seconds, float rain) {
    float2 sum = 0;
    for (int layer = 0; layer < 2; layer++) {
        float2 q = at * (layer == 0 ? 3.1 : 4.7) + layer * 17.3;
        for (int i = 0; i < 4; i++) {
            float2 c = floor(q - 0.5) + float2(i & 1, i >> 1);
            float3 r = frac(sin(float3(dot(c, float2(127.1, 311.7)), dot(c, float2(269.5, 183.3)), dot(c, float2(419.2, 371.9)))) * 43758.5453);
            float  age = frac(seconds * 1.3 + r.z);
            if (frac(r.z * 7.7 + floor(seconds * 1.3 + r.z) * 0.618) > saturate(rain * 0.08 + 0.1)) continue;
            float2 d = q - c - r.xy;
            float  far = length(d), ring = far - age * 0.9;
            sum += d / max(far, 1e-3) * sin(ring * 32) * exp(-ring * ring * 60) * (1 - age) * (1 - age);
        }
    }
    return sum * 0.35;
}

struct Ground_Weather {
    float wet, puddle, snow;  // 0 to 1
};

// `h` is the height above sea level, `texel` the width of a pixel there (m).
Ground_Weather weather_surface(inout Surface s, Weather w, Texture2DArray<float4> map, Texture3D<float> detail, SamplerState linear_clamp, SamplerState tiling,
                               float3 p, float3 up, float h, float texel) {
    Ground_Weather o = {0, 0, 0};
    float4 ground = weather_at(w, map, linear_clamp, p, GROUND), sky = weather_at(w, map, linear_clamp, p, SKY);
    float  depth = snow_depth(weather_at(w, map, linear_clamp, p, SNOW), h);
    float  wet = ground.z;
    if (wet < 0.01 && depth < 0.002) return o;
    float  flat_ = dot(s.normal, up);
    float3 q = w.ground.xyz + p * w.ground.w;  // tiles of 64 m
    float  level = max(log2(texel * 1.0), 0);
    float  wide = detail.SampleLevel(tiling, q, level), fine = detail.SampleLevel(tiling, q * 8, level + 3);

    // Rain falls through the crowns of trees, but less of it.
    float open = saturate(s.occlusion * 1.6);
    float amount = wet * lerp(0.45, 1, open);
    o.wet = amount * lerp(0.75, 1, wide);
    if (s.kind != METAL) {
        // Water fills the pores: light gets in and finds its way out less often. Bright and dark, or already
        // smooth, surfaces change less (Lagarde 2013).
        float porous = saturate((s.roughness - 0.25) * 1.6) * (s.kind == LEAF ? 0.35 : 1);
        s.albedo *= lerp(1, lerp(float3(0.42), float3(0.8), sqrt(saturate(s.albedo))), o.wet * porous);
    }
    s.roughness = lerp(s.roughness, s.kind == LEAF ? 0.32 : 0.30 + 0.25 * fine, o.wet * 0.9);
    // Puddles stand in hollows of flat ground.
    if (s.kind == SOLID && wet > 0.55) {
        float level_ground = smoothstep(0.965, 0.993, flat_);
        o.puddle = smoothstep(0.05, 0.16, (wide * 0.75 + fine * 0.25) - lerp(0.95, 0.52, saturate((wet - 0.55) / 0.45))) * level_ground * lerp(0.5, 1, open);
        if (o.puddle > 0) {
            float3 flat_normal = up;
            if (sky.w > 0.05 && length(p) < 60) {
                float2 e = ripples(float2(dot(q, w.east.xyz), dot(q, w.north.xyz)) * 64, w.along.w, sky.w) * saturate(2 - length(p) / 30);
                flat_normal = normalize(up + w.east.xyz * e.x + w.north.xyz * e.y);
            }
            s.normal = normalize(lerp(s.normal, flat_normal, o.puddle));
            s.roughness = lerp(s.roughness, 0.04, o.puddle);
            s.albedo *= lerp(1, 0.6, o.puddle);
            s.occlusion = lerp(s.occlusion, max(s.occlusion, 0.8), o.puddle);
        }
    }
    // Snow lies where it is flat enough and open to the sky, and comes and goes in patches.
    if (depth > 0.002) {
        float hold = smoothstep(0.45, 0.80, flat_ + (wide - 0.5) * 0.25);
        if (s.kind == LEAF) hold = 0.75 * smoothstep(0.05, 0.6, flat_);
        float reach = depth * 14 * lerp(0.35, 1, open);  // 7 cm cover even ground
        o.snow = hold * smoothstep(0.0, 0.35, reach - (0.6 - 0.6 * wide * 0.6 - 0.4 * fine) * 0.9);
        s.albedo = lerp(s.albedo, float3(0.86, 0.88, 0.90), o.snow);
        s.roughness = lerp(s.roughness, 0.62, o.snow);
        s.normal = normalize(lerp(s.normal, up, o.snow * saturate(depth * 2) * 0.5));
        if (o.snow > 0.5 && s.kind == LEAF) s.kind = SOLID;
        o.puddle *= 1 - o.snow;
    }
    return o;
}
#endif
