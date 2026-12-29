// Air between the camera and things, from the volume that air_volume.slang fills.
// Lit surfaces, and later water, glass and particles, all use apply_air.
#ifndef OXYGEN_AERIAL
#define OXYGEN_AERIAL
#include "atmosphere.slang"

// Slice i ends at reach * ((i + 1) / slices)^2.
Air air_until(Frame f, Texture3D<float4> light, Texture3D<float4> through, SamplerState s, float2 uv, float distance) {
    uint w, h, slices;
    light.GetDimensions(w, h, slices);
    float x = sqrt(saturate(distance / f.air.x)) * float(slices);
    float3 at = float3(uv, (max(x, 1) - 0.5) / float(slices));
    float near = min(x * x, 1); // light grows evenly within the first slice
    Air a;
    a.light = squared(light.SampleLevel(s, at, 0).rgb) * near;
    a.through = lerp(float3(1), through.SampleLevel(s, at, 0).rgb, near);
    return a;
}

// How much of the light in the air is left up to there after the shadows in it. The table of
// the sky knows no shadows, so this makes shafts show against the sky, too.
float air_shade(Frame f, Texture3D<float4> light, SamplerState s, float2 uv, float distance) {
    uint w, h, slices;
    light.GetDimensions(w, h, slices);
    float x = sqrt(saturate(distance / f.air.x)) * float(slices);
    return light.SampleLevel(s, float3(uv, (max(x, 1) - 0.5) / float(slices)), 0).a;
}

// `color` is luminance; so is the result.
float3 apply_air(Frame f, Texture3D<float4> light, Texture3D<float4> through, SamplerState s, float2 uv, float distance, float3 color) {
    Air a = air_until(f, light, through, s, uv, distance);
    return color * a.through + a.light * f.sun_color.rgb;
}
#endif
