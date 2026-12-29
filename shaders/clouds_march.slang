// Marches one ray through the clouds. Used for the picture and for the light of the sky.
#ifndef OXYGEN_CLOUDS_MARCH
#define OXYGEN_CLOUDS_MARCH
#include "atmosphere.slang"
#include "clouds_common.slang"

ConstantBuffer<Weather>    weather;
Texture2DArray<float4>     map;
Texture3D<float>           shape;
Texture3D<float>           detail;
Texture3D<float2>          depths;
SamplerState               tiling;

float henyey(float g, float nu) {
    return (1 - g * g) / (4 * PI * pow(max(1 + g * g - 2 * g * nu, 1e-4), 1.5));
}

// Drops of water scatter mostly forwards, with a weak glow backwards.
float drop_phase(float nu, float sharp) {
    return lerp(henyey(-0.25 * sharp, nu), henyey(0.86 * sharp, nu), 0.72);
}

// Where a ray enters and leaves the space between two heights. Only the first stretch counts.
bool shell(Atmosphere a, Air_Ray ray, float low, float high, out float from, out float to) {
    float R = a.shape.x, r = R + ray.h, b = r * ray.mu;
    from = 0; to = 0;
    float over_low = b * b - (ray.h - low) * (2 * R + ray.h + low);    // below 0: never reaches it
    float over_high = b * b - (ray.h - high) * (2 * R + ray.h + high);
    if (ray.h < low) {
        if (ray.mu < horizon_mu(a, max(ray.h, 0))) return false;
        from = -b + sqrt(max(over_low, 0));
        to = -b + sqrt(max(over_high, 0));
    } else {
        if (ray.h > high) {
            if (ray.mu >= 0 || over_high <= 0) return false;
            from = -b - sqrt(over_high);
        }
        to = ray.mu < 0 && over_low > 0 ? -b - sqrt(over_low) : -b + sqrt(max(over_high, 0));
    }
    return to > from;
}

struct Marched {
    float3 light;
    float  through;
    float  far, weight;  // sum of distances, and what to divide it by
};

// Light from everywhere but the sun, on the clouds of this ray.
struct Glow {
    float3 sky[2];     // mean radiance from above, at the bottom and the top of the clouds
    float3 ground;     // from below
};

void add_cloud(inout Marched o, float extinction, float3 source, float length, float t) {
    float keep = exp(-extinction * length), taken = o.through * (1 - keep);
    o.light += source * taken; // `source` is per unit of extinction, for water absorbs next to nothing
    o.far += t * taken; o.weight += taken;
    o.through *= keep;
}

// Light scattered towards the camera by a piece of cloud.
float3 cloud_source(Atmosphere air, Texture2D<float4> transmittance, SamplerState linear_clamp, Glow glow,
                    float2 depth, float nu, float h, float mu_s, float y, float thick) {
    float3 sun = transmittance_to_sun(air, transmittance, linear_clamp, h, mu_s);
    // Light scattered a few times has spread out and gets deeper (Wrenninge, Kulla and Lundqvist 2013); light
    // scattered many times has no direction left. That takes a thick cloud, not a wisp.
    float often = 1 - exp(-thick);
    float s = drop_phase(nu, 1) * exp(-depth.x)
            + often * (0.45 * drop_phase(nu, 0.55) * exp(-0.35 * depth.x) + 2.6 / (4 * PI) * diffused(depth.x) * exp(-0.02 * depth.x));
    float3 above = lerp(glow.sky[0], glow.sky[1], y) * diffused(depth.y);
    return sun * s + (0.5 + 0.35 * often) * above + 0.5 * glow.ground * exp(-3 * y);
}

