// Draws models that stand on the ground, in two steps. The first finds the nearest leaf of every pixel,
// the second colours only that one, so many leaves behind each other cost little.
#include "scatter_common.slang"

ConstantBuffer<Frame>      frame;
StructuredBuffer<float4>   centers;
StructuredBuffer<Instance> instances;
StructuredBuffer<uint>     state;
StructuredBuffer<uint2>    list;
StructuredBuffer<Vertex>   vertices;
StructuredBuffer<Draw>     draw;
Texture2DArray<float4>     colors;     // rgb: square root of the colour, a: outline, or how much of the second picture shows
SamplerState               tiling;

struct Varyings {
    float4 position : SV_Position;
    float2 uv       : TEXCOORD0;
    nointerpolation uint fade : TEXCOORD1;
#if !HOLES
    float2 uv2      : TEXCOORD2;
    nointerpolation float tint : TEXCOORD3;
#endif
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    uint2 chosen = list[state[OFFSETS + draw[0].bucket] + instance];
    Instance o = instances[chosen.x];
    Vertex v = vertices[vertex];
    float4 turn = unpack_turn(o.turn);
    float3 world = centers[chosen.x / CELL_SPOTS].xyz + (o.place.xyz + rotate(turn, float3(v.x, v.y, v.z) * o.place.w));

    Varyings r;
    r.position = mul(frame.view_proj, float4(world, 1));
    r.uv = v.uv;
    r.fade = chosen.y;
#if !HOLES
    r.uv2 = v.uv2;
    r.tint = random_of(o.info * 7u);
#endif
    return r;
}

#if HOLES
[shader("fragment")]
void fragment_main(Varyings i) {
    Draw d = draw[0];
    float shown = float(i.fade & 255u) / 255;
    if (d.cutoff > 0) {
        float a = colors.Sample(tiling, float3(i.uv, d.layer)).a;
        // Soft edges: the temporal filter averages the noise.
        shown *= saturate((a - d.cutoff) / max(fwidth(a), 1e-3) + 0.5);
    }
    float noise = pixel_noise(i.position.xy, frame.size.z);
    if ((i.fade & 256u) != 0) noise = 1 - noise;
    if (shown <= noise) discard;
}
#else

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    Draw d = draw[0];
    float4 color = colors.Sample(tiling, float3(i.uv, d.layer));
    float3 albedo = color.rgb * color.rgb;
    float2 ux = ddx(i.uv2), uy = ddy(i.uv2);
    if (d.second >= 0) {
        float3 color2 = colors.SampleGrad(tiling, float3(i.uv2, d.second), ux, uy).rgb;
        albedo = lerp(albedo, color2 * color2, color.a);
    }
    // No two are quite the same.
    albedo *= lerp(float3(0.82, 0.86, 0.8), float3(1.14, 1.06, 1.0), i.tint);
    return float4(albedo * SURFACE_BRIGHTNESS, 1);
}
#endif
