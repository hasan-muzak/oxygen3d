// Fills the fog volume: `scatter` finds the light in every cell, smoothed over time, `add_up` sums it along the rays.
#include "atmosphere.slang"
#include "lighting_common.slang"
#include "shadow_common.slang"
#include "clouds_common.slang"
#include "indirect_common.slang"
#include "fog_common.slang"

ConstantBuffer<Frame>       frame;
ConstantBuffer<Atmosphere>  air;
ConstantBuffer<Weather>     weather;
#if SCATTER
ConstantBuffer<Relief>      relief;
ConstantBuffer<Shadows>     shadows;
StructuredBuffer<float4>    harmonics;
Texture2DArray<float4>      map;
Texture3D<float>            detail;
Texture3D<float2>           cloud_light;
Texture2D<float4>           transmittance;
Texture2DArray<float>       relief_heights;
Texture2DArray<float4>      relief_colors;
Texture3D<float4>           probes[3];
Texture2DArray<float>       shadow_maps;
Texture3D<float4>           old;
RWTexture3D<float4>         cells;   // rgb: square root of the light one metre adds, a: what it takes away
SamplerState                linear_clamp;
SamplerState                tiling;

float henyey(float g, float nu) { return (1 - g * g) / (4 * PI * pow(max(1 + g * g - 2 * g * nu, 1e-4), 1.5)); }

