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
StructuredBuffer<uint2>    places;     // of every picture. x: which of the three sizes and the place in it, y: mips that are not used yet
StructuredBuffer<Draw>     draw;
// Every picture lies in one of them, as large as it is seen; see engine/render/mips.odin.
// Colours. rgb: square root of the colour, a: outline, or how much of the second picture shows. Details: occlusion, normal y, roughness, normal x.
Texture2DArray<float4>     colors_256;
Texture2DArray<float4>     details_256;
Texture2DArray<float4>     colors_1024;
Texture2DArray<float4>     details_1024;
Texture2DArray<float4>     colors_2048;
Texture2DArray<float4>     details_2048;
SamplerState               tiling;

struct Picture_Spot {
    float2 uv, gx, gy;
    uint   size, slot;
    float  coarser; // mips, while a finer picture that has just come is shown bit by bit
};

// `gx` and `gy`: how `uv` changes from pixel to pixel.
Picture_Spot picture_spot(int picture, float2 uv, float2 gx, float2 gy) {
    uint2 p = places[picture];
    Picture_Spot s = {uv, gx, gy, p.x >> 16, p.x & 0xffff, 0};
    float hidden = asfloat(p.y);
    if (hidden > 0) {
        float side = s.size == 0 ? 256 : s.size == 1 ? 1024 : 2048;
        s.coarser = max(hidden - max(0.5 * log2(clamp(min(dot(gx, gx), dot(gy, gy)) * side * side, 1e-12, 1e12)), 0), 0);
        s.gx *= exp2(s.coarser);
        s.gy *= exp2(s.coarser);
    }
    return s;
}

#define READ_PICTURE(NAME, ARRAY) \
float4 NAME##_grad(Picture_Spot s) { \
    float3 at = float3(s.uv, s.slot); \
    if (s.size == 0) return ARRAY##_256.SampleGrad(tiling, at, s.gx, s.gy); \
    if (s.size == 1) return ARRAY##_1024.SampleGrad(tiling, at, s.gx, s.gy); \
    return ARRAY##_2048.SampleGrad(tiling, at, s.gx, s.gy); \
} \
/* From how the coordinates of the pixels themselves change. All of a draw read the same array. */ \
float4 NAME(Picture_Spot s, float bias) { \
    float3 at = float3(s.uv, s.slot); \
    if (s.size == 0) return ARRAY##_256.SampleBias(tiling, at, bias + s.coarser); \
    if (s.size == 1) return ARRAY##_1024.SampleBias(tiling, at, bias + s.coarser); \
    return ARRAY##_2048.SampleBias(tiling, at, bias + s.coarser); \
}
READ_PICTURE(read_colors, colors)
READ_PICTURE(read_details, details)

#if !SHADOW
// How far the wind moves a point of a plant. Gusts run over the land with the wind.
float3 sway(Spread s, Instance o, float3 foot, float height, float3 v, bool leaf, float4 wind) {
    float speed = length(wind.xyz);
    bool  tree = s.chance.y == 0;
    if (speed < 0.2 || height <= 0 || !(tree || leaf) || dot(foot, foot) > 1e6) return 0;
    float  t = wind.w, own = random_of(o.info);
    float3 q = frame.place.xyz + foot / 512;
    // All of these repeat with the tiles and with the hour.
    float  gust = 0.55 + 0.3 * sin(2 * PI * (dot(q, float3(3, 5, 2)) - 0.11 * t)) + 0.25 * sin(2 * PI * (dot(q, float3(-7, 4, 9)) - 0.19 * t));
    float  tall = max(s.size.x * o.place.w, 0.3), x = saturate(height / tall);
    float  push = min(speed * speed, 400) * gust;
    // Tall trees bend farther and more slowly.
    float  lean = push * tall * 1.1e-4 * x * x * (1 + 0.5 * sin(2 * PI * ((tree ? 0.22 : 0.9) * t + own)));
    float3 move = wind.xyz / speed * lean;
    if (leaf) {
        float a = 2 * PI * (1.3 * t + own + dot(v, float3(0.9, 0.7, 1.1)));
        move += float3(sin(a), cos(a * 2 + 1), sin(a + 2)) * 0.012 * min(speed * gust * 0.2, 2) * (tree ? 1 : x);
    }
    return move;
}
#endif

