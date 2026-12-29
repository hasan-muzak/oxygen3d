// Tables that only depend on the planet: built once.
#include "atmosphere_common.slang"

ConstantBuffer<Frame> frame;
RWTexture2D<float4>   output;
Texture2D<float4>     transmittance;
SamplerState          linear_clamp;

[shader("compute")]
[numthreads(8, 8, 1)]
void build_transmittance(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    output.GetDimensions(w, h);
    float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
    float2 uv = float2(id.xy) / float2(w - 1, h - 1);
    float H = sqrt(top * top - bottom * bottom);
    float rho = H * uv.y;
    float r = sqrt(rho * rho + bottom * bottom);
    float d_min = top - r, d_max = rho + H;
    float d = d_min + uv.x * (d_max - d_min);
    float mu = d == 0 ? 1 : clamp((H * H - rho * rho - d * d) / (2 * r * d), -1, 1);

    const int STEPS = 64;
    float3 depth = 0;
    for (int i = 0; i < STEPS; i++) {
        float t = d * (i + 0.5) / STEPS;
        float height = sqrt(r * r + t * t + 2 * r * mu * t) - bottom;
        depth += medium_at(height).extinction * d / STEPS;
    }
    output[id.xy] = float4(exp(-depth), 1);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void build_multi_scatter(uint3 id : SV_DispatchThreadID) {
    float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
    float2 uv = float2(id.xy) / 31.0;
    float mu = uv.x * 2 - 1;
    float3 sun = float3(sqrt(max(0, 1 - mu * mu)), 0, mu);
    float3 p0 = float3(0, 0, bottom + 0.01 + uv.y * (top - bottom - 0.02));

    const int DIRS = 64, STEPS = 20;
    float3 second = 0, transfer = 0;
    for (int k = 0; k < DIRS; k++) {
        // Even spread over the sphere.
        float z = 1 - 2 * (k + 0.5) / DIRS;
        float a = k * 2.39996323;
        float s = sqrt(1 - z * z);
        float3 d = float3(s * cos(a), s * sin(a), z);

        float2 ground = hit_sphere(p0, d, bottom);
        float2 sky = hit_sphere(p0, d, top);
        bool hits_ground = ground.x <= ground.y && ground.x > 0;
        float t_max = hits_ground ? ground.x : sky.y;
        float dt = t_max / STEPS;
        float3 t = 1;
        for (int i = 0; i < STEPS; i++) {
            float3 p = p0 + d * (i + 0.5) * dt;
            Medium m = medium_at(max(0, length(p) - bottom));
            float3 scatter = m.rayleigh + m.mie;
            float3 step_t = exp(-m.extinction * dt);
            float3 weight = t * (1 - step_t) / max(m.extinction, 1e-7);
            second += weight * scatter * sun_transmittance(transmittance, linear_clamp, p, sun, bottom, top) / (4 * PI);
            transfer += weight * scatter;
            t *= step_t;
        }
        if (hits_ground) {
            float3 p = p0 + d * t_max;
            float3 n = normalize(p);
            second += t * GROUND_ALBEDO / PI * saturate(dot(n, sun))
                    * sun_transmittance(transmittance, linear_clamp, p, sun, bottom, top);
        }
    }
    // The average over all directions is the isotropic light that arrives here.
    second /= DIRS;
    transfer /= DIRS;
    output[id.xy] = float4(second / (1 - transfer), 1);
}