// Through the water clouds. `noise` shifts the samples.
void march_clouds(inout Marched o, Frame frame, Atmosphere air, Texture2D<float4> transmittance, SamplerState linear_clamp, Glow glow,
                  Air_Ray ray, float3 d, float limit, int steps, int near, bool fine, float noise) {
    float from, to;
    if (!shell(air, ray, weather.layer.x, weather.layer.y, from, to)) return;
    // Clouds hide behind each other near the horizon; nothing is seen farther than this.
    to = min(min(to, limit), from + 90000);
    if (to <= from) return;
    float R = air.shape.x, r = R + ray.h;
    // Steps grow with distance, so that they reach the end whether it is near or far.
    float base = clamp((to - from) / float(steps) * 0.6, 35, 90);
    float grow = clamp(log(to / max(from, base * 40)) / (float(steps) * 1.4), 0, 0.05);
    float t = from, step = max(base, from * grow);
    t += step * noise;
    int   empty = 3;
    float texel = 2 * weather.up.w / 256;
    for (int i = 0; i < steps * 2 && t < to; i++) {
        float3 p = d * t;
        float  h = height_at(air, ray.h, ray.mu, t);
        step = max(base, t * grow);
        Cloud_Maps m = cloud_maps(weather, map, linear_clamp, p);
        float body = 0, level = log2(max(max(step * 0.35, t * frame.view.w * 2) * weather.shape.w * 128, 1));
        if (m.cover >= 0.015) body = cloud_body(weather, shape, tiling, m, p, h, level);
        else { t += max(step * 3, texel * 0.4); continue; }
        if (body <= 0) {
            // Longer steps through clear air. The first hit goes back, so that no edge is skipped.
            empty++;
            t += empty > 2 ? step * 2.2 : step;
            continue;
        }
        if (empty > 2) { empty = 0; t -= step * 1.4; if (t < from) t = from + step * noise; continue; }
        empty = 0;
        float fray = fine ? max(log2(max(t * frame.view.w * 2, step * 0.12) * weather.detail.w * 64), 0) : 3;
        float dens = cloud_edges(weather, detail, tiling, m, body, p, h, fray, fine && t < 9000);
        if (dens > 0) {
            float weight = weather.layer.w * cloud_weight(m, h, weather), extinction = dens * weight;
            float2 depth = cloud_depths(weather, depths, tiling, p + frame.sun.xyz * (near > 0 ? 120.0 : 0.0), h);
            // Close by, the fine shapes shade each other.
            if (near > 0) {
                float q0 = 0, sum = 0;
                for (int k = 0; k < near; k++) {
                    float q1 = 120 * pow(float(k + 1) / float(near), 1.6), q = 0.5 * (q0 + q1);
                    float3 at = p + frame.sun.xyz * q;
                    float  ah = h + q * dot(frame.sun.xyz, frame.up.xyz);
                    float  b = cloud_body(weather, shape, tiling, m, at, ah, level);
                    sum += cloud_edges(weather, detail, tiling, m, b, at, ah, fray + 1, false) * (q1 - q0);
                    q0 = q1;
                }
                depth.x += sum * weight;
            }
            float mu_s = clamp((r * ray.mu_s + t * ray.nu) / (R + h), -1, 1);
            float y = saturate((h - weather.layer.x) / (weather.layer.y - weather.layer.x));
            float below = saturate((h - weather.layer.x) / (weather.layer.z * 0.8));
            float3 source = cloud_source(air, transmittance, linear_clamp, glow, depth, ray.nu, h, mu_s, lerp(y, below, 0.5), body * weight * 60);
            // A flash glows through the cloud around it.
            if (weather.flash.w > 0) source += flash_at(weather, p) * exp(-length(weather.flash.xyz - p) / 2500) * 0.6 / PI;
            add_cloud(o, extinction, source, min(step, to - t + step * 0.5), t);
            if (o.through < 0.012) { o.through = 0; break; }
        }
        t += step;
    }
}

// Through the ice clouds, which are thin; a few samples do.
void march_ice(inout Marched o, Frame frame, Atmosphere air, Texture2D<float4> transmittance, SamplerState linear_clamp, Glow glow,
               Air_Ray ray, float3 d, float limit, int steps, float noise) {
    float from, to;
    if (!shell(air, ray, weather.high.x, weather.high.x + weather.high.y, from, to)) return;
    if (from > limit) return;
    to = min(min(to, limit), from + 60000);
    float R = air.shape.x, r = R + ray.h, length = (to - from) / float(steps);
    // Ice scatters forwards even more, and at the sides evenly.
    float phase = 0.55 * henyey(0.9, ray.nu) + 0.45 * henyey(0.25, ray.nu);
    for (int i = 0; i < steps; i++) {
        float t = from + (float(i) + noise) * length, h = height_at(air, ray.h, ray.mu, t);
        float3 p = d * t;
        float dens = ice_density(weather, shape, tiling, weather_at(weather, map, linear_clamp, p, SKY).z, p, h);
        if (dens <= 0) continue;
        // Far away, the map ends; fade out instead of stretching its edge.
        dens *= saturate((200000 - t) / 60000 + 1e6 * saturate(ray.h - 60000));
        float mu_s = clamp((r * ray.mu_s + t * ray.nu) / (R + h), -1, 1);
        float3 source = transmittance_to_sun(air, transmittance, linear_clamp, h, mu_s) * phase + 0.5 * glow.sky[1] + 0.5 * glow.ground;
        add_cloud(o, dens * weather.high.z, source, length, t);
    }
}

Glow cloud_glow(Atmosphere air, Texture2D<float4> transmittance, Texture2D<float4> irradiance, SamplerState linear_clamp, float mu_s, float cover) {
    Glow g;
    g.sky[0] = read_sun_table(air, irradiance, linear_clamp, weather.layer.x, mu_s) / PI;
    g.sky[1] = read_sun_table(air, irradiance, linear_clamp, weather.layer.y, mu_s) / PI;
    // The ground between the clouds lies in the sun, that below them in their shadow.
    g.ground = ground_light(air, transmittance, irradiance, linear_clamp, mu_s) * (1 - 0.8 * cover);
    return g;
}

Marched march_all(Frame frame, Atmosphere air, Texture2D<float4> transmittance, Texture2D<float4> irradiance, SamplerState linear_clamp,
                  Air_Ray ray, float3 d, float limit, int steps, int near, bool fine, float noise) {
    Marched o = {float3(0), 1, 0, 0};
    float from, to;
    // Light as it is where the ray meets the clouds.
    float where_ = shell(air, ray, weather.layer.x, weather.layer.y, from, to) ? from : 0;
    float mu_s = clamp(((air.shape.x + ray.h) * ray.mu_s + where_ * ray.nu) / (air.shape.x + height_at(air, ray.h, ray.mu, where_)), -1, 1);
    Glow glow = cloud_glow(air, transmittance, irradiance, linear_clamp, mu_s, weather_at(weather, map, linear_clamp, d * where_, SKY).x);
    int ice = fine ? 5 : 3;
    if (ray.h > weather.high.x) march_ice(o, frame, air, transmittance, linear_clamp, glow, ray, d, limit, ice, noise);
    march_clouds(o, frame, air, transmittance, linear_clamp, glow, ray, d, limit, steps, near, fine, noise);
    if (ray.h <= weather.high.x && o.through > 0) march_ice(o, frame, air, transmittance, linear_clamp, glow, ray, d, limit, ice, noise);
    return o;
}
#endif
