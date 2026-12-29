// Light on solid things near the ground. Include it after the global parameters:
// it reads linear_clamp, transmittance and multi.
#ifndef OXYGEN_SURFACE_LIGHT
#define OXYGEN_SURFACE_LIGHT

struct Light {
    float3 sun, sky;
};

// Sun before any shadow, and sky, at a point relative to the camera.
Light light_near_ground(Frame frame, float3 world, float3 up) {
    Light l = {frame.sun_color.rgb, frame.sun_color.rgb * 0.05};
#if ATMOSPHERE
    float3 sun = frame.sun_dir.xyz;
    float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
    float3 p = up * (bottom + 0.01 + max(0, length(world - frame.ground_center.xyz) * 1e-3 - bottom));
    l.sun *= sun_transmittance(transmittance, linear_clamp, p, sun, bottom, top);
    // Rough sky irradiance until real global illumination arrives.
    float3 ms = multi_scatter(multi, linear_clamp, p, sun, bottom, top);
    l.sky = frame.sun_color.rgb * ms * PI * float3(1.0, 1.0, 1.05) * 2.6;
#endif
    return l;
}

float ggx(float3 n, float3 v, float3 l, float roughness, float f0) {
    float3 h = normalize(v + l);
    float a = roughness * roughness, a2 = a * a;
    float nh = saturate(dot(n, h)), nl = saturate(dot(n, l)), nv = max(1e-3, dot(n, v));
    float d = a2 / (PI * pow(nh * nh * (a2 - 1) + 1, 2));
    float vis = 0.5 / max(1e-4, nl * sqrt(nv * nv * (1 - a2) + a2) + nv * sqrt(nl * nl * (1 - a2) + a2));
    float f = f0 + (1 - f0) * pow(1 - saturate(dot(v, h)), 5);
    return d * vis * f;
}

#endif
