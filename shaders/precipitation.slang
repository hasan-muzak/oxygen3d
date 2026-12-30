// Rain and snow close to the camera, drawn over the finished picture, where they are sharp and
// leave no trails. Nothing is stored: where a drop is follows from its number and how far all have fallen.
// Farther away, rain is a veil in the fog volume.
#include "atmosphere.slang"
#include "lighting_common.slang"
#include "shadow_common.slang"
#include "clouds_common.slang"
#include "indirect_common.slang"
#include "display.slang"

static const int BOXES = 3;

// Must match Precipitation_Constants in engine/render/precipitation.odin.
struct Precipitation {
    float4 boxes[BOXES];  // xyz: how far the drops have moved past the camera, in boxes, w: width (m)
    float4 fall;          // xyz: movement against the camera while the shutter is open (m), w: 1 for snow
    float4 splash;        // xy: camera on the plane of the relief, in boxes, z: width (m), w: seconds
    float4 info;          // x: number of drops, y: rate when all of them show (mm/h), zw: size of the picture
};

ConstantBuffer<Frame>         frame;
ConstantBuffer<Atmosphere>    air;
ConstantBuffer<Weather>       weather;
ConstantBuffer<Relief>        relief;
ConstantBuffer<Shadows>       shadows;
ConstantBuffer<Precipitation> drops;
StructuredBuffer<Exposure>    exposure;
StructuredBuffer<float4>      harmonics;
Texture2D<float>              depth;
Texture2DArray<float4>        map;
Texture3D<float2>             cloud_light;
Texture2D<float4>             transmittance;
Texture2DArray<float>         shadow_maps;
Texture2DArray<float>         relief_heights;
Texture2DArray<float4>        relief_colors;
Texture3D<float4>             table;
SamplerState                  linear_clamp;
SamplerState                  tiling;

struct Varyings {
    float4 position : SV_Position;
    float2 at       : TEXCOORD0;  // -1 to 1 across the quad
    nointerpolation float4 color : TEXCOORD1;
    nointerpolation float2 more  : TEXCOORD2;  // x: distance along the view axis (m), y: age of a splash or -1
};

float3 randoms(uint i, uint k) {
    uint3 v = uint3(i, i * 7u + k, k * 131u + 17u) * 1664525u + 1013904223u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    v ^= v >> 16;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    return float3(v >> 8) / 16777216.0;
}

float henyey(float g, float nu) { return (1 - g * g) / (4 * PI * pow(max(1 + g * g - 2 * g * nu, 1e-4), 1.5)); }

// Luminance of a drop: it shows the sky upside down, and flares up when the sun is behind it.
float3 drop_light(float3 p, bool snow) {
    float mu_s = dot(frame.up.xyz, frame.sun.xyz);
    float3 sun = transmittance_to_sun(air, transmittance, linear_clamp, max(frame.view.x, 0), mu_s) * cloud_sunlight(weather, frame, cloud_light, tiling, p);
    if (shadows.count.w > 0 && dot(sun, float3(1)) > 0) sun *= sunlit_simple(shadows, shadow_maps, linear_clamp, p, 0);
    float nu = dot(normalize(p), frame.sun.xyz);
    float phase = snow ? 0.5 * henyey(0.6, nu) + 0.5 / (4 * PI) : 0.85 * henyey(0.8, nu) + 0.15 / (4 * PI);
    float3 sky = max(harmonics[0].rgb, 0) / PI;
    sky += flash_at(weather, p) / (2 * PI);
    return (sun * phase + sky * (snow ? 0.95 : 1.05)) * frame.sun_color.rgb;
}

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Varyings o;
    o.position = float4(0, 0, -1, 1); // outside
    // One triangle around the square from -1 to 1: half the work of two.
    static const float2 CORNERS[3] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
    o.at = CORNERS[vertex];
    o.color = 0; o.more = float2(0, -1);
    bool  snow = drops.fall.w > 0;
    float rate = weather_at(weather, map, linear_clamp, float3(0), SKY).w;
    float shown = pow(saturate(rate / drops.info.y), 0.6);
    float pixel = 2 * length(frame.ray_y.xyz) / drops.info.w;
