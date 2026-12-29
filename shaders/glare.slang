// Light that lenses and eyes scatter around bright things. Every step of the pyramid is
// twice as wide and holds the same share of the light, which gives the 1 / r^2 falloff of real glare.
#include "common.slang"

struct Glare {
    float4 info;  // x: 1 when the source is compressed, y: weight of the coarser steps
};

ConstantBuffer<Glare> glare;
Texture2D<float4>     source;
Texture2D<float4>     coarse;
RWTexture2D<float4>   output;
SamplerState          linear_clamp;

float3 read(float2 uv) {
    float3 c = source.SampleLevel(linear_clamp, uv, 0).rgb;
    if (glare.info.x > 0) c /= max(1 - max(c.r, max(c.g, c.b)), 1.0 / 4000);
    return c;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void shrink(uint3 id : SV_DispatchThreadID) {
    uint w, h, sw, sh;
    output.GetDimensions(w, h);
    source.GetDimensions(sw, sh);
    if (id.x >= w || id.y >= h) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(w, h), t = 0.5 / float2(w, h);
    // Overlapping boxes, so nothing small jumps from texel to texel.
    float3 c = read(uv) * 0.25;
    c += (read(uv + t * float2(-0.5, -0.5)) + read(uv + t * float2(0.5, -0.5)) + read(uv + t * float2(-0.5, 0.5)) + read(uv + t * float2(0.5, 0.5))) * 0.125;
    c += (read(uv + t * float2(-1.5, 0)) + read(uv + t * float2(1.5, 0)) + read(uv + t * float2(0, -1.5)) + read(uv + t * float2(0, 1.5))) * 0.0625;
    output[id.xy] = float4(c, 1);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void grow(uint3 id : SV_DispatchThreadID) {
    uint w, h, cw, ch;
    output.GetDimensions(w, h);
    coarse.GetDimensions(cw, ch);
    if (id.x >= w || id.y >= h) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(w, h), t = 1 / float2(cw, ch);
    float3 c = 0;
    const float2 AT[4] = {float2(-0.5, -0.5), float2(0.5, -0.5), float2(-0.5, 0.5), float2(0.5, 0.5)};
    for (int i = 0; i < 4; i++) c += coarse.SampleLevel(linear_clamp, uv + AT[i] * t, 0).rgb * 0.25;
    output[id.xy] = float4(lerp(source.SampleLevel(linear_clamp, uv, 0).rgb, c, glare.info.y), 1);
}
