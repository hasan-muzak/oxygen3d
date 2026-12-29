// Draws the ground as seen from straight above: height, colour, forest and normal.
#include "terrain_vertex.slang"
#include "lighting_common.slang"

struct Map_View {
    float4x4 view_proj;  // from positions relative to the camera to the map
};

ConstantBuffer<Frame>     frame;
ConstantBuffer<Map_View>  view;
StructuredBuffer<Patch>   patches;
Texture2DArray<float4>    heights;
Texture2DArray<float4>    albedos;    // a: how much forest stands on it
Texture2DArray<float4>    normals;
SamplerState              linear_clamp;

struct Varyings {
    float4 position : SV_Position;
    float2 uv       : TEXCOORD0;
    nointerpolation uint slot : TEXCOORD1;
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Patch q = patches[instance];
    Ground g = ground_vertex(frame, q, heights, vertex);
    Varyings o;
    o.position = mul(view.view_proj, float4(g.world, 1));
    o.uv = (float2(g.grid) * float(TEXELS - 1) / float(QUADS) + 0.5) / float(TEXELS);
    o.slot = uint(q.info.y);
    return o;
}

struct Out {
    float4 color  : SV_Target0;  // rgb: square root of the albedo, a: forest
    float4 normal : SV_Target1;
};

[shader("fragment")]
Out fragment_main(Varyings i) {
    float3 uvw = float3(i.uv, i.slot);
    float3 n = normalize(normals.Sample(linear_clamp, uvw).xyz * 2 - 1);
    Out o = {albedos.Sample(linear_clamp, uvw), float4(octahedron(n) * 0.5 + 0.5, 0, 0)};
    return o;
}