struct Varyings {
    float4 position : SV_Position;
#if SIDE
    float  clip     : SV_ClipDistance;
#endif
    float2 uv       : TEXCOORD0;
    nointerpolation uint fade : TEXCOORD1;
#if !HOLES
    float2 uv2      : TEXCOORD2;
    nointerpolation float tint : TEXCOORD3;
    float3 world    : TEXCOORD4;
    float3 normal   : TEXCOORD5;
    float  sky      : TEXCOORD6;  // share of the sky that the plants around leave free
#if MOVING
    float3 moved    : TEXCOORD7;
#endif
#endif
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    uint2 chosen = list[state[OFFSETS + draw[0].bucket] + instance];
    Instance o = instances[chosen.x];
    Vertex v = vertices[vertex];
    float4 turn = unpack_turn(o.turn);
    float3 foot = centers[chosen.x / CELL_SPOTS].xyz + o.place.xyz;
    float3 world = centers[chosen.x / CELL_SPOTS].xyz + (o.place.xyz + rotate(turn, float3(v.x, v.y, v.z) * o.place.w));
#if !SHADOW
    // Shadow maps are kept, so they show plants as if they stood still.
    float3 still = world;
    world += sway(spreads[o.info & 255u], o, foot, v.y * o.place.w, float3(v.x, v.y, v.z), draw[0].cutoff > 0, frame.wind);
#endif

    Varyings r;
#if SHADOW
    r.position = mul(view.view_proj, float4(world, 1));
#else
    r.position = mul(frame.view_proj, float4(world, 1));
#endif
#if SIDE
    r.clip = dot(frame.clip.xyz, world) + frame.clip.w;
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
#if MOVING
    // Only its own movement; the motion pass adds that of the camera.
    float3 old = still + sway(s, o, foot, v.y * o.place.w, float3(v.x, v.y, v.z), draw[0].cutoff > 0, frame.wind_before);
    float4 a = mul(frame.previous_view_proj, float4(old + frame.camera_step.xyz, 1)), b = mul(frame.previous_view_proj, float4(world + frame.camera_step.xyz, 1));
    r.moved = min(a.w, b.w) > 0.05 ? float3((a.xy / a.w - b.xy / b.w) * float2(0.5, -0.5), min(a.w, 60000)) : float3(0);
#endif
#endif
    return r;
}

#if HOLES
[shader("fragment")]
void fragment_main(Varyings i) {
    Draw d = draw[0];
    float shown = float(i.fade & 255u) / 255;
    if (d.cutoff > 0) {
#if SHADOW
        float finer = 0;
#else
        float finer = frame.jitter.z;
#endif
        float a = read_colors(picture_spot(d.layer, i.uv, ddx(i.uv) * exp2(finer), ddy(i.uv) * exp2(finer)), finer).a;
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

struct Target {
    GBuffer surface;
#if MOVING
    float4 moved : SV_Target2;  // see motion.slang
#endif
};

[shader("fragment")]
Target fragment_main(Varyings i) {
    Draw d = draw[0];
    float2 ux = ddx(i.uv), uy = ddy(i.uv);
    Picture_Spot first = picture_spot(d.layer, i.uv, ux * frame.jitter.w, uy * frame.jitter.w);
    float4 color = read_colors(first, frame.jitter.z), detail = read_details(first, frame.jitter.z);
    float2 ux2 = ddx(i.uv2) * frame.jitter.w, uy2 = ddy(i.uv2) * frame.jitter.w;
    float3 dx = ddx(i.world), dy = ddy(i.world);
    Surface s;
    s.albedo = color.rgb * color.rgb;
    s.kind = d.cutoff > 0 ? LEAF : SOLID;
    float3 n = normalize(i.normal);
    if (s.kind == LEAF) {
        // Both sides of a leaf are drawn; the normal is for the one that is seen.
        float3 facing = cross(dx, dy);
        if (dot(facing, i.world - frame.eye.xyz) > 0) facing = -facing;
        if (dot(n, facing) < 0) n = -n;
    }
    float2 bump = detail.wy * 2 - 1;
    if (d.second >= 0) {
        Picture_Spot over = picture_spot(d.second, i.uv2, ux2, uy2);
        float3 color2 = read_colors_grad(over).rgb;
        float4 detail2 = read_details_grad(over);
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
    if (frame.debug.x >= SHOW_PICTURES) {
        float2 a = first.gx * 2048, b = first.gy * 2048;
        float  asked = max(0.5 * log2(max(min(dot(a, a), dot(b, b)), 1e-12)) - first.coarser, 0);
        float  held = (first.size == 0 ? 3 : first.size == 1 ? 1 : 0) + asfloat(places[d.layer].y);
        s.albedo = picture_view(frame.debug.x, asked, max(asked, held), true, first.size << 16 | first.slot, false);
    }
    Target o;
    o.surface = pack_surface(s);
#if MOVING
    o.moved = float4(i.moved, 0);
#endif
    return o;
}
#endif
