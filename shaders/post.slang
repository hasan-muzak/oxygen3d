// Maps the exposed picture to the display.
#include "common.slang"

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

// Paper is lit brighter than the scene it shows: middle grey comes out as sRGB 0.51.
static const float PRINT = 2.0;

// AgX, after Troy Sobotka; polynomial fit by Benjamin Wrensch. Bright colours turn pale
// instead of shifting in hue, which matters most around the sun.
float3 agx(float3 c) {
    c = float3(dot(c, float3(0.842479062253094, 0.0784335999999992, 0.0792237451477643)),
               dot(c, float3(0.0423282422610123, 0.878468636469772, 0.0791661274605434)),
               dot(c, float3(0.0423756549057051, 0.0784336, 0.879142973793104)));
    c = saturate((log2(max(c, 1e-10)) + 12.47393) / (4.026069 + 12.47393));
    float3 c2 = c * c, c4 = c2 * c2;
    c = 15.5 * c4 * c2 - 40.14 * c4 * c + 31.96 * c4 - 6.868 * c2 * c + 0.4298 * c2 + 0.1191 * c - 0.00232;
    // The base curve is as flat as a film negative; this is the print.
    c = pow(max(c, 0), 1.4);
    c = lerp(dot(c, float3(0.2126, 0.7152, 0.0722)), c, 1.25);
    c = float3(dot(c, float3( 1.19687900512017,   -0.0980208811401368, -0.0990297440797205)),
               dot(c, float3(-0.0528968517574562,  1.15190312990417,   -0.0989611768448433)),
               dot(c, float3(-0.0529716355144438, -0.0980434501171241,  1.15107367264116)));
    return saturate(c);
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
    color = agx(color * frame.white.rgb * PRINT);
    // Sub-LSB noise hides banding in smooth areas.
    float n = frac(52.9829189 * frac(dot(i.position.xy, float2(0.06711056, 0.00583715))));
    return float4(color + (n - 0.5) / 255, 1);
}