[shader("compute")]
[numthreads(4, 4, 4)]
void scatter(uint3 id : SV_DispatchThreadID) {
    uint w, h, n;
    cells.GetDimensions(w, h, n);
    if (id.x >= w || id.y >= h || id.z >= n) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(w, h);
    float3 d = normalize(view_ray(frame, uv));
    // One place in the cell per frame; time averages them.
    float  noise = pixel_noise(float2(id.xy) + float(id.z) * 3.7, frame.size.w);
    float  near = id.z == 0 ? 0 : fog_distance(weather, float(id.z - 1) / float(n - 1)), far = fog_distance(weather, float(id.z) / float(n - 1));
    float  t = lerp(near, far, noise), middle = id.z == 0 ? 0.5 : sqrt(near * far);
    float3 p = d * t;
    float  height = height_of(weather, frame, p);
    float4 ground = weather_at(weather, map, linear_clamp, p, GROUND), sky = weather_at(weather, map, linear_clamp, p, SKY);
    Fog    f = fog_of(ground, sky);

    // Mist lies on the ground and fills the valleys.
    float3 q = to_relief(relief, p);
    int    k = relief_map(relief, q.xy, max(t * 0.02, 16));
    float  above = k < 0 ? height : q.z - relief_height(relief, relief_heights, linear_clamp, k, q.xy);
    float4 result = 0;
    if (height < weather.layer.x + 400 && above > -max(20, t * 0.05) - (far - near)) {
        float3 c = weather.mist.xyz + p * weather.mist.w;
        float  level = max(log2(max(far - near, t * frame.view.w * 8) * weather.mist.w * 64) - 1, 0);
        float  a = detail.SampleLevel(tiling, c, level), b = detail.SampleLevel(tiling, c * 5.3 + a * 0.1, level + 2.4);
        // Thin mist comes in banks; dense fog is even.
        float  banks = lerp(saturate((a * 0.7 + b * 0.3 - 0.30) * 3.2), 1, saturate(ground.x * 1.3 - 0.1));
        // Cold air flows downhill and takes the mist along: valleys fill, ridges stay clear.
        float  lower = 0;
        int    wide = max(k, 3);
        if (k >= 0 && relief.heights[3].z > 0 && relief.heights[RELIEF_MAPS - 1].z > 0) {
            if (wide == 3 && any(abs(relief_uv(relief, 3, q.xy) - 0.5) > 0.4)) wide = RELIEF_MAPS - 1;
            for (int i = 0; i < 4; i++) lower += 0.25 * relief_height(relief, relief_heights, linear_clamp, wide, q.xy + 900 * float2((i & 1) * 2 - 1, (i & 2) - 1));
            lower -= q.z - above;
        }
        float  deep = lerp(lerp(0.25, 2.0, smoothstep(-80, 160, lower)), 1, saturate(ground.x * 1.4 - 0.4));
        // Under trees, the air stays damp.
        float  forest = k < 0 ? 0 : relief_colors.SampleLevel(linear_clamp, float3(relief_uv(relief, k, q.xy), k), 0).a;
        deep *= 1 + 1.5 * forest;
        f.height += clamp(lower, 0, 300) * 0.25;
        float  mist = f.mist * deep * exp(-max(above, 0) / (f.height * lerp(0.6 + a, 1, ground.x))) * lerp(1, banks, 0.9);
        float  dust = f.dust * exp(-max(height, 0) / 900) * lerp(0.6, 1.4, a);
        float  rain = f.rain * saturate((weather.layer.x + 400 - height) / 400);
        float  sigma = mist + dust + rain;
        if (sigma > 1e-7) {
            float R = weather.center.w;
            float mu_s = (dot(frame.up.xyz, frame.sun.xyz) * (R + frame.view.x) + dot(p, frame.sun.xyz)) / (R + height), nu = dot(d, frame.sun.xyz);
            float3 sun = transmittance_to_sun(air, transmittance, linear_clamp, max(height, 0), mu_s) * cloud_sunlight(weather, frame, cloud_light, tiling, p);
            if (shadows.count.w > 0 && dot(sun, float3(1)) > 0) {
                int   soft = 0;
                float cell = 2 * t * length(frame.ray_x.xyz) / float(w);
                while (soft < shadows.count.x - 1 && shadows.cascades[soft].info.x * 3 < cell) soft++;
                sun *= sunlit_simple(shadows, shadow_maps, linear_clamp, p, soft);
            }
            float  clear = fog_sunlight(f, above, mu_s);
            float  phase = 0.75 * henyey(0.72, nu) + 0.25 / (4 * PI);
            // Light that the fog above has scattered already comes from everywhere.
            float3 light = sun * (phase * clear + (1 - clear) * 0.55 * saturate(mu_s + 0.1) / (4 * PI) * 4);
            // The sky, less of it below trees, and what the land around sends.
            float3 round = harmonics[0].rgb;
            if (relief.info.z > 0) {
                Bounced b = bounced_at(relief, relief_heights, probes, linear_clamp, tiling, p, frame.up.xyz);
                round = max(round + float3(b.c[0].x, b.c[1].x, b.c[2].x), 0);
            }
            light += round / PI * canopy_light(forest, saturate(above / 18));
            const float3 SAND = float3(1.0, 0.78, 0.52);
            light *= (mist + rain + dust * SAND * 0.95) / sigma;
            result = float4(sqrt(max(light * sigma, 0)), sigma);
        }
    }
    // What was here in the last frame.
    float4 before = mul(frame.previous_view_proj, float4(d * middle + frame.camera_step.xyz, 1));
    if (weather.drift.w == 0 && before.w > 0) {
        float2 was = before.xy / before.w * float2(0.5, -0.5) + 0.5;
        float  slice = fog_slice(weather, length(d * middle + frame.camera_step.xyz)) * float(n - 1);
        // Cell z spans the distances from z - 1 to z.
        if (all(was > 0) && all(was < 1)) result = lerp(old.SampleLevel(linear_clamp, float3(was, (id.z == 0 ? 0.5 : slice + 1) / float(n)), 0), result, 0.08);
    }
    cells[id] = result;
}
#else
Texture3D<float4>           cells;
RWTexture3D<float4>         sum;

[shader("compute")]
[numthreads(8, 8, 1)]
void add_up(uint3 id : SV_DispatchThreadID) {
    uint w, h, n;
    sum.GetDimensions(w, h, n);
    if (id.x >= w || id.y >= h) return;
    Air a = {float3(0), float3(1)};
    float3 d = normalize(view_ray(frame, (float2(id.xy) + 0.5) / float2(w, h)));
    float begin = 0;
    for (uint z = 0; z < n; z++) {
        float4 c = cells.Load(int4(int2(id.xy), z, 0));
        float end = fog_distance(weather, float(z) / float(n - 1)), x = c.a * (end - begin), keep = exp(-x);
        float path = x < 1e-3 ? (end - begin) * (1 - 0.5 * x) : (1 - keep) / c.a;
        // Lightning is over before the light of the cells could follow.
        a.light += a.through * (c.rgb * c.rgb + c.a * flash_at(weather, d * (0.5 * (begin + end))) / (4 * PI)) * path;
        a.through *= keep;
        begin = end;
        sum[uint3(id.xy, z)] = float4(sqrt(a.light), a.through.x);
    }
}
#endif
