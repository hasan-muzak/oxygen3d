// Physically based atmosphere after Hillaire 2020. All distances here are in km.
#ifndef OXYGEN_ATMOSPHERE
#define OXYGEN_ATMOSPHERE
#include "common.slang"

static const float3 RAYLEIGH   = float3(5.802, 13.558, 33.1) * 1e-3;
static const float  MIE_SCATTER = 3.996e-3;
static const float  MIE_EXTINCT = 4.44e-3;
static const float3 OZONE      = float3(0.650, 1.881, 0.085) * 1e-3;
static const float3 GROUND_ALBEDO = float3(0.25, 0.25, 0.25);

struct Medium {
    float3 rayleigh;
    float  mie;
    float3 extinction;
};

Medium medium_at(float height) {
    float r = exp(-height / 8.0);
    float m = exp(-height / 1.2);
    float o = max(0, 1 - abs(height - 25) / 15);
    Medium s;
    s.rayleigh = RAYLEIGH * r;
    s.mie = MIE_SCATTER * m;
    s.extinction = s.rayleigh + MIE_EXTINCT * m + OZONE * o;
    return s;
}

// Distances to a sphere at the origin; x > y when it is missed.
float2 hit_sphere(float3 o, float3 d, float radius) {
    float b = dot(o, d);
    float3 closest = o - b * d;
    float disc = radius * radius - dot(closest, closest);
    if (disc < 0) return float2(1, -1);
    float s = sqrt(disc);
    return float2(-b - s, -b + s);
}

float2 transmittance_uv(float r, float mu, float bottom, float top) {
    float H = sqrt(top * top - bottom * bottom);
    float rho = sqrt(max(0, r * r - bottom * bottom));
    float d = max(0, -r * mu + sqrt(max(0, r * r * (mu * mu - 1) + top * top)));
    float d_min = top - r, d_max = rho + H;
    return float2((d - d_min) / max(1e-4, d_max - d_min), rho / H);
}

float phase_rayleigh(float c) {
    return 3.0 / (16.0 * PI) * (1 + c * c);
}

float phase_mie(float c) {
    const float g = 0.8;
    float k = 3.0 / (8.0 * PI) * (1 - g * g) / (2 + g * g);
    return k * (1 + c * c) / pow(1 + g * g - 2 * g * c, 1.5);
}

float3 sun_transmittance(Texture2D<float4> lut, SamplerState s, float3 p, float3 sun, float bottom, float top) {
    float r = length(p);
    float mu = dot(p, sun) / r;
    // Soft planet shadow instead of a hard terminator.
    float horizon = -sqrt(max(0, 1 - (bottom / r) * (bottom / r)));
    float lit = smoothstep(-0.0047, 0.0047, mu - horizon);
    return lit * lut.SampleLevel(s, transmittance_uv(max(r, bottom), mu, bottom, top), 0).rgb;
}

float3 multi_scatter(Texture2D<float4> lut, SamplerState s, float3 p, float3 sun, float bottom, float top) {
    float r = length(p);
    float2 uv = float2(dot(p, sun) / r * 0.5 + 0.5, saturate((r - bottom) / (top - bottom)));
    uv = (uv * 31 + 0.5) / 32;
    return lut.SampleLevel(s, uv, 0).rgb;
}

struct Scatter {
    float3 light;
    float3 transmittance;
};

// Single scattering plus the multiple scattering table, from t0 to t1 along the
// ray. Steps are even, or shorter near the start for rays that begin in the air.
Scatter march(Texture2D<float4> trans, Texture2D<float4> multi, SamplerState s,
              float3 origin, float3 dir, float3 sun, float t0, float t1, int steps, bool even,
              float bottom, float top) {
    Scatter o;
    o.light = 0;
    o.transmittance = 1;
    float c = dot(dir, sun);
    float pr = phase_rayleigh(c), pm = phase_mie(c);
    float previous = t0;
    for (int i = 0; i < steps; i++) {
        float a = float(i + 1) / steps;
        float next = t0 + (t1 - t0) * (even ? a : a * a);
        float dt = next - previous;
        float3 p = origin + dir * (previous + dt * 0.5);
        previous = next;
        Medium m = medium_at(max(0, length(p) - bottom));
        float3 step_t = exp(-m.extinction * dt);
        float3 light = sun_transmittance(trans, s, p, sun, bottom, top) * (m.rayleigh * pr + m.mie * pm)
                     + multi_scatter(multi, s, p, sun, bottom, top) * (m.rayleigh + m.mie);
        o.light += o.transmittance * light * (1 - step_t) / max(m.extinction, 1e-7);
        o.transmittance *= step_t;
    }
    return o;
}

// Sky-view table: more rows near the horizon, where the sky changes fastest.
static const float2 SKY_SIZE = float2(256, 144);

float2 sky_uv(float3 dir, float3 up, float3 sun, float r, float bottom) {
    float horizon = PI - asin(clamp(bottom / r, 0, 1)); // zenith angle of the horizon
    float zenith = acos(clamp(dot(dir, up), -1, 1));
    float v;
    if (zenith < horizon) {
        v = 0.5 * (1 - sqrt(saturate(1 - zenith / horizon)));
    } else {
        v = 0.5 + 0.5 * sqrt(saturate((zenith - horizon) / max(1e-4, PI - horizon)));
    }
    float3 side = normalize(cross(up, abs(dot(up, sun)) > 0.9999 ? float3(up.y, up.z, up.x) : sun));
    float3 fwd = cross(side, up);
    float az = atan2(abs(dot(dir, side)), dot(dir, fwd)); // the sky is symmetric around the sun
    float2 uv = float2(az / PI, v);
    return (uv * (SKY_SIZE - 1) + 0.5) / SKY_SIZE;
}

float3 sky_dir(float2 uv, float3 up, float3 sun, float r, float bottom) {
    float horizon = PI - asin(clamp(bottom / r, 0, 1));
    float zenith;
    if (uv.y < 0.5) {
        float a = 1 - 2 * uv.y;
        zenith = horizon * (1 - a * a);
    } else {
        float a = 2 * uv.y - 1;
        zenith = horizon + (PI - horizon) * a * a;
    }
    float3 side = normalize(cross(up, abs(dot(up, sun)) > 0.9999 ? float3(up.y, up.z, up.x) : sun));
    float3 fwd = cross(side, up);
    float az = uv.x * PI;
    return up * cos(zenith) + sin(zenith) * (cos(az) * fwd + sin(az) * side);
}

#endif
