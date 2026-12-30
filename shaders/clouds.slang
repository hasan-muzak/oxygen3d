// The clouds in the picture. `trace` marches some of the pixels of a small picture; `gather` completes
// it with what earlier frames saw.
ConstantBuffer<Frame>      frame;
ConstantBuffer<Atmosphere> air;
#include "clouds_march.slang"
#if TRACE
Texture2D<float4>          transmittance;
Texture2D<float4>          irradiance;
Texture2D<float>           depth;
RWTexture2D<float4>        out_color;
RWTexture2D<float2>        out_place;
#else
Texture2D<float>           depth;
Texture2D<float4>          fresh;
Texture2D<float2>          fresh_place;
Texture2D<float4>          old;
Texture2D<float2>          old_place;
RWTexture2D<float4>        out_color;
RWTexture2D<float2>        out_place;
#endif
SamplerState               linear_clamp;

static const int2 ORDER[4] = {int2(0, 0), int2(1, 1), int2(1, 0), int2(0, 1)};

// Of the pixels that share one traced ray, the one that has its turn.
int2 turn_of() {
    int share = int(weather.steps.z);
    return share <= 1 ? int2(0) : ORDER[frame.size.w % 4];
}

// How far this pixel sees, in km: the farthest of the pixels of the full picture it covers.
float sight(float2 uv) {
    float4 z = depth.Gather(linear_clamp, uv);
    float  least = min(min(z.x, z.y), min(z.z, z.w));
    return least <= 0 ? NOTHING : frame.view.y / least * length(view_ray(frame, uv)) / 1000;
}

#if TRACE
[shader("compute")]
[numthreads(8, 8, 1)]
void trace(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    out_color.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    int  share = int(weather.steps.z);
    float2 uv = (float2(int2(id.xy) * share + turn_of()) + 0.5) / float2(w * share, h * share);
    float limit = sight(uv);
    float3 d = normalize(view_ray(frame, uv));
    Air_Ray ray = {max(frame.view.x, 0), dot(d, frame.up.xyz), dot(frame.sun.xyz, frame.up.xyz), dot(d, frame.sun.xyz)};
    float noise = pixel_noise(float2(id.xy), frame.size.w);
    Marched m = march_all(frame, air, transmittance, irradiance, linear_clamp, ray, d, limit * 1000, int(weather.steps.x), int(weather.steps.y), true, noise);
    out_color[id.xy] = float4(sqrt(max(m.light, 0)), m.through);
    out_place[id.xy] = float2(m.weight > 0 ? m.far / m.weight / 1000 : min(limit, 50), limit);
}
#else
[shader("compute")]
[numthreads(8, 8, 1)]
void gather(uint3 id : SV_DispatchThreadID) {
    uint w, h, fw, fh;
    out_color.GetDimensions(w, h);
    fresh.GetDimensions(fw, fh);
    if (id.x >= w || id.y >= h) return;
    int   share = int(weather.steps.z);
    int2  me = int2(id.xy), block = me / share, turn = turn_of();
    bool  mine = all(me - block * share == turn);
    float2 uv = (float2(me) + 0.5) / float2(w, h);
    float limit = sight(uv);

    // What was traced around here, by rays that went about as far.
    float2 at = float2(me - turn) / float(share);
    int2   near = int2(round(at));
    float4 low = 1e9, high = -1e9, sum = 0;
    float  weight = 0, far = 0, solid = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        int2 q = clamp(near + int2(x, y), 0, int2(fw, fh) - 1);
        float4 c = fresh.Load(int3(q, 0));
        float2 place = fresh_place.Load(int3(q, 0));
        float  other = abs(log2(place.y / limit));
        float2 o = float2(near + int2(x, y)) - at;
        float  k = exp(-2.2 * dot(o, o)) / (0.03 + other);
        sum += c * k; weight += k;
        float s = k * max(1 - c.a, 1e-4);
        far += place.x * s; solid += s;
        if (other < 1) { low = min(low, c); high = max(high, c); }
    }
    float4 now = sum / weight;
    float  place = far / solid;
    if (mine) {
        now = fresh.Load(int3(block, 0));
        if (now.a < 0.98) place = fresh_place.Load(int3(block, 0)).x;
    }
    if (low.x > 1e8) { low = now; high = now; }

    // Where this piece of cloud was in the last picture.
    float3 ray = normalize(view_ray(frame, uv)), p = ray * (place * 1000);
    float4 before = mul(frame.previous_view_proj, float4(p + frame.camera_step.xyz - weather.drift.xyz, 1));
    float2 was = before.xy / before.w * float2(0.5, -0.5) + 0.5;
    // The small picture is not shifted by the jitter of the large one, but its rays are.
    float  keep = 0;
    float4 kept = 0;
    if (weather.drift.w == 0 && before.w > 0 && all(was > 0) && all(was < 1)) {
        uint ow, oh; // the picture may have had another size
        old.GetDimensions(ow, oh);
        float2 q = was * float2(ow, oh) - 0.5, f = frac(q);
        int2   c = int2(floor(q));
        for (int i = 0; i < 4; i++) {
            int2 o = int2(i & 1, i >> 1), s = clamp(c + o, 0, int2(ow, oh) - 1);
            float k = (o.x == 1 ? f.x : 1 - f.x) * (o.y == 1 ? f.y : 1 - f.y);
            if (abs(log2(old_place.Load(int3(s, 0)).y / limit)) > 1) continue;
            kept += old.Load(int3(s, 0)) * k; keep += k;
        }
        if (keep > 0.05) kept /= keep; else keep = 0;
    }
    float4 result = now;
    if (keep > 0) {
        // Noise makes single rays differ from what is true, so leave some room.
        float4 room = (high - low) * 0.35 + 0.004;
        kept = clamp(kept, low - room, high + room);
        float moved = length((was - uv) * float2(w, h));
        result = lerp(kept, now, mine ? lerp(0.18, 0.35, saturate(moved)) : 0.02);
    }
    out_color[id.xy] = result;
    out_place[id.xy] = float2(place, limit);
}
#endif
