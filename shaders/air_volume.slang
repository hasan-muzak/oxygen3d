// Fills the volume of air in front of the camera: light scattered towards it, and how much
// passes. With SHAFTS, mountains and trees cast their shadows through the air.
#include "aerial.slang"
#if SHAFTS
#include "shadow_common.slang"
#endif
#if WEATHER
#include "clouds_common.slang"
#endif

ConstantBuffer<Frame>      frame;
ConstantBuffer<Atmosphere> air;
#if SHAFTS
ConstantBuffer<Shadows>    shadows;
#endif
#if WEATHER
ConstantBuffer<Weather>    weather;
#endif
Texture2D<float4>   transmittance;
Texture2D<float4>   multiple;
RWTexture3D<float4> light;
RWTexture3D<float4> through;
#if SHAFTS
Texture2DArray<float> shadow_maps;
#endif
#if WEATHER
Texture3D<float2>   depths;
#endif
SamplerState        linear_clamp;
#if WEATHER
SamplerState        tiling;
#endif

[shader("compute")]
[numthreads(8, 8, 1)]
void fill(uint3 id : SV_DispatchThreadID) {
    uint w, h, slices;
    light.GetDimensions(w, h, slices);
    if (id.x >= w || id.y >= h) return;
    float3 d = normalize(view_ray(frame, (float2(id.xy) + 0.5) / float2(w, h)));
    Air_Ray ray = {max(frame.view.x, 0), dot(d, frame.up.xyz), dot(frame.sun.xyz, frame.up.xyz), dot(d, frame.sun.xyz)};
    float2 phases = float2(rayleigh_phase(ray.nu), mie_phase(air.mie.w, ray.nu));
    float r = air.shape.x + ray.h, begin = 0;
    // Things far below sea level or behind the horizon do not exist; the ray stops there.
    float last = ray.mu < horizon_mu(air, ray.h) ? distance_to_ground(air, ray.h, ray.mu) + 2000 : 1e12;
    Air a = {float3(0), float3(1)}, open = a; // `open`: without any shadow
    for (uint z = 0; z < slices; z++) {
        float end = float(z + 1) / float(slices);
        end = frame.air.x * end * end;
#if SHAFTS
        const int PARTS = 1, LOOKS = 4;
#else
        const int PARTS = 2;
#endif
        for (int k = 0; k < PARTS; k++) {
            float from = lerp(begin, end, float(k) / PARTS), to = min(lerp(begin, end, float(k + 1) / PARTS), last);
            if (to <= from) break;
            float t = 0.5 * (from + to);
            float at = max(height_at(air, ray.h, ray.mu, t), 0);
            float mu_s = clamp((r * ray.mu_s + t * ray.nu) / (air.shape.x + at), -1, 1);
            Medium q = medium_at(air, at);
            float sunlit = 1, skylit = 1;
#if SHAFTS
            // Several looks along the stretch, evenly spaced: noise would show as mottled mist, since
            // a cell covers many pixels. The width of a cell sets how fine a map makes sense.
            int soft = 1;
            float cell = 2 * t * length(frame.ray_x.xyz) / float(w);
            while (soft < shadows.count.x - 1 && shadows.cascades[soft].info.x * 4 < cell) soft++;
            if (shadows.count.w > 0 && mu_s > -0.1) {
                sunlit = 0;
                for (int j = 0; j < LOOKS; j++) {
                    float x = lerp(from, to, (float(j) + 0.5) / LOOKS);
                    sunlit += sunlit_simple(shadows, shadow_maps, linear_clamp, d * x, soft) / LOOKS;
                }
            }
#endif
#if WEATHER
            // Clouds take the direct light away and spread the rest.
            const int CLOUD_LOOKS = 3;
            float clear = 0;
            skylit = 0;
            for (int c = 0; c < CLOUD_LOOKS; c++) {
                float3 p = d * lerp(from, to, (float(c) + 0.5) / CLOUD_LOOKS);
                clear += cloud_sunlight(weather, frame, depths, tiling, p) / CLOUD_LOOKS;
                skylit += cloud_skylight(weather, frame, depths, tiling, p) / CLOUD_LOOKS;
            }
            sunlit *= clear;
#endif
            add_stretch(open, q, air_source(air, q, transmittance, multiple, linear_clamp, at, mu_s, phases, 1, 1), to - from);
            add_stretch(a, q, air_source(air, q, transmittance, multiple, linear_clamp, at, mu_s, phases, sunlit, skylit), to - from);
        }
        begin = end;
        light[uint3(id.xy, z)] = float4(sqrt(max(a.light, 0)), saturate(dot(a.light, LUMA) / max(dot(open.light, LUMA), 1e-12)));
        through[uint3(id.xy, z)] = float4(a.through, 1);
    }
}
