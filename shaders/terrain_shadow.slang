// Draws the ground into a shadow map.
#include "terrain_vertex.slang"

struct Shadow_View {
    float4x4 view_proj;  // from positions relative to the camera to the map
};

ConstantBuffer<Frame>       frame;
ConstantBuffer<Shadow_View> view;
StructuredBuffer<Patch>     patches;
Texture2DArray<float4>      heights;

[shader("vertex")]
float4 vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) : SV_Position {
    return mul(view.view_proj, float4(ground_vertex(frame, patches[instance], heights, vertex).world, 1));
}
