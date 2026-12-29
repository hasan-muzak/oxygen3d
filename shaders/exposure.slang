// Measures the picture and lets the exposure follow, as an eye or a camera would.
#include "common.slang"

struct Metering {
    float4 a;  // x: seconds since the last frame, y: 1 for manual, z: manual EV, w: compensation (stops)
    float4 b;  // x: lowest EV, y: highest EV, z: stops per second when darker, w: when brighter
    float4 c;  // x: mood, y: 1 to jump to the result, z: first guess of the EV
};

ConstantBuffer<Metering>     meter;
RWStructuredBuffer<Exposure> exposure;
RWStructuredBuffer<Atomic<uint>> histogram;  // 128 bins from 2^-14 to 2^18 cd/m2
Texture2D<float4>            scene;

static const float LOWEST = -14, RANGE = 32;

// A meter reads luminance L as EV log2(L * 100 / 12.5) (ISO 2720). Standard output sensitivity
// (ISO 12232) then renders L as middle grey: 0.18 / L = 1.44 / 2^EV.
float to_exposure(float ev) { return 1.44 * exp2(-ev); }

[shader("compute")]
[numthreads(128, 1, 1)]
void clear(uint3 id : SV_DispatchThreadID) {
    histogram[id.x].store(0);
}

// Before the first frame there is nothing to measure.
[shader("compute")]
[numthreads(1, 1, 1)]
void guess() {
    exposure[0].now = to_exposure(meter.a.y > 0 ? meter.a.z - meter.a.w : meter.c.z);
    exposure[0].before = exposure[0].now;
    exposure[0].ev = meter.c.z;
    exposure[0].metered = 0;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void count(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    scene.GetDimensions(w, h);
    uint2 p = id.xy * 4 + 2;  // one pixel of sixteen is plenty
    if (p.x >= w || p.y >= h) return;
    float l = dot(scene.Load(int3(int2(p), 0)).rgb, float3(0.2126, 0.7152, 0.0722)) / exposure[0].now;
    if (l < 1e-6) return;  // empty space, not a dark thing
    float bin = (log2(max(l, 1e-6)) - LOWEST) / RANGE * 128;
    // The middle of the picture counts up to four times as much as the corners.
    float2 c = (float2(p) / float2(w, h) - 0.5) * 2;
    histogram[uint(clamp(bin, 0, 127))].add(1 + uint(3 * saturate(1 - dot(c, c) * 0.6) + 0.5));
}

[shader("compute")]
[numthreads(1, 1, 1)]
void adapt() {
    float total = 0;
    for (uint i = 0; i < 128; i++) total += float(histogram[i].load());
    // The darkest third and the brightest twentieth, such as the sun, do not count.
    float low = total * 0.35, high = total * 0.95, seen = 0, sum = 0, weight = 0;
    for (uint k = 0; k < 128; k++) {
        float n = float(histogram[k].load());
        float part = max(min(seen + n, high) - max(seen, low), 0);
        sum += part * (float(k) + 0.5);
        weight += part;
        seen += n;
    }
    float stops = (weight > 0 ? sum / weight : 0) / 128 * RANGE + LOWEST;
    float l = exp2(stops), ev = stops + 3;

    // The eye does not lift dusk to the brightness of day. Key value of Krawczyk et al. 2005, relative
    // to a sunny day.
    float key = (1.03 - 2 / (2 + log2(l + 1) * 0.30103)) / 0.70;
    float target = clamp(ev - log2(clamp(key, 0.02, 1.2)) * meter.c.x, meter.b.x, meter.b.y);
    float old = exposure[0].ev;
    float step = target - old;
    if (meter.c.y == 0) {
        // Fast at first, then gentle, but never faster than the limits.
        float speed = step > 0 ? meter.b.w : meter.b.z;
        step = sign(step) * min(abs(step) * (1 - exp(-1.5 * speed * meter.a.x)), speed * 2 * meter.a.x);
    }
    ev = old + step;
    exposure[0].before = exposure[0].now;
    exposure[0].ev = ev;
    exposure[0].metered = l;
    exposure[0].now = to_exposure((meter.a.y > 0 ? meter.a.z : ev) - meter.a.w);
}
