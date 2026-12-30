// What the camera finds out by itself: how far the thing in the middle is, and how much of the sun it sees. The GPU
// keeps both, so nothing waits for the CPU to read them.
#include "common.slang"
#include "post_common.slang"

struct Watch {
    float4 a;  // x: seconds since the last frame, y: distance set by hand or 0, z: speed of the focus, w: 1 to jump
    float4 b;  // xy: nearest and farthest focus (m), zw: the sun in the picture
    float4 c;  // xy: half the size of its disc in the picture, z: 1 when it can be in it
};

ConstantBuffer<Frame>    frame;
ConstantBuffer<Watch>    watch;
RWStructuredBuffer<Lens> lens;
Texture2D<float>         depth;
Texture2D<float4>        scene;

[shader("compute")]
[numthreads(1, 1, 1)]
void look() {
    Lens s = lens[0];
    float wanted = watch.a.y;
    if (wanted <= 0) {
        // The nearest quarter of a patch in the middle, so one blade of grass does not take the focus.
        float z[25] = {};
        for (int i = 0; i < 25; i++) {
            float2 uv = 0.5 + (float2(i % 5, i / 5) - 2) * 0.012;
            float  v = depth.Load(int3(int2(uv * float2(frame.size.xy)), 0));
            int    k = i;
            for (; k > 0 && z[k - 1] < v; k--) z[k] = z[k - 1];
            z[k] = v;
        }
        wanted = clamp(frame.view.y / max(z[6], 1e-9), watch.b.x, watch.b.y);
        // Small changes are ignored, or the focus would never rest.
        if (s.wanted > 0 && abs(log2(wanted / s.wanted)) < 0.08) wanted = s.wanted;
    }
    bool jump = watch.a.w > 0 || s.started == 0;
    s.wanted = wanted;
    // Lenses turn by even steps in 1 / distance.
    s.focus = jump ? wanted : 1 / lerp(1 / s.focus, 1 / wanted, 1 - exp(-watch.a.z * watch.a.x));

    float3 sun = 0;
    if (watch.c.z > 0) for (int i = 0; i < 16; i++) {
        float a = float(i) * 2.39996;
        float2 uv = watch.b.zw + sqrt((float(i) + 0.5) / 16) * watch.c.xy * float2(cos(a), sin(a));
        if (all(uv > 0) && all(uv < 1)) sun += scene.Load(int3(int2(uv * float2(frame.size.xy)), 0)).rgb / 16;
    }
    // Only the disc itself is bright enough; the sky around it makes no reflections.
    sun = max(sun - 40, 0) / 100;
    s.sun.rgb = jump ? sun : lerp(s.sun.rgb, sun, 1 - exp(-12 * watch.a.x));
    s.started = 1;
    lens[0] = s;
}
