// Fog, mist, dust and the veil of rain: everything in the air that belongs to the weather. It has
// a volume of its own in front of the camera, much finer nearby than that of the clean air.
#ifndef OXYGEN_FOG
#define OXYGEN_FOG
#include "weather_common.slang"

static const float FOG_NEAR = 1;  // metres; slices grow by equal factors from here to the reach

struct Fog {
    float  mist;    // scattering of drops at the ground (1/m)
    float  height;  // over which it falls to 1/e (m)
    float  rain;    // scattering of rain, the same at every height below the clouds
    float  dust;
};

Fog fog_of(float4 ground, float4 sky) {
    Fog f;
    float x = ground.x;
    f.mist = 0.065 * pow(max(x, 0), 2.2); // 60 m of sight at 1, 600 m at 0.35
    f.height = lerp(12, 110, saturate(x));
    f.rain = 2.2e-4 * pow(max(sky.w, 0), 0.6);
    f.dust = 1.5e-3 * ground.y;
    return f;
}

// Share of sunlight that gets through the fog above a place; `mu` is the sine of the sun's height.
float fog_sunlight(Fog f, float above, float mu) {
    float deep = f.mist * f.height * exp(-max(above, 0) / f.height) + f.rain * 800 + f.dust * 600;
    return exp(-deep / max(mu, 0.06));
}

float fog_slice(Weather w, float distance) {
    return log(max(distance, FOG_NEAR) / FOG_NEAR) / log(w.fog.y / FOG_NEAR);  // 0 to 1
}

float fog_distance(Weather w, float slice) { return FOG_NEAR * pow(w.fog.y / FOG_NEAR, slice); }

// rgb: light added for a sun of 1 lux, a: share of what is behind that gets through.
float4 fog_until(Weather w, Texture3D<float4> fog, SamplerState linear_clamp, float2 uv, float distance) {
    float slices = w.fog.z, x = saturate(fog_slice(w, min(distance, w.fog.y))) * (slices - 1);
    float4 v = fog.SampleLevel(linear_clamp, float3(uv, (x + 0.5) / slices), 0);
    v.rgb *= v.rgb;
    // The first slice ends at 1 m.
    return distance < FOG_NEAR ? lerp(float4(0, 0, 0, 1), v, distance / FOG_NEAR) : v;
}
#endif
