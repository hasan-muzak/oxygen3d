// Renews the light that leaves the ground in one map, then the probes of one grid.
#include "atmosphere.slang"
#include "lighting_common.slang"
#include "shadow_common.slang"
#include "indirect_common.slang"
#if WEATHER
#include "clouds_common.slang"
#include "ground_weather.slang"
#endif

ConstantBuffer<Frame>       frame;
ConstantBuffer<Atmosphere>  air;
ConstantBuffer<Relief>      relief;
ConstantBuffer<Shadows>     shadows;
#if WEATHER
ConstantBuffer<Weather>     weather;
#endif
StructuredBuffer<float4>    harmonics;
Texture2DArray<float>       heights;
#if PROBES
Texture2D<float4>           around;      // square root of the light from every direction, as on a plain
Texture2DArray<float4>      light;
RWTexture3D<float4>         out_probes[3];
#else
Texture2DArray<float4>      colors;
Texture2DArray<float4>      normals;
Texture2DArray<float>       shadow_maps;
Texture2D<float4>           transmittance;
Texture2D<float4>           irradiance;
Texture3D<float4>           probes[3];
#if WEATHER
Texture3D<float2>           cloud_light;
Texture2DArray<float4>      map;
#endif
RWTexture2DArray<float4>    out_light;
#endif
SamplerState                linear_clamp;
SamplerState                tiling;