#if SPLASHES
    // A new place every time.
    float3 r = randoms(instance, 5);
    float  time = drops.splash.w * 5 + r.x * 64, age = frac(time);
    float3 q = randoms(instance, 100u + uint(time));
    if (q.z > shown) return o;
    float2 at = (frac(q.xy - drops.splash.xy) - 0.5) * drops.splash.z;
    int    k = relief_map(relief, at, 0);
    if (k < 0) return o;
    float3 p = relief.east.xyz * at.x + relief.north.xyz * at.y + relief.up.xyz * relief_height(relief, relief_heights, linear_clamp, k, at);
    // The maps are coarse; what stands in the picture there is right.
    float4 c = mul(frame.view_proj, float4(p, 1));
    if (c.w <= 0.1 || any(abs(c.xy) > c.w)) return o;
    float2 uv = c.xy / c.w * float2(0.5, -0.5) + 0.5;
    float  z = depth.SampleLevel(linear_clamp, uv, 0);
    if (z <= 0) return o;
    float3 seen = view_ray(frame, uv) * (frame.view.y / z);
    if (length(seen - p) > 0.8 + 0.05 * length(p)) return o;
    float  size = lerp(0.012, 0.035, q.z / max(shown, 1e-3)) * (0.5 + age), far = length(seen);
    float  wide = max(size, pixel * far);
    float3 side = normalize(cross(seen, frame.up.xyz));
    float3 world = seen + side * (o.at.x * wide) + frame.up.xyz * ((o.at.y * 0.5 + 0.5) * wide * 1.6);
    float  alpha = 0.55 * (1 - age) * saturate(2 - 2 * far / (drops.splash.z * 0.5)) * min(size * size / (wide * wide), 1);
    o.more.y = age;
    p = seen;
#else
    int    box = instance % 8 < 3 ? 0 : instance % 8 < 5 ? 1 : 2;
    float3 r = randoms(instance, 1), v = randoms(instance, 2);
    if (v.x > shown) return o;
    float  width = drops.boxes[box].w;
    float3 p = (frac(r + drops.boxes[box].xyz) - 0.5) * width;
    if (snow) {
        // Flakes sail from side to side.
        float a = 2 * PI * (frame.wind.w * (0.3 + 0.1 * floor(v.y * 4)) + v.z);
        p += (normalize(cross(frame.up.xyz, float3(0.31, 0.2, 0.93))) * sin(a) + float3(0.6, -0.5, 0.2) * cos(a * 2)) * 0.12;
    }
    float  far = length(p);
    float3 along = drops.fall.xyz;
    float  size = snow ? lerp(0.003, 0.010, v.y * v.y) : lerp(0.0008, 0.0016, v.y), wide = max(size, pixel * far * 0.55);
    float3 direction = normalize(along + 1e-6), side = normalize(cross(p, direction));
    float  half_ = snow ? max(length(along) * 0.5, wide) : length(along) * lerp(0.35, 0.6, v.z);
    float3 world = p + side * (o.at.x * wide) + direction * (o.at.y * half_);
    float  alpha = (snow ? 0.95 * wide / max(half_, wide) : 0.62) * min(size / wide, 1) * (snow ? min(size / wide, 1) : 1);
    alpha *= saturate(2.4 - 2.4 * far / (width * 0.5)) * smoothstep(0.25, 0.8, far);
    int k = relief_map(relief, to_relief(relief, p).xy, 0);
    if (k >= 0) {
        float3 q = to_relief(relief, p);
        if (q.z < relief_height(relief, relief_heights, linear_clamp, k, q.xy)) return o;
        // The crowns of a forest hold much of it back.
        alpha *= 1 - (snow ? 0.3 : 0.55) * relief_colors.SampleLevel(linear_clamp, float3(relief_uv(relief, k, q.xy), k), 0).a;
    }
#endif
    if (alpha < 0.004) return o;
    o.position = mul(frame.view_proj, float4(world, 1));
    o.position.xy -= frame.jitter.xy * o.position.w;
    o.more.x = o.position.w;
    o.color = float4(to_display(table, linear_clamp, drop_light(p, snow) * exposure[0].now), saturate(alpha));
    return o;
}

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    if (any(abs(i.at) > 1)) discard;
    float2 uv = i.position.xy / drops.info.zw;
    float  z = depth.SampleLevel(linear_clamp, uv, 0), a = i.color.a;
#if SPLASHES
    // A ring that opens, and droplets thrown up from it.
    float2 q = i.at;
    float  ring = exp(-pow((length(float2(q.x, (q.y + 0.85) * 2.6)) - 0.25 - 0.6 * i.more.y) * 7, 2));
    float  up = 0;
    for (int k = 0; k < 4; k++) {
        float s = (float(k) - 1.5) * 0.55, t = i.more.y;
        float2 c = float2(s * t * 1.3, -0.85 + (2.6 + 0.4 * float(k & 1)) * t - 2.6 * t * t);
        up += exp(-dot(q - c, q - c) * 70);
    }
    a *= saturate(ring * 0.7 + up);
    a *= z > 0 ? saturate((frame.view.y / z - i.more.x) * 4 + 1) : 1;
#else
    a *= drops.fall.w > 0 ? 1 - smoothstep(0.3, 1, length(i.at)) : (1 - i.at.x * i.at.x) * (1 - i.at.y * i.at.y);
    a *= z > 0 ? saturate((frame.view.y / z - i.more.x) * 6) : 1;
#endif
    return float4(i.color.rgb, a);
}
