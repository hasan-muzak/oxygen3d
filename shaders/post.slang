// Maps the exposed picture to the display.
#include "common.slang"
#include "display.slang"

ConstantBuffer<Frame> frame;
Texture2D<float4>     scene;
#if GLARE
Texture2D<float4>     glare;
#endif
SamplerState          linear_clamp;

[shader("vertex")]
Screen vertex_main(uint id : SV_VertexID) {
    return screen_triangle(id);
}

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target {
    float3 color = scene.SampleLevel(linear_clamp, i.uv, 0).rgb;
#if COMPRESSED
    color /= max(1 - max(color.r, max(color.g, color.b)), 1.0 / 4000); // see temporal.slang
#endif
    if (frame.debug.z != 0) return float4(pow(saturate(color), 1 / 2.2), 1); // a debug picture
#if GLARE
    color = lerp(color, glare.SampleLevel(linear_clamp, i.uv, 0).rgb, GLARE_SHARE);
#endif
    color = to_display(color * frame.white.rgb);
    // Sub-LSB noise hides banding in smooth areas.
    float n = frac(52.9829189 * frac(dot(i.position.xy, float2(0.06711056, 0.00583715))));
    return float4(color + (n - 0.5) / 255, 1);
}