#if !PROBES
[shader("compute")]
[numthreads(8, 8, 1)]
void light_ground(uint3 id : SV_DispatchThreadID) {
    int   k = int(relief.info.x);
    float size = relief.info.w;
    if (any(float2(id.xy) >= size)) return;
    float2 uv = (float2(id.xy) + 0.5) / size, away = (uv - relief.maps[k].xy) * relief.maps[k].w;
    float3 q = float3(away.x, -away.y, 0);
    q.z = relief_height(relief, heights, linear_clamp, k, q.xy);
    float3 p = relief.east.xyz * q.x + relief.north.xyz * q.y + relief.up.xyz * q.z;
    float4 color = colors.Load(int4(int2(id.xy), k, 0));
    float3 n = from_octahedron(normals.Load(int4(int2(id.xy), k, 0)).xy * 2 - 1);
    // A forest from above: dark leaves instead of the ground below, lit from everywhere.
    const float3 LEAVES = float3(0.040, 0.065, 0.018);
    float3 albedo = lerp(color.rgb * color.rgb, LEAVES, color.a * 0.85);
    n = normalize(lerp(n, relief.up.xyz, color.a * 0.5));

    float R = air.shape.x;
    float3 up = normalize(p + frame.up.xyz * (R + frame.view.x));
#if WEATHER
    // Snow and water without their fine patterns.
    float deep = snow_depth(weather_at(weather, map, linear_clamp, p, SNOW), height_of(weather, frame, p));
    albedo *= lerp(1, lerp(float3(0.45), float3(0.85), sqrt(albedo)), weather_at(weather, map, linear_clamp, p, GROUND).z * 0.8);
    albedo = lerp(albedo, float3(0.86, 0.88, 0.90), saturate(deep * 14 - 0.1) * smoothstep(0.45, 0.8, dot(n, up)) * (1 - 0.5 * color.a));
#endif
    float h = max(frame.view.x + dot(p, frame.up.xyz) + dot(p, p) / (2 * R), 0), mu_s = dot(up, frame.sun.xyz), nl = dot(n, frame.sun.xyz);
    float3 e = 0;
    if (nl > 0) {
        float lit = 1;
        if (shadows.count.w > 0) {
            // The map whose texels are about as wide as those here.
            int first = 0;
            float texel = relief.maps[k].w / size;
            while (first < shadows.count.x - 1 && shadows.cascades[first].info.x < texel * 0.25) first++;
            lit = 0;
            for (int i = 0; i < 4; i++) {
                float2 o = (float2(i & 1, i >> 1) - 0.5) * 0.5 * texel;
                lit += 0.25 * sunlit_simple(shadows, shadow_maps, linear_clamp, p + relief.east.xyz * o.x + relief.north.xyz * o.y + n * texel * 0.3, first);
            }
        }
#if WEATHER
        lit *= cloud_sunlight(weather, frame, cloud_light, tiling, p);
#endif
        e = transmittance_to_sun(air, transmittance, linear_clamp, h, mu_s) * nl * lit;
    }
    // Light of the sky and of the bounces before this one.
    float3 here = read_sun_table(air, irradiance, linear_clamp, max(frame.view.x, 0), dot(frame.up.xyz, frame.sun.xyz));
    float3 scale = clamp(read_sun_table(air, irradiance, linear_clamp, h, mu_s) / max(here, 1e-12), 0.25, 4);
    e += max(sky_on_plane(harmonics, n) * scale + bounced_on_plane(relief, bounced_at(relief, heights, probes, linear_clamp, tiling, p, n), n), 0);
    out_light[uint3(id.xy, k)] = float4(sqrt(albedo / PI * e), 1);
}
#else
[shader("compute")]
[numthreads(4, 4, 3)]
void renew_probes(uint3 id : SV_DispatchThreadID) {
    int   g = int(relief.info.x), count = int(relief.info.z), rays = int(relief.info.y);
    if (any(int2(id.xy) >= count)) return;
    float4 grid = relief.grids[g];
    // The copy of this column that is nearest to the camera.
    float2 away = (float2(id.xy) + 0.5) / float(count) - grid.xy;
    away -= round(away);
    float2 at = away / grid.z;
    uint3  texel = uint3(id.xy, id.z + uint(g * PROBE_LAYERS));

    int k = relief_map(relief, at, grid.w * 0.1);
    if (k < 0) { for (int c = 0; c < 3; c++) out_probes[c][texel] = 0; return; }
    float ground = relief_height(relief, heights, linear_clamp, k, at);
    // Beside a wall, the lowest probe stands on top of it.
    for (int i = 0; i < 4; i++) ground = max(ground, relief_height(relief, heights, linear_clamp, k, at + (float2(i & 1, i >> 1) - 0.5) * grid.w * 0.4) - grid.w * 0.15);
    float3 p = float3(at, ground + grid.w * 0.3 * exp2(2 * float(id.z)));

    uint aw, ah;
    around.GetDimensions(aw, ah);
    float4 sum[3] = {float4(0), float4(0), float4(0)};
    for (int j = 0; j < rays; j++) {
        // Always the same directions: a probe is a little wrong rather than restless.
        float z = 1 - (2 * float(j) + 1) / float(rays), s = sqrt(1 - z * z), a = float(j) * 2.399963229728653;
        float3 d = float3(s * cos(a), s * sin(a), z);
        Ground_Hit hit = find_ground(relief, heights, linear_clamp, p, d, grid.w * 0.25, 1.45, 18);
        if (hit.map < 0) continue;
        float3 there = light.SampleLevel(linear_clamp, float3(relief_uv(relief, hit.map, hit.at), hit.map), 0).rgb;
        float3 world = relief.east.xyz * d.x + relief.north.xyz * d.y + relief.up.xyz * d.z;
        float3 plain = around.SampleLevel(linear_clamp, mirror_uv(world, float(aw)), 0).rgb;
        // Far away, the air in between makes everything look like the horizon.
        float3 differs = (there * there - plain * plain) * exp(-hit.t / 30000);
        for (int c = 0; c < 3; c++) sum[c] += differs[c] * float4(1, d);
    }
    // The same constants as in sky_light.slang: the result is light on a plane.
    const float A0 = PI * 0.282095 * 0.282095, A1 = 2 * PI / 3 * 0.488603 * 0.488603;
    float4 weight = float4(A0, float3(A1)) * (4 * PI / float(rays));

    // Whatever has come into the grid since the last time has no past.
    float2 was = away + relief.before[g].xy;
    bool fresh = relief.before[g].z > 0 || any(abs(was) > 0.5);
    for (int c = 0; c < 3; c++) {
        float4 now = sum[c] * weight;
        out_probes[c][texel] = fresh ? now : lerp(out_probes[c][texel], now, 0.4);
    }
}
#endif
