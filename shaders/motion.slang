// How far each pixel moved since the last frame, from depth and camera motion.
// Objects that move by themselves will have to write their own.
#include "common.slang"

ConstantBuffer<Frame> frame;
Texture2D<float>      depth;
RWTexture2D<float2>   motion;  // previous minus current position, in screen widths and heights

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
    float2 now = float2(uv.x * 2 - 1, 1 - uv.y * 2) - frame.jitter.xy;
    float2 step = before.w > 0 ? before.xy / before.w - now : float2(0);
    motion[id.xy] = step * float2(0.5, -0.5);
}
