// Flat and textured rectangles for the debug overlay, and what the editor of materials needs beyond them.
struct Rect {
    float4 area;   // x, y, width, height in pixels
    float4 uv;     // the same in the font atlas
    float4 color;
    float4 more;   // x: 0 as above, 1 a piece of a wire from uv.xy to uv.zw in pixels that is 2 * y wide,
                   //    2 letters in another size, 3 the large picture, 4 layer y of the small ones, 5 the map of the landscape; uv from 0 to 1 for these
};

struct Screen_Size {
    float4 size;
};

ConstantBuffer<Screen_Size> screen;
StructuredBuffer<Rect>      rects;
Texture2D<float>            atlas;
Texture2D<float4>           large;
Texture2DArray<float4>      small;
Texture2D<float4>           land;

struct Varyings {
    float4 position : SV_Position;
    float2 uv       : TEXCOORD0;
    nointerpolation float4 color : TEXCOORD1;
    nointerpolation uint   rect  : TEXCOORD2;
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
    o.rect = instance;
    return o;
}

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    Rect r = rects[i.rect];
    switch (int(r.more.x)) {
    case 1: {
        float2 p = i.position.xy - r.uv.xy, d = r.uv.zw - r.uv.xy;
        float  far = length(p - d * saturate(dot(p, d) / max(dot(d, d), 1e-6)));
        return float4(i.color.rgb, i.color.a * saturate(r.more.y - far + 0.5));
    }
    case 2: {
        float2 p = i.uv - 0.5, f = frac(p);
        int2   at = int2(floor(p));
        float4 four = float4(atlas.Load(int3(at, 0)), atlas.Load(int3(at + int2(1, 0), 0)), atlas.Load(int3(at + int2(0, 1), 0)), atlas.Load(int3(at + 1, 0)));
        return float4(i.color.rgb, i.color.a * lerp(lerp(four.x, four.y, f.x), lerp(four.z, four.w, f.x), f.y));
    }
    case 3: {
        uint w, h;
        large.GetDimensions(w, h);
        return float4(large.Load(int3(int2(i.uv * float2(w, h)), 0)).rgb, i.color.a);
    }
    case 4: {
        uint w, h, n;
        small.GetDimensions(w, h, n);
        return float4(small.Load(int4(int2(i.uv * float2(w, h)), int(r.more.y), 0)).rgb, i.color.a);
    }
    case 5: {
        uint w, h;
        land.GetDimensions(w, h);
        return float4(land.Load(int3(int2(i.uv * float2(w, h)), 0)).rgb, i.color.a);
    }
    }
    return float4(i.color.rgb, i.color.a * atlas.Load(int3(int2(i.uv), 0)));
}
