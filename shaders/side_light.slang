// Lights what a mirror or one side of a probe sees. Simpler than lighting.slang: single looks into the shadow maps, and
// shiny things show only the sky and the light of the probes for indirect light. So a mirror never needs another mirror.
#include "atmosphere.slang"
#include "lighting_common.slang"
#include "shadow_common.slang"
#if WEATHER
#include "clouds_common.slang"
#include "ground_weather.slang"
#endif
#if INDIRECT
#include "indirect_common.slang"
#endif

struct Side {
    float4 plane;  // of the mirror; light on its way has been through the air only from there on
    float4 info;   // x: layer of the mirror, or side of the probe, y: steps through the air
};

ConstantBuffer<Frame>      frame;
ConstantBuffer<Side>       side;
ConstantBuffer<Atmosphere> air;
ConstantBuffer<Shadows>    shadows;
StructuredBuffer<float4>   harmonics;
#if WEATHER
ConstantBuffer<Weather>    weather;
#endif
#if INDIRECT
ConstantBuffer<Relief>     relief;
#endif
Texture2D<float>           depth;
Texture2D<float4>          colors;
Texture2D<float4>          normals;
Texture2DArray<float>      shadow_maps;
Texture2D<float4>          transmittance;
Texture2D<float4>          multiple;
Texture2D<float4>          irradiance;
Texture2DArray<float4>     mirror;
#if WEATHER
Texture3D<float2>          cloud_light;
Texture2DArray<float4>     weather_map;
Texture3D<float>           detail;
#endif
#if INDIRECT
Texture2DArray<float>      heights;
Texture3D<float4>          probes[3];
#endif
#if PLANAR
RWTexture2DArray<float4>   out_light;
RWTexture2DArray<float>    out_far;
#else
RWTexture2D<float4>        out_light;
#endif
SamplerState               linear_clamp;
SamplerState               tiling;

// Radiance for a sun of 1 lux, and 1 where something stands. The open sky is left to whoever looks at this, who knows
// how it is now.
float4 seen_at(int2 pixel, out float far) {
    far = 60000;
    float z = depth.Load(int3(pixel, 0));
    if (z <= 0) return 0;
    float3 ray = view_ray(frame, (float2(pixel) + 0.5) / float2(frame.size.xy)) * (frame.view.y / z);
    float3 p = frame.eye.xyz + ray, up = normalize(frame.up.xyz * (air.shape.x + frame.view.x) + p), l = frame.sun.xyz;
    far = length(ray);
    float3 d = ray / far;
    Surface s = unpack_surface(colors.Load(int3(pixel, 0)), normals.Load(int3(pixel, 0)));
    float R = air.shape.x, h = max(frame.view.x + dot(p, frame.up.xyz) + dot(p, p) / (2 * R), 0), mu_s = dot(up, l);
    float texel = far * frame.view.w;
#if WEATHER
    weather_surface(s, weather, weather_map, detail, linear_clamp, tiling, p, up, height_of(weather, frame, p), texel);
#endif

    float lit = 1;
    if (shadows.count.w > 0 && (dot(s.normal, l) > 0 || s.kind == LEAF)) {
        lit = sunlit_simple(shadows, shadow_maps, linear_clamp, p + s.normal * (0.03 + texel), 0);
        if (shadows.count.w > 1) {
            Cascade c = shadows.cascades[shadows.count.x];
            if (cascade_edge(c, p) < 0.97) {
                float3 q = cascade_place(c, p + s.normal * (0.03 + texel));
                lit = min(lit, compare_texels(shadow_maps, linear_clamp, q.xy, shadows.count.x, q.z + c.info.x * 2 / c.info.y, float(shadows.count.z)));
            }
        }
    }
#if WEATHER
    lit *= cloud_sunlight(weather, frame, cloud_light, tiling, p);
#endif
    float3 sun = transmittance_to_sun(air, transmittance, linear_clamp, h, mu_s) * lit;

    float3 here = read_sun_table(air, irradiance, linear_clamp, max(frame.view.x, 0), dot(frame.up.xyz, l));
    float3 scale = clamp(read_sun_table(air, irradiance, linear_clamp, h, mu_s) / max(here, 1e-12), 0.25, 4);
    float3 r = reflect(d, s.normal);
    float3 plane = sky_on_plane(harmonics, s.normal) * scale, back = sky_on_plane(harmonics, -s.normal) * scale;
    float3 seen = sky_in_mirror(mirror, linear_clamp, r, s.roughness) * scale;
#if INDIRECT
    Bounced around = bounced_at(relief, heights, probes, linear_clamp, tiling, p, s.normal);
    plane = max(plane + bounced_on_plane(relief, around, s.normal), 0);
    if (s.kind == LEAF) back = max(back + bounced_on_plane(relief, around, -s.normal), 0);
    seen = max(seen + bounced_on_plane(relief, around, r) / PI, 0);
#endif
    float3 color = reflect_light(s, -d, l, frame.sun.w) * sun + reflect_sky(s, -d, plane, back, seen);

    // The air on the way from there to the mirror, or to the middle of the probe.
    float  first = 0;
#if PLANAR
    float  sinks = dot(side.plane.xyz, d);
    first = clamp(sinks > 1e-5 ? -(dot(side.plane.xyz, frame.eye.xyz) + side.plane.w) / sinks : 0, 0, far);
#endif
    float3 begin = frame.eye.xyz + d * first;
    float  high = max(frame.view.x + dot(begin, frame.up.xyz), 0);
    Air_Ray way = {high, dot(d, frame.up.xyz), dot(l, frame.up.xyz), dot(d, l)};
    Air a = whole_ray(air, transmittance, multiple, irradiance, linear_clamp, way, far - first, int(side.info.y), 0.5, false);
    return float4(min(color * a.through + a.light, 1000), 1);
}

#if PLANAR
[shader("compute")]
[numthreads(8, 8, 1)]
void light_side(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= frame.size.xy)) return;
    float  far;
    float4 c = seen_at(int2(id.xy), far);
    out_light[uint3(id.xy, uint(side.info.x))] = c;
    out_far[uint3(id.xy, uint(side.info.x))] = far;
}
#else
// Fills the part of the octahedron that this side of the cube covers.
[shader("compute")]
[numthreads(8, 8, 1)]
void light_side(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    out_light.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    float3 d = mirror_direction(float2(id.xy), float(w)), a = abs(d);
    int    axis = a.x >= a.y && a.x >= a.z ? 0 : a.y >= a.z ? 1 : 2;
    if (axis * 2 + (d[axis] < 0 ? 1 : 0) != int(side.info.x)) return;
    float4 sum = 0;
    for (int i = 0; i < 4; i++) {
        d = mirror_direction(float2(id.xy) + float2(i & 1, i >> 1) * 0.5 - 0.25, float(w));
        d /= max(dot(d, frame.ray_z.xyz), 1e-3);
        float2 at = float2(dot(d, frame.ray_x.xyz) / dot(frame.ray_x.xyz, frame.ray_x.xyz), -dot(d, frame.ray_y.xyz) / dot(frame.ray_y.xyz, frame.ray_y.xyz)) * 0.5 + 0.5;
        float  far;
        sum += 0.25 * seen_at(clamp(int2(at * float2(frame.size.xy)), 0, int2(frame.size.xy) - 1), far);
    }
    out_light[id.xy] = sum;
}
#endif
