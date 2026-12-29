// The air: what is in it, and light on its way through. After Hillaire, "A Scalable
// and Production Ready Sky and Atmosphere Rendering Technique" (2020), with the
// transmittance mapping of Bruneton and Neyret (2008).
//
// Heights are metres above the sphere and never radii: near the ground, the difference of two
// 32-bit radii would be off by metres. Light is for a sun of 1 lux in every channel.
// Tables that hold light hold its square root, which keeps twilight within 16 bits.
#ifndef OXYGEN_ATMOSPHERE
#define OXYGEN_ATMOSPHERE
#include "common.slang"

// Must match Atmosphere_Constants in engine/render/atmosphere.odin.
struct Atmosphere {
    float4 rayleigh;  // rgb: scattering at height 0 (1/m), w: 1 / scale height
    float4 mie;       // x: scattering, y: extinction, z: 1 / scale height, w: anisotropy
    float4 haze;      // the same for ground mist, w: height of its base (m)
    float4 ozone;     // rgb: absorption, w: height of the layer (m)
    float4 shape;     // x: planet radius, y: height of the air (m), z: 1 / half width of the ozone, w: angular radius of the sun
    float4 albedo;    // rgb: of the ground
    float4 parts;     // share shown of x: Rayleigh, y: Mie, z: multiple scattering
};

struct Medium {
    float3 rayleigh;    // scattering, 1/m
    float  mie;
    float3 extinction;
};

// Everything in the air at a height. New participating media are added here.
Medium medium_at(Atmosphere a, float h) {
    float r = exp(-h * a.rayleigh.w);
    float m = exp(-h * a.mie.z);
    float g = exp(-max(h - a.haze.w, 0) * a.haze.z);
    float o = saturate(1 - abs(h - a.ozone.w) * a.shape.z);
    Medium q;
    q.rayleigh = a.rayleigh.rgb * r;
    q.mie = a.mie.x * m + a.haze.x * g;
    q.extinction = q.rayleigh + a.mie.y * m + a.haze.y * g + a.ozone.rgb * o;
    return q;
}

float rayleigh_phase(float nu) {
    return 3 / (16 * PI) * (1 + nu * nu);
}

// Cornette and Shanks 1992.
float mie_phase(float g, float nu) {
    float k = 3 / (8 * PI) * (1 - g * g) / (2 + g * g);
    return k * (1 + nu * nu) / pow(max(1 + g * g - 2 * g * nu, 1e-4), 1.5);
}

// ---------------------------------------------------------------- the sphere

// Height after `t` metres along a ray that starts at height h; mu is the cosine to the zenith.
float height_at(Atmosphere a, float h, float mu, float t) {
    float R = a.shape.x;
    float q = h * (2 * R + h) + t * (2 * (R + h) * mu + t);
    return q / (R + sqrt(max(R * R + q, 0)));
}

float horizon_mu(Atmosphere a, float h) {
    return -sqrt(h * (2 * a.shape.x + h)) / (a.shape.x + h);
}

float distance_to_top(Atmosphere a, float h, float mu) {
    float R = a.shape.x, r = R + h, H = a.shape.y;
    float inside = r * r * mu * mu + (H - h) * (2 * R + H + h);
    return max(0, -r * mu + sqrt(max(inside, 0)));
}

float distance_to_ground(Atmosphere a, float h, float mu) {
    float R = a.shape.x, r = R + h;
    float inside = r * r * mu * mu - h * (2 * R + h);
    return max(0, -r * mu - sqrt(max(inside, 0)));
}

// ---------------------------------------------------------------- tables

float2 texel_centers(float2 x, float2 size) {
    return (saturate(x) * (size - 1) + 0.5) / size;
}

float2 table_size(Texture2D<float4> t) {
    uint w, h;
    t.GetDimensions(w, h);
    return float2(w, h);
}

float2 transmittance_uv(Atmosphere a, float h, float mu, float2 size) {
    float R = a.shape.x, H = a.shape.y;
    float full = sqrt(H * (2 * R + H)), rho = sqrt(h * (2 * R + h));
    float d = distance_to_top(a, h, mu), least = H - h, most = rho + full;
    return texel_centers(float2((d - least) / (most - least), rho / full), size);
}

