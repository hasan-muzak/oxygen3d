// What clouds are made of, and how much light gets through them.
#ifndef OXYGEN_CLOUDS
#define OXYGEN_CLOUDS
#include "weather_common.slang"

// ---------------------------------------------------------------- density

// Times the usual thickness that clouds of a kind grow. The same as cloud_height in weather.odin.
float cloud_height(float kind) { return 0.25 * exp2(4 * kind); }

// How much of the cover is left at a share of the height, for each kind.
float cloud_profile(float kind, float y) {
    float layer = smoothstep(0, 0.2, y) * smoothstep(1, 0.6, y);
    float heap = smoothstep(0, 0.07, y) * sqrt(saturate(1 - y));
    // Thunderclouds spread at the top, where they can rise no farther.
    float tower = smoothstep(0, 0.03, y) * (0.72 + 0.28 * smoothstep(0.55, 0.85, y)) * smoothstep(1, 0.9, y);
    return kind < 0.5 ? lerp(layer, heap, kind * 2) : lerp(heap, tower, kind * 2 - 1);
}

struct Cloud_Maps {
    float  cover;
    float  kind;
    float  high;
    float  rain;
};

Cloud_Maps cloud_maps(Weather w, Texture2DArray<float4> map, SamplerState linear_clamp, float3 p) {
    float4 m = weather_at(w, map, linear_clamp, p, SKY);
    Cloud_Maps o = {m.x, m.y, m.z, m.w};
    return o;
}

// How deep the fine noise cuts into a body.
float cloud_fray(Cloud_Maps m) { return lerp(0.7, 1.5, saturate(m.kind * 1.7)); }

// Before the edges are frayed; above 1 deep inside. `level` is the mip of the noise.
float cloud_body(Weather w, Texture3D<float> shape, SamplerState tiling, Cloud_Maps m, float3 p, float h, float level) {
    if (m.cover < 0.015) return 0;
    float y = (h - w.layer.x) / (w.layer.z * cloud_height(m.kind));
    if (y <= 0 || y >= 1) return 0;
    float n = shape.SampleLevel(tiling, w.shape.xyz + p * w.shape.w, level);
    // The same noise at another size and turned hides that it repeats. Mixing two brings values
    // closer to the middle, which the division takes back.
    float wide = shape.SampleLevel(tiling, w.wide.xyz + p.zxy * w.wide.w, max(level - 1.6, 0));
    float part = lerp(0.4, 0.5, m.kind);
    n = 0.5 + (lerp(n, wide, part) - 0.5) / sqrt(part * part + (1 - part) * (1 - part));
    // A closed sky has no gaps, whatever the noise says.
    float cover = (m.cover + 0.45 * smoothstep(0.7, 1, m.cover)) * cloud_profile(m.kind, y);
    float body = max((n - 1 + cover) * lerp(6, 3.2, m.cover), 0);
    // Where single clouds are too small to be seen, their share of the sky is what counts.
    float blurred = saturate((level - 1.8) * 0.5);
    if (blurred <= 0) return body;
    // Thin enough that it hides just that share of what is below.
    float thin = -log(1 - min(m.cover * m.cover, 0.97)) / (w.layer.w * w.layer.z * cloud_height(m.kind) * 0.6);
    float middle = 0.5 * cloud_fray(m); // what the fine noise takes away on average
    return middle + lerp(saturate(body - middle), thin, blurred);
}

// Clouds are denser towards the top, where more water has condensed.
float cloud_weight(Cloud_Maps m, float h, Weather w) {
    float y = saturate((h - w.layer.x) / (w.layer.z * cloud_height(m.kind)));
    return lerp(0.45, 1, sqrt(y)) * (1 + 0.6 * saturate(m.rain * 0.1));
}

// Frays the edges with fine noise: wisps at the bottom, billows above. 0 to 1.
float cloud_edges(Weather w, Texture3D<float> detail, SamplerState tiling, Cloud_Maps m, float body, float3 p, float h, float level, bool finest) {
    float deep = cloud_fray(m);
    if (body <= 0 || body >= 1 + deep) return saturate(body);
    float3 q = w.detail.xyz + p * w.detail.w;
    float n = level > 3.5 ? 0.5 : detail.SampleLevel(tiling, q, level);
    if (finest) n = lerp(n, detail.SampleLevel(tiling, q.yzx * 3.7, level + 1.9), 0.3);
    float y = (h - w.layer.x) / w.layer.z;
    n = lerp(n, 1 - n, saturate(y * 5));
    return saturate(body - n * deep);
}

// The same without the noise, for light that comes through a lot of cloud.
float cloud_mean(Cloud_Maps m, float body) { return saturate(body - 0.5 * cloud_fray(m)); }

