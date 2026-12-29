// Draws models that stand on the ground, in two steps. The first finds the nearest leaf of every pixel,
// the second writes only that one to the G-buffer, so many leaves behind each other cost little.
// Shadow maps only need the first.
#include "scatter_common.slang"
#include "lighting_common.slang"

struct Shadow_View {
    float4x4 view_proj;  // from positions relative to the camera to the map
};

ConstantBuffer<Frame>      frame;
#if SHADOW
ConstantBuffer<Shadow_View> view;
#endif
StructuredBuffer<float4>   centers;
StructuredBuffer<Instance> instances;
StructuredBuffer<uint>     state;
StructuredBuffer<uint2>    list;
StructuredBuffer<Vertex>   vertices;
StructuredBuffer<Spread>   spreads;
StructuredBuffer<Draw>     draw;
Texture2DArray<float4>     colors;     // rgb: square root of the colour, a: outline, or how much of the second picture shows
Texture2DArray<float4>     details;    // occlusion, normal y, roughness, normal x
SamplerState               tiling;

struct Varyings {
    float4 position : SV_Position;
    float2 uv       : TEXCOORD0;
    nointerpolation uint fade : TEXCOORD1;
#if !HOLES
    float2 uv2      : TEXCOORD2;
    nointerpolation float tint : TEXCOORD3;
    float3 world    : TEXCOORD4;
    float3 normal   : TEXCOORD5;
    float  sky      : TEXCOORD6;  // share of the sky that the plants around leave free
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
#if SHADOW
    r.position = mul(view.view_proj, float4(world, 1));
#else
    r.position = mul(frame.view_proj, float4(world, 1));
#endif
    r.uv = v.uv;
    r.fade = chosen.y;
#if !HOLES
    r.uv2 = v.uv2;
    r.tint = random_of(o.info * 7u);
    r.world = world;
    float2 flat = float2(int2(int(v.normal << 16) >> 16, int(v.normal) >> 16)) / 32767;
    float3 n = float3(flat.x, 1 - abs(flat.x) - abs(flat.y), flat.y);
    if (n.y < 0) n.xz = (1 - abs(n.zx)) * select(n.xz >= 0, float2(1), float2(-1));
    r.normal = rotate(turn, normalize(n));
    Spread s = spreads[o.info & 255u];
    bool tree = s.chance.y == 0;
    r.sky = canopy_light(o.shelter, tree ? v.y / s.size.x : 0);
    // Deep inside a crown, its own leaves hide the sky.
    if (tree && draw[0].cutoff > 0) r.sky *= lerp(0.55, 1, saturate(length(float2(v.x, v.z)) / s.size.y));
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
#if SHADOW
    float noise = pixel_noise(i.position.xy, 0); // maps are kept; they must not flicker
#else
    float noise = pixel_noise(i.position.xy, frame.size.z);
#endif
    if ((i.fade & 256u) != 0) noise = 1 - noise;
    if (shown <= noise) discard;
}
#else

// Normal from a texture without stored tangents, from how position and texture change on the screen.
float3 bend_normal(float3 n, float3 dx, float3 dy, float2 ux, float2 uy, float2 bump) {
    float3 a = cross(dy, n), b = cross(n, dx);
    float3 t = a * ux.x + b * uy.x, u = a * ux.y + b * uy.y;
    float  scale = (dot(a, dx) < 0 ? -1 : 1) * rsqrt(max(max(dot(t, t), dot(u, u)), 1e-20));
    float  z = sqrt(saturate(1 - dot(bump, bump)));
    return normalize((t * bump.x - u * bump.y) * scale + n * z); // pictures start at the top
}

[shader("fragment")]
GBuffer fragment_main(Varyings i) {
    Draw d = draw[0];
    float4 color = colors.Sample(tiling, float3(i.uv, d.layer));
    float4 detail = details.Sample(tiling, float3(i.uv, d.layer));
    float2 ux = ddx(i.uv), uy = ddy(i.uv), ux2 = ddx(i.uv2), uy2 = ddy(i.uv2);
    float3 dx = ddx(i.world), dy = ddy(i.world);
    Surface s;
    s.albedo = color.rgb * color.rgb;
    s.kind = d.cutoff > 0 ? LEAF : SOLID;
    float3 n = normalize(i.normal);
    if (s.kind == LEAF) {
        // Both sides of a leaf are drawn; the normal is for the one that is seen.
        float3 facing = cross(dx, dy);
        if (dot(facing, i.world) > 0) facing = -facing;
        if (dot(n, facing) < 0) n = -n;
    }
    float2 bump = detail.wy * 2 - 1;
    if (d.second >= 0) {
        float3 color2 = colors.SampleGrad(tiling, float3(i.uv2, d.second), ux2, uy2).rgb;
        float4 detail2 = details.SampleGrad(tiling, float3(i.uv2, d.second), ux2, uy2);
        s.albedo = lerp(s.albedo, color2 * color2, color.a);
        n = bend_normal(n, dx, dy, ux2, uy2, (detail2.wy * 2 - 1) * color.a);
        bump *= 1 - color.a;
        detail = lerp(detail, detail2, color.a);
    }
    s.normal = bend_normal(n, dx, dy, ux, uy, bump);
    // No two are quite the same.
    s.albedo *= lerp(float3(0.82, 0.86, 0.8), float3(1.14, 1.06, 1.0), i.tint);
    s.roughness = detail.b;
    s.occlusion = detail.r * i.sky;
    return pack_surface(s);
}
#endif
