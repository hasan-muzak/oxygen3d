// The bolts of lightning: bright ribbons, added to the picture before it is filtered.
#include "fog_common.slang"

struct Segment {
    float4 a;  // xyz: end (m), w: radius of what glows (m)
    float4 b;  // xyz: other end, w: luminance times the exposure of 1 (cd/m2)
};

ConstantBuffer<Frame>      frame;
ConstantBuffer<Weather>    weather;
StructuredBuffer<Exposure> exposure;
StructuredBuffer<Segment>  segments;
Texture2D<float>           depth;
Texture3D<float4>          fog;
SamplerState               linear_clamp;

struct Varyings {
    float4 position : SV_Position;
    float  across   : TEXCOORD0;
    float  view     : TEXCOORD1;
    nointerpolation float light : TEXCOORD2;
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    static const float2 CORNERS[6] = {float2(-1, 0), float2(1, 0), float2(1, 1), float2(-1, 0), float2(1, 1), float2(-1, 1)};
    Segment s = segments[instance];
    float2 c = CORNERS[vertex];
    float3 p = lerp(s.a.xyz, s.b.xyz, c.y), side = normalize(cross(s.b.xyz - s.a.xyz, p));
    // Never thinner than a pixel; the light stays the same.
    float wide = max(s.a.w, frame.view.w * length(p) * 0.9);
    Varyings o;
    o.position = mul(frame.view_proj, float4(p + side * (c.x * wide), 1));
    o.across = c.x;
    o.view = o.position.w;
    o.light = s.b.w * s.a.w / wide;
    return o;
}

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    float z = depth.Load(int3(int2(i.position.xy), 0));
    if (z > 0 && frame.view.y / z < i.view) discard;
    float2 uv = i.position.xy / float2(frame.size.xy);
    float through = weather.fog.x > 0 ? fog_until(weather, fog, linear_clamp, uv, i.view).a : 1;
    float shape = exp(-3 * i.across * i.across);
    return float4(float3(0.75, 0.88, 1.25) * min(i.light * shape * through * exposure[0].now, 1500), 0);
}
