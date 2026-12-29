// Flat and textured rectangles for the debug overlay.
struct Rect {
    float4 area;   // x, y, width, height in pixels
    float4 uv;     // the same in the font atlas
    float4 color;
};

struct Screen_Size {
    float4 size;
};

ConstantBuffer<Screen_Size> screen;
StructuredBuffer<Rect>      rects;
Texture2D<float>            atlas;

struct Varyings {
    float4 position : SV_Position;
    float2 uv       : TEXCOORD0;
    nointerpolation float4 color : TEXCOORD1;
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Rect r = rects[instance];
    const float2 CORNERS[6] = { float2(0, 0), float2(1, 0), float2(1, 1), float2(0, 0), float2(1, 1), float2(0, 1) };
    float2 corner = CORNERS[vertex];
    float2 p = (r.area.xy + corner * r.area.zw) / screen.size.xy;
    Varyings o;
    o.position = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1);
    o.uv = r.uv.xy + corner * r.uv.zw;
    o.color = r.color;
    return o;
}

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    return float4(i.color.rgb, i.color.a * atlas.Load(int3(int2(i.uv), 0)));
}