// Share of light that arrives from the top of the air. The planet is not in the way.
float3 transmittance_to_top(Atmosphere a, Texture2D<float4> table, SamplerState s, float h, float mu) {
    h = clamp(h, 0, a.shape.y);
    return table.SampleLevel(s, transmittance_uv(a, h, mu, table_size(table)), 0).rgb;
}

// The same for sunlight, with the part of the sun's disc that is above the horizon.
float3 transmittance_to_sun(Atmosphere a, Texture2D<float4> table, SamplerState s, float h, float mu_s) {
    h = clamp(h, 0, a.shape.y);
    float width = a.shape.w * a.shape.x / (a.shape.x + h);
    float shown = smoothstep(-width, width, mu_s - horizon_mu(a, h));
    return shown <= 0 ? float3(0) : shown * transmittance_to_top(a, table, s, h, mu_s);
}

// Sun height and altitude for the tables of multiple scattering and sky irradiance.
// Both are finest where things change fastest: at the horizon and near the ground.
float2 sun_uv(Atmosphere a, float h, float mu_s, float2 size) {
    return texel_centers(float2(0.5 + 0.5 * sign(mu_s) * sqrt(abs(mu_s)), sqrt(saturate(h / a.shape.y))), size);
}

void sun_from_uv(Atmosphere a, float2 x, out float h, out float mu_s) {
    float m = x.x * 2 - 1;
    mu_s = m * abs(m);
    h = x.y * x.y * a.shape.y;
}

float3 squared(float3 v) { return v * v; }

float3 read_sun_table(Atmosphere a, Texture2D<float4> table, SamplerState s, float h, float mu_s) {
    return squared(table.SampleLevel(s, sun_uv(a, h, mu_s, table_size(table)), 0).rgb);
}

// The sky as a function of the angle to the zenith and the azimuth from the sun. Each
// half of the table ends exactly at the horizon and is finest there.
float2 sky_uv(Atmosphere a, float h, float mu, float cos_azimuth, float2 size) {
    float horizon = acos(horizon_mu(a, h)), angle = acos(clamp(mu, -1, 1));
    float rows = size.y * 0.5, v;
    if (angle <= horizon) v = (1 - sqrt(saturate(1 - angle / horizon))) * (rows - 1) + 0.5;
    else v = sqrt(saturate((angle - horizon) / (PI - horizon))) * (rows - 1) + rows + 0.5;
    float u = sqrt(saturate(0.5 - 0.5 * cos_azimuth)) * (size.x - 1) + 0.5;
    return float2(u, v) / size;
}

// How bright one scattering makes a direction near the sun. The table holds the sky divided by
// this, which is smooth; the sharp part is multiplied back for each pixel. Without it, the
// glow around the sun shows the texels as bands.
float3 sky_shape(Atmosphere a, float nu) {
    float3 rayleigh = a.rayleigh.rgb / a.rayleigh.w;
    float  mie = a.mie.x / a.mie.z + a.haze.x / a.haze.z;
    return (rayleigh * rayleigh_phase(nu) + mie * mie_phase(a.mie.w, nu)) * (4 * PI) / max(rayleigh + mie, 1e-9);
}

void sky_from_texel(Atmosphere a, float h, float2 texel, float2 size, out float mu, out float cos_azimuth) {
    float horizon = acos(horizon_mu(a, h));
    float rows = size.y * 0.5;
    if (texel.y < rows) {
        float c = 1 - texel.y / (rows - 1);
        mu = cos(horizon * (1 - c * c));
    } else {
        float c = (texel.y - rows) / (rows - 1);
        mu = cos(horizon + max(c * c, 1e-6) * (PI - horizon));
    }
    float u = texel.x / (size.x - 1);
    cos_azimuth = 1 - 2 * u * u;
}

// ---------------------------------------------------------------- light on its way

struct Air {
    float3 light;    // scattered towards the start of the ray
    float3 through;  // share of what is behind that gets here
};

struct Air_Ray {
    float h;       // height of the start
    float mu;      // cosine to the zenith
    float mu_s;    // of the sun to the zenith
    float nu;      // between the ray and the sun
};

