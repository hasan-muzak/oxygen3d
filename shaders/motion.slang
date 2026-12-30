// How far each pixel moved since the last frame, from depth and camera motion.
// What moves by itself writes its own part while it is drawn; it is added here.
//
// The convention, everywhere: position in the last frame minus position now, x to the right and y down, in shares of
// the screen, so it holds at any resolution. The shift of the anti-aliasing is not in it. The nearest thing a
// pixel shows counts; the sky moves as if it were infinitely far away.
#include "common.slang"

ConstantBuffer<Frame> frame;
#if WEATHER
#include "clouds_common.slang"
ConstantBuffer<Weather> weather;
#endif
Texture2D<float>      depth;
Texture2D<float>      depth_before;  // of the last frame, which may have had another size
#if WEATHER
Texture2D<float4>     clouds;
Texture2D<float2>     places;
#endif
#if MOVING
Texture2D<float4>     moved;  // of the thing itself. xy: before minus now, z: how far away it was, or 0, w: 1 if it was not there
#endif
SamplerState          linear_clamp;
RWTexture2D<float2>   motion;  // previous minus current position, in screen widths and heights
RWTexture2D<float>    doubt;   // 0 where the last frame showed the same thing, HIDDEN where something stood in front of it, 1 where it says nothing

static const float HIDDEN = 0.25;

// Whether any of the last picture's pixels around a place lies as far away as this thing did then. `slack` is
// the relative difference allowed. Fewer than sixteen pixels fail where leaves and gaps take turns.
float same_thing(float2 uv, float distance, float slack) {
    if (any(uv < 0) || any(uv > 1)) return 0;
    uint w, h;
    depth_before.GetDimensions(w, h);
    float2 size = float2(w, h), at = floor(uv * size - 0.5);
    // Four at a time, asked for at the corner they share.
    for (int i = 0; i < 4; i++) {
        float4 z = depth_before.Gather(linear_clamp, (at + float2(i & 1, i >> 1) * 2) / size);
        if (distance < 0 ? any(z == 0) : any(and(z > 0, abs(frame.view.y / max(z, 1e-30) - distance) < distance * slack))) return 1;
    }
    return 0;
}

// How much the distance changes from this pixel to the next, on the smoother side of it, relative to the distance.
float steepness(int2 p, float z) {
    int2 last = int2(frame.size.xy) - 1;
    float4 n = float4(depth.Load(int3(max(p - int2(1, 0), 0), 0)), depth.Load(int3(min(p + int2(1, 0), last), 0)),
                      depth.Load(int3(max(p - int2(0, 1), 0), 0)), depth.Load(int3(min(p + int2(0, 1), last), 0)));
    float4 d = abs(z / max(n, 1e-12) - 1);
    return min(d.x, d.y) + min(d.z, d.w);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void build_motion(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= frame.size.xy)) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(frame.size.xy);
    float z = depth.Load(int3(int2(id.xy), 0));
    float3 ray = view_ray(frame, uv);
    // The background is infinitely far away: only turning moves it.
    float4 before = z == 0 ? mul(frame.previous_view_proj, float4(ray, 0))
                           : mul(frame.previous_view_proj, float4(ray * (frame.view.y / z) + frame.camera_step.xyz, 1));
#if WEATHER
    // Clouds are near enough to shift against the sky behind them.
    if (z == 0) {
        uint w, h;
        clouds.GetDimensions(w, h);
        int3 at = int3(int2(uv * float2(w, h)), 0);
        if (clouds.Load(at).a < 0.9) {
            float3 p = normalize(ray) * places.Load(at).x * 1000 + frame.camera_step.xyz - weather.drift.xyz;
            before = mul(frame.previous_view_proj, float4(p, 1));
        }
    }
#endif
    float2 now = float2(uv.x * 2 - 1, 1 - uv.y * 2) - frame.jitter.xy;
    float2 step = before.w > 0 ? before.xy / before.w - now : float2(0);
    step *= float2(0.5, -0.5);
#if MOVING
    float4 own = moved.Load(int3(int2(id.xy), 0));
    step += own.xy;
    if (own.z > 0) before.w = own.z;
#endif
    motion[id.xy] = step;
    // On a slope seen from the side, neighbours are far apart without anything between them.
    doubt[id.xy] = HIDDEN * (1 - same_thing(uv + step, z == 0 ? -1 : before.w, z == 0 ? 0 : 0.02 + 1.5 * min(steepness(int2(id.xy), z), 1)));
#if MOVING
    if (own.w > 0) doubt[id.xy] = 1;
#endif
}
