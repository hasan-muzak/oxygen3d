// Temporal anti-aliasing and upscaling in one pass, at output resolution.
#include "common.slang"

struct Resolve {
    float4 size;    // xy: input size, zw: output size
    float4 jitter;  // xy: shift of this frame in input pixels, z: 1 to ignore the history
};

ConstantBuffer<Resolve> r;
StructuredBuffer<Exposure> exposure;
Texture2D<float4>       color;
Texture2D<float>        depth;
Texture2D<float2>       motion;
Texture2D<float>        doubt;    // see motion.slang
Texture2D<float4>       history;  // rgb: compressed color, a: how much it has gathered
RWTexture2D<float4>     output;
SamplerState            linear_clamp;

float3 to_ycocg(float3 c) {
    return float3(dot(c, float3(0.25, 0.5, 0.25)), 0.5 * (c.r - c.b), dot(c, float3(-0.25, 0.5, -0.25)));
}

float3 to_rgb(float3 c) {
    return float3(c.x + c.y - c.z, c.x + c.z, c.x - c.y - c.z);
}

// Sharp history lookup: a Catmull-Rom filter from five bilinear reads.
float4 sample_history(float2 uv) {
    uint w, h;
    history.GetDimensions(w, h);  // that of the last frame, which may have been another one
    float2 size = float2(w, h), p = uv * size;
    float2 c = floor(p - 0.5) + 0.5, f = p - c;
    float2 w0 = f * (-0.5 + f * (1 - 0.5 * f));
    float2 w1 = 1 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;
    float2 a = (c - 1) / size, b = (c + w2 / w12) / size, d = (c + 2) / size;
    float4 sum = history.SampleLevel(linear_clamp, b, 0) * (w12.x * w12.y);
    sum += history.SampleLevel(linear_clamp, float2(b.x, a.y), 0) * (w12.x * w0.y);
    sum += history.SampleLevel(linear_clamp, float2(b.x, d.y), 0) * (w12.x * w3.y);
    sum += history.SampleLevel(linear_clamp, float2(a.x, b.y), 0) * (w0.x * w12.y);
    sum += history.SampleLevel(linear_clamp, float2(d.x, b.y), 0) * (w3.x * w12.y);
    float total = w12.x * w12.y + w12.x * (w0.y + w3.y) + w12.y * (w0.x + w3.x);
    return max(sum / total, 0);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void resolve(uint3 id : SV_DispatchThreadID) {
    if (any(float2(id.xy) >= r.size.zw)) return;
    float2 uv = (float2(id.xy) + 0.5) / r.size.zw;
    float2 p = uv * r.size.xy + r.jitter.xy;  // this output pixel in the shifted input
    int2 center = int2(floor(p)), top = int2(r.size.xy) - 1;
    float sharp = max(1, r.size.z / r.size.x);  // the filter is one output pixel wide

    float3 sum = 0, mean = 0, square = 0, low = 1e9, high = -1e9;
    float weight = 0, best = 0, closest = -1;
    int2 front = center;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            int2 q = clamp(center + int2(x, y), 0, top);
            float3 c = to_ycocg(compress(color.Load(int3(q, 0)).rgb));
            float2 d = (float2(center) + float2(x, y) + 0.5 - p) * sharp;
            float w = exp(-4 * dot(d, d));
            sum += c * w; weight += w; best = max(best, w);
            mean += c; square += c * c;
            low = min(low, c); high = max(high, c);
            // Edges move with whatever is in front.
            float z = depth.Load(int3(q, 0));
            if (z > closest) { closest = z; front = q; }
        }
    }
    float3 now = sum / max(weight, 1e-5);
    mean /= 9;
    float3 spread = sqrt(max(square / 9 - mean * mean, 0));

    float2 step = motion.Load(int3(front, 0));
    float2 before = uv + step;
    float4 old = sample_history(before);
    float gathered = old.a * 32;
    // The history was exposed like the last frame.
    old.rgb = compress(expand(old.rgb) * (exposure[0].now / max(exposure[0].before, 1e-20)));
    bool lost = r.jitter.z > 0 || any(before < 0) || any(before > 1);
    // Where something stood in front before, most of the history is about that.
    float unsure = doubt.Load(int3(clamp(center, 0, top), 0));
    if (unsure > 0.1) gathered *= 0.25;

    // Pull the history towards what this frame shows nearby. A still picture may
    // keep more of it, which is where the detail beyond the input comes from.
    // Under motion every frame resamples the history, which blurs it a little more
    // each time, so even slow motion has to forget quickly.
    float moving = saturate(length(step * r.size.zw) * 10);
    float3 h = to_ycocg(old.rgb), reach = spread * lerp(2.2, 0.8, moving) + 1e-4;
    float3 away = abs(h - mean) / reach;
    float outside = max(away.x, max(away.y, away.z));
    if (outside > 1) {
        h = mean + (h - mean) / outside;
        gathered *= lerp(1, 0.6, saturate(outside - 1));
    }
    // Beside an edge the spread reaches past both sides of it. Without this, old sky that was
    // brighter stays as a pale outline when the light changes.
    h = clamp(h, low, high);
    if (lost || unsure > 0.9) gathered = 0;

    float limit = lerp(24, 3, moving);
    float total = min(gathered, limit) + best;
    // Without any history even a far sample is better than nothing.
    float blend = gathered <= 0 ? 1 : best / max(total, 1e-5);
    output[id.xy] = float4(to_rgb(lerp(h, now, blend)), saturate(max(total, 0.05) / 32));
}
