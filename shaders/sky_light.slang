// Light of the sky for surfaces: a picture of everything around the camera, its light on a
// plane as harmonics, and blurred copies for rough reflections. The sun itself is left out.
#include "atmosphere.slang"
#include "lighting_common.slang"

struct Capture {
    float4 info;  // x: roughness, y: samples, z: steps through the air, w: share of the new light when it is blended in
};

ConstantBuffer<Frame>      frame;
ConstantBuffer<Atmosphere> air;
#if WEATHER
#include "clouds_march.slang"
#endif
ConstantBuffer<Capture>    capture;
RWStructuredBuffer<float4> harmonics;
Texture2D<float4>   transmittance;
Texture2D<float4>   multiple;
Texture2D<float4>   irradiance;
Texture2D<float4>   around;        // square root of the radiance, as an octahedron
RWTexture2D<float4> around_out;
RWTexture2DArray<float4> mirror;
SamplerState        linear_clamp;

[shader("compute")]
[numthreads(8, 8, 1)]
void look_around(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    around_out.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    float3 d = mirror_direction(float2(id.xy), float(w));
    // From space, the light at the ground below is what matters.
    float height = min(max(frame.view.x, 0), air.shape.y * 0.5);
    Air_Ray ray = {height, dot(d, frame.up.xyz), dot(frame.sun.xyz, frame.up.xyz), dot(d, frame.sun.xyz)};
    Air a = whole_ray(air, transmittance, multiple, irradiance, linear_clamp, ray, 1e12, int(capture.info.z), 0.5, true);
#if WEATHER
    Marched c = march_all(frame, air, transmittance, irradiance, linear_clamp, ray, d, 1e9, 20, 0, false, 0.5);
    // Air and ground below the clouds only get what these let through.
    float dim = cloud_skylight(weather, frame, depths, tiling, d * 100);
    if (ray.mu < horizon_mu(air, height)) {
        float t = min(distance_to_ground(air, height, ray.mu), 60000);
        a.light *= diffused(depth_to_sun(weather, frame, depths, tiling, d * t));
    } else if (c.weight > 0) {
        Air front = whole_ray(air, transmittance, multiple, irradiance, linear_clamp, ray, c.far / c.weight, 6, 0.5, false);
        a.light = front.light * dim * (1 - c.through) + front.through * c.light + c.through * a.light;
    }
#endif
    around_out[id.xy] = float4(sqrt(max(a.light, 0)), 1);
}

void keep_new(int i, float4 v) {
    harmonics[i] = capture.info.w >= 1 ? v : lerp(harmonics[i], v, capture.info.w);
}

[shader("compute")]
[numthreads(1, 1, 1)]
void project() {
    uint w, h;
    around.GetDimensions(w, h);
    float3 sum[9] = {float3(0), float3(0), float3(0), float3(0), float3(0), float3(0), float3(0), float3(0), float3(0)};
    float weight = 0;
    for (uint y = 1; y < h - 1; y++) for (uint x = 1; x < w - 1; x++) {
        float3 d = mirror_direction(float2(x, y), float(w));
        float3 l = squared(around.Load(int3(x, y, 0)).rgb);
        // Texels near the folds of the octahedron cover more of the sphere.
        float s = abs(d.x) + abs(d.y) + abs(d.z);
        float solid = s * s * s;
        weight += solid;
        l *= solid;
        sum[0] += l;
        sum[1] += l * d.y; sum[2] += l * d.z; sum[3] += l * d.x;
        sum[4] += l * (d.x * d.y); sum[5] += l * (d.y * d.z); sum[6] += l * (3 * d.z * d.z - 1);
        sum[7] += l * (d.x * d.z); sum[8] += l * (d.x * d.x - d.y * d.y);
    }
    // Squares of the basis constants, times the cosine lobe (Ramamoorthi and Hanrahan 2001).
    const float A0 = PI * 0.282095 * 0.282095, A1 = 2 * PI / 3 * 0.488603 * 0.488603, A2 = PI / 4;
    float k = 4 * PI / weight;
    keep_new(0, float4(sum[0] * (k * A0), 0));
    keep_new(1, float4(sum[1] * (k * A1), 0));
    keep_new(2, float4(sum[2] * (k * A1), 0));
    keep_new(3, float4(sum[3] * (k * A1), 0));
    keep_new(4, float4(sum[4] * (k * A2 * 1.092548 * 1.092548), 0));
    keep_new(5, float4(sum[5] * (k * A2 * 1.092548 * 1.092548), 0));
    keep_new(6, float4(sum[6] * (k * A2 * 0.315392 * 0.315392), 0));
    keep_new(7, float4(sum[7] * (k * A2 * 1.092548 * 1.092548), 0));
    keep_new(8, float4(sum[8] * (k * A2 * 0.546274 * 0.546274), 0));
}

// One layer: the sky as a surface of that roughness mirrors it, seen straight on.
[shader("compute")]
[numthreads(8, 8, 1)]
void blur(uint3 id : SV_DispatchThreadID) {
    uint w, h, n;
    mirror.GetDimensions(w, h, n);
    if (id.x >= w || id.y >= h) return;
    uint layer = uint(capture.info.x * float(MIRROR_LAYERS - 1) + 0.5);
    float3 d = mirror_direction(float2(id.xy), float(w));
    int count = layer == 0 ? 1 : int(capture.info.y);
    float a = capture.info.x * capture.info.x;
    float3 t = normalize(cross(abs(d.z) < 0.9 ? float3(0, 0, 1) : float3(1, 0, 0), d)), b = cross(d, t);
    float3 sum = 0;
    float weight = 0;
    for (int i = 0; i < count; i++) {
        float u = (float(i) + 0.5) / count, phi = float(i) * 2.399963229728653;
        float c = layer == 0 ? 1 : sqrt((1 - u) / (1 + (a * a - 1) * u)), s = sqrt(max(1 - c * c, 0));
        float3 m = t * (s * cos(phi)) + b * (s * sin(phi)) + d * c;
        float3 l = 2 * dot(d, m) * m - d;
        float nl = dot(d, l);
        if (nl <= 0) continue;
        sum += squared(around.SampleLevel(linear_clamp, mirror_uv(l, float(w)), 0).rgb) * nl;
        weight += nl;
    }
    mirror[uint3(id.xy, layer)] = float4(sqrt(sum / max(weight, 1e-6)), 1);
}
