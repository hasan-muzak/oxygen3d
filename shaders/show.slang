// Puts a finished picture on the display as it is.
#include "common.slang"

Texture2D<float4> picture;
SamplerState      linear_clamp;

[shader("vertex")]
Screen vertex_main(uint id : SV_VertexID) { return screen_triangle(id); }

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target { return picture.SampleLevel(linear_clamp, i.uv, 0); }