// Of ice clouds, 0 to 1.
float ice_density(Weather w, Texture3D<float> shape, SamplerState tiling, float cover, float3 p, float h) {
    if (cover < 0.02) return 0;
    float y = (h - w.high.x) / w.high.y;
    if (y <= 0 || y >= 1) return 0;
    float3 q = p - w.along.xyz * (dot(p, w.along.xyz) * 0.8);
    float level = max(log2(length(p) * 0.004 * w.streaks.w * 128), 0);
    float a = shape.SampleLevel(tiling, w.streaks.xyz + q * w.streaks.w, level);
    float b = shape.SampleLevel(tiling, w.streaks.yzx + q.yzx * w.streaks.w * 4.7 + a * 0.04, level + 2);
    float n = a * 0.72 + b * 0.28;
    float d = saturate((n - 1 + cover * 0.85) / max(cover * 0.85, 0.3));
    // From far away only the mean is left, or one would see the noise repeat.
    return lerp(d * d, 0.25 * cover * cover, saturate((level - 2) * 0.5)) * 4 * y * (1 - y);
}

// ---------------------------------------------------------------- light

// The volumes hold how much cloud lies between a place and the sun (x) and above it (y), as optical
// depth. Three of them lie around the camera, each four times as wide as the one before,
// one above the other in one texture. They move along with the clouds.
float2 cloud_depths(Weather w, Texture3D<float2> depths, SamplerState tiling, float3 p, float h) {
    float2 at = on_plane(w, p);
    float  side = max(abs(at.x), abs(at.y)), slices = w.steps.w;
    float  y = saturate((h - w.layer.x) / (w.layer.y - w.layer.x));
    float  z = (y * (slices - 1) + 0.5) / slices;
    float2 sum = 0;
    float  left = 1;
    for (int i = 0; i < LIGHT_LEVELS; i++) {
        float share = side * 2 * w.levels[i].z;
        float mine = left * saturate((0.92 - share) / 0.15);
        if (mine > 0) sum += mine * depths.SampleLevel(tiling, float3(w.levels[i].xy + at * w.levels[i].z, (z + i) / LIGHT_LEVELS), 0);
        left -= mine;
        if (left <= 0) break;
    }
    return sum;
}

// Optical depth of the clouds towards the sun, from any height.
float depth_to_sun(Weather w, Frame f, Texture3D<float2> depths, SamplerState tiling, float3 p) {
    float h = height_of(w, f, p), R = w.center.w;
    if (h > w.layer.y) return 0;
    if (h < w.layer.x) {
        // Up to where the sunlight leaves the clouds.
        float r = R + h, mu = (dot(f.up.xyz, f.sun.xyz) * (R + f.view.x) + dot(p, f.sun.xyz)) / r;
        float t = -r * mu + sqrt(max(r * r * mu * mu + (w.layer.x - h) * (2 * R + w.layer.x + h), 0));
        p += f.sun.xyz * t;
        h = w.layer.x;
    }
    return cloud_depths(w, depths, tiling, p, h).x;
}

// Share of sunlight that comes straight through.
float cloud_sunlight(Weather w, Frame f, Texture3D<float2> depths, SamplerState tiling, float3 p) {
    return exp(-depth_to_sun(w, f, depths, tiling, p));
}

// Share that comes through at all, mostly scattered many times (two-stream approximation for
// drops, which scatter forwards with a mean cosine of 0.85).
float diffused(float depth) {
    return 1 / (1 + 0.11 * depth);
}

// How much darker the open sky is at a place because of clouds above.
float cloud_skylight(Weather w, Frame f, Texture3D<float2> depths, SamplerState tiling, float3 p) {
    float h = height_of(w, f, p);
    return h > w.layer.y ? 1 : diffused(cloud_depths(w, depths, tiling, p, max(h, w.layer.x)).y);
}

// ---------------------------------------------------------------- the finished clouds

struct Cloud {
    float3 light;    // towards the camera, for a sun of 1 lux
    float  through;  // share of what is behind that gets here
    float  far;      // mean distance (m)
};

// The history holds the square root of the light, and in the second texture the distance and how far
// the ray went, both in km. Neighbours that looked as far as this pixel does count the most.
static const float NOTHING = 60000;  // km; no surface stopped the ray

Cloud cloud_at(Texture2D<float4> clouds, Texture2D<float2> places, float2 uv, float limit_km) {
    uint cw, ch;
    clouds.GetDimensions(cw, ch);
    float2 p = uv * float2(cw, ch) - 0.5, f = frac(p);
    int2 c = int2(floor(p)), last = int2(cw, ch) - 1;
    float4 sum = 0;
    float far = 0, seen = 0, weight = 0;
    for (int i = 0; i < 4; i++) {
        int2 o = int2(i & 1, i >> 1), at = clamp(c + o, 0, last);
        float2 q = places.Load(int3(at, 0));
        float w = (o.x == 1 ? f.x : 1 - f.x) * (o.y == 1 ? f.y : 1 - f.y);
        w *= 1 / (0.02 + abs(log2(max(q.y, 1e-4) / max(limit_km, 1e-4)))) + 1e-4;
        float4 v = clouds.Load(int3(at, 0));
        float solid = w * max(1 - v.a, 1e-4);
        sum += v * w; weight += w;
        far += q.x * solid; seen += solid;
    }
    sum /= weight;
    Cloud o = {sum.rgb * sum.rgb, sum.a, far / seen * 1000};
    return o;
}
#endif
