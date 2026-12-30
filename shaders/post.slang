// Turns the exposed picture into that of the display. EXTRA holds everything that is off by default.
#include "common.slang"
#include "display.slang"
#include "post_common.slang"

ConstantBuffer<Frame> frame;
ConstantBuffer<Post>  post;
#if EXTRA
StructuredBuffer<Lens> lens;
#endif
Texture2D<float4>     scene;
Texture3D<float4>     table;
#if GLARE
Texture2D<float4>     glare;
#endif
#if EXTRA
Texture3D<float2>     areas;
#endif
SamplerState          linear_clamp;

[shader("vertex")]
Screen vertex_main(uint id : SV_VertexID) {
    return screen_triangle(id);
}

float3 open_(float3 c) { return post.glare.y > 0 ? expand(c) : c; }

#if EXTRA
// Sharpens by as much as fits between the neighbours, so no edge gets a halo. After the idea of AMD's RCAS.
float3 sharpened(float2 uv, float2 size) {
    int2 p = int2(uv * size), last = int2(size) - 1;
    float3 c = scene.Load(int3(p, 0)).rgb;
    float3 n[4] = {scene.Load(int3(max(p - int2(1, 0), 0), 0)).rgb, scene.Load(int3(min(p + int2(1, 0), last), 0)).rgb,
                   scene.Load(int3(max(p - int2(0, 1), 0), 0)).rgb, scene.Load(int3(min(p + int2(0, 1), last), 0)).rgb};
    if (post.glare.y == 0) { c = compress(c); for (int i = 0; i < 4; i++) n[i] = compress(n[i]); }
    float3 low = min(min(n[0], n[1]), min(n[2], n[3])), high = max(max(n[0], n[1]), max(n[2], n[3]));
    // The largest weight that keeps the result between 0 and 1, and no edge steeper than twice.
    float3 fit = min(min(low, c) / max(4 * high, 1e-5), (1 - max(high, c)) / max(4 * (1 - low), 1e-5));
    float  w = -min(min(fit.r, min(fit.g, fit.b)), 0.1875) * post.lens.x;
    c = clamp((c + w * (n[0] + n[1] + n[2] + n[3])) / (1 + 4 * w), min(low, c), max(high, c));
    return expand(c);
}

float random(float2 p, float t) { return frac(sin(dot(float3(p, t), float3(12.9898, 78.233, 37.719))) * 43758.5453); }

// Reflections of the sun between the lenses: discs on the line through the middle, a ring, and a streak.
float3 flare(float2 uv) {
    float3 sun = lens[0].sun.rgb;
    if (post.sun.z == 0 || dot(sun, float3(1)) <= 0) return 0;
    float2 wide = float2(post.glare.w, 1), at = post.sun.xy - 0.5, p = uv - 0.5;
    float3 sum = 0;
    static const float3 GHOSTS[5] = {float3(-0.35, 0.05, 0.5), float3(-0.7, 0.11, 0.25), float3(0.45, 0.035, 0.5), float3(-1.25, 0.18, 0.12), float3(0.2, 0.02, 0.8)};
    for (int i = 0; i < 5; i++) for (int c = 0; c < 3; c++) {
        // Glass bends blue more than red.
        float2 d = (p - at * GHOSTS[i].x * (1 + 0.03 * float(c - 1))) * wide;
        float  r = length(d) / GHOSTS[i].y;
        sum[c] += GHOSTS[i].z * smoothstep(1, 0.85, r) * (0.35 + 0.65 * r * r);
    }
    float2 d = (p - at) * wide;
    for (int c = 0; c < 3; c++) sum[c] += 0.25 * exp(-pow((length(d) - 0.32 - 0.012 * float(c)) * 60, 2));
    sum += float3(0.3, 0.5, 1) * 0.6 * exp(-abs(d.y) * 220) * exp(-abs(d.x) * 3);
    return sum * sun * 0.02 * post.glare.z;
}
#endif

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target {
#if EXTRA
    uint w, h;
    scene.GetDimensions(w, h);
    float2 size = float2(w, h), uv = bend(i.uv, post.lens.z, post.glare.w);
    float3 color = post.lens.x > 0 && post.lens.z == 0 ? sharpened(uv, size) : open_(scene.SampleLevel(linear_clamp, uv, 0).rgb);
    if (post.lens.y > 0) {
        float2 away = uv - 0.5;
        float2 shift = away * dot(away, away) * 4 * post.lens.y;  // grows with the third power towards the corners
        color.r = open_(scene.SampleLevel(linear_clamp, uv - shift, 0).rgb).r;
        color.b = open_(scene.SampleLevel(linear_clamp, uv + shift, 0).rgb).b;
    }
#else
    float2 uv = i.uv;
    float3 color = open_(scene.SampleLevel(linear_clamp, uv, 0).rgb);
#endif
    if (frame.debug.z != 0) return float4(pow(saturate(color), 1 / 2.2), 1); // a debug picture
#if GLARE
    color = lerp(color, glare.SampleLevel(linear_clamp, uv, 0).rgb, post.glare.x);
#endif
#if EXTRA
    if (post.local.w > 0) color *= local_gain(post, areas, linear_clamp, uv, color);
    if (post.glare.z > 0) color += flare(i.uv);
    float2 v = (i.uv - 0.5 - post.more.xy) * 2 * lerp(float2(1), float2(post.glare.w, 1), post.vignette.z);
    float  corner = length(lerp(float2(1), float2(post.glare.w, 1), post.vignette.z));
    color *= 1 - post.vignette.x * smoothstep(post.vignette.y, 1, length(v) / corner);
#endif
    color = to_display(table, linear_clamp, color);
#if EXTRA
    if (post.vignette.w > 0) {
        float2 q = i.position.xy / max(post.more.z * float(h) / 1080, 1);
        float3 n = float3(random(floor(q), post.lens.w), random(floor(q) + 71, post.lens.w), random(floor(q) + 137, post.lens.w)) - 0.5;
        float  l = dot(color, LUMA);
        // Film shows its grain in the middle tones; black and white are smooth.
        color += lerp(float3(n.x), n, post.more.w) * post.vignette.w * 0.25 * sqrt(max(l * (1 - l), 0) * 4);
    }
#endif
    // Sub-LSB noise hides banding in smooth areas.
    float n = frac(52.9829189 * frac(dot(i.position.xy, float2(0.06711056, 0.00583715))));
    return float4(color + (n - 0.5) / 255, 1);
}
