// Puts the atmosphere over the scene, then maps HDR to the display.
#include "atmosphere_common.slang"

ConstantBuffer<Frame> frame;
Texture2D<float4>     scene;
SamplerState          linear_clamp;
#if ATMOSPHERE
Texture2D<float>      depth;
Texture2D<float4>     transmittance;
Texture2D<float4>     multi;
Texture2D<float4>     sky;
Texture3D<float4>     froxels;
#endif

[shader("vertex")]
Screen vertex_main(uint id : SV_VertexID) {
    return screen_triangle(id);
}

#if ATMOSPHERE
float3 sun_disk(float3 dir) {
    float c = dot(dir, frame.sun_dir.xyz);
    float edge = frame.sun_dir.w;
    if (c < edge) return 0;
    float r = saturate((1 - c) / (1 - edge));
    float limb = 1 - 0.6 * (1 - sqrt(1 - r));
    return min(limb / (2 * PI * (1 - edge)), 6000.0) * smoothstep(1, 0.9, r);
}

float3 apply_atmosphere(float3 color, float z, float2 uv) {
    float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
    float3 ray = view_ray(frame, uv);
    float3 dir = normalize(ray);
    float3 sun = frame.sun_dir.xyz, light = frame.sun_color.rgb;
    float r = bottom + frame.up.w * 1e-3;
    float3 origin = frame.up.xyz * max(r, bottom + 0.002);
    bool is_sky = z == 0;
    float distance = is_sky ? 1e9 : frame.planet.w / z * length(ray) * 1e-3;

    if (r < top) {
        if (is_sky) {
            float3 through = sun_transmittance(transmittance, linear_clamp, origin, sun, bottom, top);
            return light * (sky.SampleLevel(linear_clamp, sky_uv(dir, frame.up.xyz, sun, length(origin), bottom), 0).rgb
                          + sun_disk(dir) * through);
        }
        float w = sqrt(saturate(distance / (frame.planet.z * 1e-3)));
        const float SLICES = 32;
        float4 f = froxels.SampleLevel(linear_clamp, float3(uv, w - 0.5 / SLICES), 0);
        f = lerp(float4(0, 0, 0, 1), f, saturate(w * SLICES)); // fade in over the first slice
        return color * f.a + light * f.rgb;
    }

    // Seen from space: few pixels touch the atmosphere, so march them directly.
    if (is_sky) color = light * sun_disk(dir);
    float2 shell = hit_sphere(origin, dir, top);
    if (shell.x > shell.y || shell.y < 0) return color;
    Scatter s = march(transmittance, multi, linear_clamp, origin, dir, sun, max(0, shell.x), min(shell.y, distance), 32, true, bottom, top);
    return color * s.transmittance + light * s.light;
}

#endif

// AgX, after Troy Sobotka; polynomial fit by Benjamin Wrensch.
float3 agx(float3 c) {
    c = float3(dot(c, float3(0.842479062253094, 0.0784335999999992, 0.0792237451477643)),
               dot(c, float3(0.0423282422610123, 0.878468636469772, 0.0791661274605434)),
               dot(c, float3(0.0423756549057051, 0.0784336, 0.879142973793104)));
    c = saturate((log2(max(c, 1e-10)) + 12.47393) / (4.026069 + 12.47393));
    float3 c2 = c * c, c4 = c2 * c2;
    c = 15.5 * c4 * c2 - 40.14 * c4 * c + 31.96 * c4 - 6.868 * c2 * c + 0.4298 * c2 + 0.1191 * c - 0.00232;
    // Slightly more contrast and saturation than the neutral look.
    c = pow(max(c, 0), 1.2);
    c = lerp(dot(c, float3(0.2126, 0.7152, 0.0722)), c, 1.25);
    c = float3(dot(c, float3( 1.19687900512017,   -0.0980208811401368, -0.0990297440797205)),
               dot(c, float3(-0.0528968517574562,  1.15190312990417,   -0.0989611768448433)),
               dot(c, float3(-0.0529716355144438, -0.0980434501171241,  1.15107367264116)));
    return saturate(c);
}

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target {
    float3 color = scene.SampleLevel(linear_clamp, i.uv, 0).rgb;
#if ATMOSPHERE
    int3 pixel = int3(int2(i.uv * float2(frame.size.xy)), 0);
    color = apply_atmosphere(color, depth.Load(pixel), i.uv);
#endif
#if COMPRESSED
    color /= max(1 - max(color.r, max(color.g, color.b)), 1.0 / 65); // see temporal.slang
#endif
#if !PREEXPOSED
    color *= frame.sun_color.w;
#endif
#if !TONEMAP
    // Bounded, so the sun cannot flicker through the temporal filter.
    return float4(min(color, 64), 1);
#else
    color = agx(color);
    // Sub-LSB noise hides banding in smooth skies.
    float n = frac(52.9829189 * frac(dot(i.position.xy, float2(0.06711056, 0.00583715))));
    return float4(color + (n - 0.5) / 255, 1);
#endif
}
