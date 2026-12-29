// Fills the tables of the atmosphere. The first three depend on the air alone, the
// sky view also on the sun and the height of the camera.
#include "atmosphere.slang"

struct Table_View {
    float height, mu_s;  // camera height (m) and cosine of the sun to the zenith
    float steps, unused;
};

ConstantBuffer<Atmosphere> air;
ConstantBuffer<Table_View> view;
Texture2D<float4>   transmittance;
Texture2D<float4>   multiple;
RWTexture2D<float4> output;
SamplerState        linear_clamp;

bool outside(uint2 id, out float2 size) {
    uint w, h;
    output.GetDimensions(w, h);
    size = float2(w, h);
    return id.x >= w || id.y >= h;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void gen_transmittance(uint3 id : SV_DispatchThreadID) {
    float2 size;
    if (outside(id.xy, size)) return;
    float2 x = float2(id.xy) / (size - 1);
    float R = air.shape.x, H = air.shape.y;
    float full = sqrt(H * (2 * R + H)), rho = full * x.y;
    float h = rho * rho / (R + sqrt(R * R + rho * rho));
    float least = H - h, d = least + x.x * (rho + full - least);
    float mu = d <= 0 ? 1 : clamp(((full - rho) * (full + rho) - d * d) / (2 * (R + h) * d), -1, 1);

    // Simpson's rule in stretches that grow away from the start.
    const int STEPS = 128;
    float3 depth = 0;
    float before = 0;
    float3 left = medium_at(air, h).extinction;
    for (int i = 1; i <= STEPS; i++) {
        float t = float(i) / STEPS;
        t = d * t * t;
        float3 middle = medium_at(air, max(height_at(air, h, mu, 0.5 * (before + t)), 0)).extinction;
        float3 right = medium_at(air, max(height_at(air, h, mu, t), 0)).extinction;
        depth += (left + 4 * middle + right) * ((t - before) / 6);
        before = t;
        left = right;
    }
    output[id.xy] = float4(exp(-depth), 1);
}

// Evenly spread directions.
float3 sphere_direction(int i, int count) {
    float z = 1 - 2 * (float(i) + 0.5) / float(count), a = float(i) * 2.399963229728653;
    float r = sqrt(max(1 - z * z, 0));
    return float3(r * cos(a), r * sin(a), z);
}

// Light that has been scattered twice or more, taken as even in all directions from the
// second time on. The rest of the series is a geometric sum.
[shader("compute")]
[numthreads(8, 8, 1)]
void gen_multiple(uint3 id : SV_DispatchThreadID) {
    float2 size;
    if (outside(id.xy, size)) return;
    float h, mu_s;
    sun_from_uv(air, float2(id.xy) / (size - 1), h, mu_s);
    h = clamp(h, 1, air.shape.y - 1);
    float3 sun = float3(sqrt(max(1 - mu_s * mu_s, 0)), 0, mu_s);
    float  r = air.shape.x + h;

    const int DIRECTIONS = 96, STEPS = 24;
    float3 second = 0, again = 0;
    for (int i = 0; i < DIRECTIONS; i++) {
        float3 d = sphere_direction(i, DIRECTIONS);
        float  nu = dot(d, sun);
        bool   hits = d.z < horizon_mu(air, h);
        float  to = hits ? distance_to_ground(air, h, d.z) : distance_to_top(air, h, d.z);
        float2 phases = float2(rayleigh_phase(nu), mie_phase(air.mie.w, nu));
        Air once = {float3(0), float3(1)}, even = {float3(0), float3(1)};
        float before = 0;
        for (int k = 0; k < STEPS; k++) {
            float end = float(k + 1) / STEPS;
            end = to * end * end;
            float t = 0.5 * (before + end);
            float z = max(height_at(air, h, d.z, t), 0);
            float ms = clamp((r * mu_s + t * nu) / (air.shape.x + z), -1, 1);
            Medium q = medium_at(air, z);
            float3 lit = transmittance_to_sun(air, transmittance, linear_clamp, z, ms);
            add_stretch(once, q, lit * (q.rayleigh * phases.x + q.mie * phases.y), end - before);
            add_stretch(even, q, q.rayleigh + q.mie, end - before);
            before = end;
        }
        if (hits) {
            float ms = clamp((r * mu_s + to * nu) / air.shape.x, -1, 1);
            once.light += once.through * air.albedo.rgb / PI * max(ms, 0) * transmittance_to_sun(air, transmittance, linear_clamp, 0, ms);
        }
        second += once.light;
        again += even.light;
    }
    // The mean over the sphere times the even phase function 1/4 pi, integrated over 4 pi.
    second /= DIRECTIONS;
    again /= DIRECTIONS;
    output[id.xy] = float4(sqrt(second / max(1 - again, 0.02)), 1);
}

// Light of the whole sky on level ground.
[shader("compute")]
[numthreads(8, 8, 1)]
void gen_irradiance(uint3 id : SV_DispatchThreadID) {
    float2 size;
    if (outside(id.xy, size)) return;
    float h, mu_s;
    sun_from_uv(air, float2(id.xy) / (size - 1), h, mu_s);
    float3 sun = float3(sqrt(max(1 - mu_s * mu_s, 0)), 0, mu_s);
    const int DIRECTIONS = 128;
    float3 sum = 0;
    for (int i = 0; i < DIRECTIONS; i++) {
        // Directions as dense as their share of the light, so all count the same.
        float  z = sqrt(1 - (float(i) + 0.5) / DIRECTIONS), a = float(i) * 2.399963229728653;
        float3 d = float3(sqrt(1 - z * z) * float2(cos(a), sin(a)), z);
        Air_Ray ray = {h, d.z, mu_s, dot(d, sun)};
        sum += march(air, transmittance, multiple, linear_clamp, ray, 0, distance_to_top(air, h, d.z), 20, 2, 0.5).light;
    }
    output[id.xy] = float4(sqrt(sum * (PI / DIRECTIONS)), 1);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void gen_sky_view(uint3 id : SV_DispatchThreadID) {
    float2 size;
    if (outside(id.xy, size)) return;
    float mu, azimuth;
    sky_from_texel(air, view.height, float2(id.xy), size, mu, azimuth);
    float nu = mu * view.mu_s + sqrt(max((1 - mu * mu) * (1 - view.mu_s * view.mu_s), 0)) * azimuth;
    Air_Ray ray = {view.height, mu, view.mu_s, nu};
    // Rows of the lower half reach the ground even where rounding says otherwise.
    bool  down = float(id.y) >= size.y * 0.5;
    float to = down ? distance_to_ground(air, view.height, mu) : distance_to_top(air, view.height, mu);
    Air a = march(air, transmittance, multiple, linear_clamp, ray, 0, to, int(view.steps), lerp(2, 1, saturate(view.height / 20000)), 0.5);
    output[id.xy] = float4(sqrt(max(a.light, 0) / sky_shape(air, nu)), 1);
}
