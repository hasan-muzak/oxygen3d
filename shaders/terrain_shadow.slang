// Draws terrain into one shadow cascade.
#include "shadow_common.slang"
#include "terrain_vertex.slang"

ConstantBuffer<Frame>   frame;
StructuredBuffer<Patch> patches;
ConstantBuffer<Cascade> cascade;
Texture2DArray<float4>  heights;

[shader("vertex")]
float4 vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) : SV_Position {
    Ground g = ground_vertex(frame, patches[instance], heights, vertex);
    float3 uvz = to_cascade(cascade, g.world);
    return float4(uvz.x * 2 - 1, 1 - uvz.y * 2, uvz.z, 1);
}