// Light scattered by one stretch of air, and what the stretch lets through.
// Constant within the stretch, so the result cannot gain energy.
void add_stretch(inout Air air, Medium q, float3 source, float length) {
    float3 x = q.extinction * length;
    float3 keep = exp(-x);
    float3 path = select(x < 1e-3, length * (1 - 0.5 * x), (1 - keep) / max(q.extinction, 1e-20));
    air.light += air.through * source * path;
    air.through *= keep;
}

// Light that one metre of air at height h sends along the ray.
float3 air_source(Atmosphere a, Medium q, Texture2D<float4> transmittance, Texture2D<float4> multiple, SamplerState s,
                  float h, float mu_s, float2 phases, float sunlit, float skylit) {
    float3 sun = transmittance_to_sun(a, transmittance, s, h, mu_s) * sunlit;
    float3 once = a.parts.x * q.rayleigh * phases.x + a.parts.y * q.mie * phases.y;
    float3 often = skylit * a.parts.z * read_sun_table(a, multiple, s, h, mu_s) * (q.rayleigh + q.mie);
    return sun * once + often;
}

// Marches from `from` to `to` metres. `bend` above 1 puts more steps near the start.
Air march(Atmosphere a, Texture2D<float4> transmittance, Texture2D<float4> multiple, SamplerState s,
          Air_Ray ray, float from, float to, int steps, float bend, float offset) {
    Air air = {float3(0), float3(1)};
    float2 phases = float2(rayleigh_phase(ray.nu), mie_phase(a.mie.w, ray.nu));
    float r = a.shape.x + ray.h, begin = 0;
    for (int i = 0; i < steps; i++) {
        float end = pow(float(i + 1) / float(steps), bend);
        float t = from + (to - from) * lerp(begin, end, offset);
        float h = max(height_at(a, ray.h, ray.mu, t), 0);
        float mu_s = clamp((r * ray.mu_s + t * ray.nu) / (a.shape.x + h), -1, 1);
        Medium q = medium_at(a, h);
        add_stretch(air, q, air_source(a, q, transmittance, multiple, s, h, mu_s, phases, 1, 1), (to - from) * (end - begin));
        begin = end;
    }
    return air;
}

// Light that the bare ground sends up.
float3 ground_light(Atmosphere a, Texture2D<float4> transmittance, Texture2D<float4> irradiance, SamplerState s, float mu_s) {
    float3 sun = transmittance_to_sun(a, transmittance, s, 0, mu_s) * max(mu_s, 0);
    return a.albedo.rgb / PI * (sun + read_sun_table(a, irradiance, s, 0, mu_s));
}

// Everything seen along a ray that nothing stands in: the air and the bare ground, not the sun itself.
// Works from any height, also from far outside.
Air whole_ray(Atmosphere a, Texture2D<float4> transmittance, Texture2D<float4> multiple, Texture2D<float4> irradiance,
              SamplerState s, Air_Ray ray, float limit, int steps, float offset, bool ground) {
    float r = a.shape.x + ray.h, from = 0;
    Air air = {float3(0), float3(1)};
    if (ray.h > a.shape.y) {
        float top = a.shape.x + a.shape.y;
        // Closest approach to the centre; written with factors so that it survives great distances.
        float side = r * sqrt(max(1 - ray.mu * ray.mu, 0));
        if (ray.mu >= 0 || side >= top) return air;
        from = -r * ray.mu - sqrt((top - side) * (top + side));
        if (from >= limit) return air;
        // Start again from where the ray enters.
        float mu = (r * ray.mu + from) / top, mu_s = (r * ray.mu_s + from * ray.nu) / top;
        ray.h = a.shape.y; ray.mu = mu; ray.mu_s = mu_s;
        limit -= from;
        r = top;
    }
    bool  hits = ray.mu < horizon_mu(a, ray.h);
    float to = hits ? distance_to_ground(a, ray.h, ray.mu) : distance_to_top(a, ray.h, ray.mu);
    bool  whole = to <= limit;
    to = min(to, limit);
    air = march(a, transmittance, multiple, s, ray, 0, to, steps, lerp(2, 1, saturate(ray.h / 20000)), offset);
    if (ground && hits && whole) {
        air.light += air.through * ground_light(a, transmittance, irradiance, s, clamp((r * ray.mu_s + to * ray.nu) / a.shape.x, -1, 1));
        air.through = 0;
    }
    return air;
}

#endif
