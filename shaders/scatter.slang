// Draws models that stand on the ground, into the picture or a shadow map.
//
// The picture takes two steps. The first finds the nearest leaf of every pixel,
// the second lights only that one, so many leaves behind each other cost little.
#include "atmosphere_common.slang"
#include "scatter_common.slang"
#if SHADOWS || CASTER
#include "shadow_common.slang"
#endif

ConstantBuffer<Frame>      frame;
#if CASTER
ConstantBuffer<Cascade>    cascade;
#elif SHADOWS && !HOLES
ConstantBuffer<Shadows>    shadows;
#endif
StructuredBuffer<float4>   centers;
StructuredBuffer<Instance> instances;
StructuredBuffer<Spread>   spreads;
StructuredBuffer<uint>     state;
StructuredBuffer<uint2>    list;
StructuredBuffer<Vertex>   vertices;
StructuredBuffer<Draw>     draw;
Texture2DArray<float4>     colors;     // rgb: square root of the colour, a: outline, or how much of the second picture shows
#if !HOLES
Texture2DArray<float4>     details;    // occlusion, normal y, roughness, normal x
#if SHADOWS
Texture2DArray<float>      shadow_map;
Texture2DArray<float2>     shadow_range;
#endif
#if ATMOSPHERE
Texture2D<float4>          transmittance;
Texture2D<float4>          multi;
#endif
#endif
SamplerState               tiling;
#if !HOLES
SamplerState               linear_clamp;
#include "surface_light.slang"
#endif

struct Varyings {
    float4 position : SV_Position;
    float2 uv       : TEXCOORD0;
    nointerpolation uint fade : TEXCOORD1;
#if !HOLES
    float2 uv2      : TEXCOORD2;
    float3 world    : TEXCOORD3;
    float3 normal   : TEXCOORD4;
    float  shelter  : TEXCOORD5;  // light the crown above keeps away
    nointerpolation float tint : TEXCOORD6;
#endif
};

float3 unfold(uint v) {
    float2 f = float2(int2(int(v << 16) >> 16, int(v) >> 16)) / 32767.0;
    float3 n = float3(f.x, 1 - abs(f.x) - abs(f.y), f.y);
    if (n.y < 0) n.xz = (1 - abs(n.zx)) * select(n.xz >= 0, float2(1), float2(-1));
    return normalize(n);
}

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    uint2 chosen = list[state[OFFSETS + draw[0].bucket] + instance];
    Instance o = instances[chosen.x];
    Vertex v = vertices[vertex];
    float4 turn = unpack_turn(o.turn);
    float3 world = centers[chosen.x / CELL_SPOTS].xyz + (o.place.xyz + rotate(turn, float3(v.x, v.y, v.z) * o.place.w));

    Varyings r;
#if CASTER
    float3 uvz = to_cascade(cascade, world);
    r.position = float4(uvz.x * 2 - 1, 1 - uvz.y * 2, uvz.z, 1);
#else
    r.position = mul(frame.view_proj, float4(world, 1));
#endif
    r.uv = v.uv;
    r.fade = chosen.y;
#if !HOLES
    r.uv2 = v.uv2;
    r.world = world;
    r.normal = rotate(turn, unfold(v.normal));
    // Low in a dense forest little sky is left.
    float height = saturate(v.y / spreads[o.info & 255u].size.x);
    r.shelter = lerp(1, lerp(0.35, 1, height * height * (3 - 2 * height)), o.shelter);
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
#if CASTER
        if (a < d.cutoff) discard;
#else
        // Soft edges: the temporal filter averages the noise.
        shown *= saturate((a - d.cutoff) / max(fwidth(a), 1e-3) + 0.5);
#endif
    }
#if !CASTER
    float noise = pixel_noise(i.position.xy, frame.size.z);
    if ((i.fade & 256u) != 0) noise = 1 - noise;
    if (shown <= noise) discard;
#endif
}
#else

// Turns a normal of a picture to the surface, without stored tangents.
float3 bend(float3 n, float2 tilt, float3 dx, float3 dy, float2 ux, float2 uy) {
    float3 a = cross(dy, n), b = cross(n, dx);
    float3 t = a * ux.x + b * uy.x, s = a * ux.y + b * uy.y;
    float  most = max(dot(t, t), dot(s, s));
    if (most <= 0) return n;
    float  scale = rsqrt(most);
    // Pictures start at the top, the normals in them point up.
    return normalize(n * sqrt(max(0.05, 1 - dot(tilt, tilt))) + t * (tilt.x * scale) - s * (tilt.y * scale));
}

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    Draw d = draw[0];
    float4 color = colors.Sample(tiling, float3(i.uv, d.layer));
    float4 detail = details.Sample(tiling, float3(i.uv, d.layer));
    float3 dx = ddx(i.world), dy = ddy(i.world);
    float3 smooth_normal = normalize(i.normal);
    float3 n = bend(smooth_normal, detail.wy * 2 - 1, dx, dy, ddx(i.uv), ddy(i.uv));
    float3 albedo = color.rgb * color.rgb;
    float2 surface = detail.xz; // occlusion, roughness
    float2 ux = ddx(i.uv2), uy = ddy(i.uv2);
    if (d.second >= 0) {
        float4 color2 = colors.SampleGrad(tiling, float3(i.uv2, d.second), ux, uy);
        float4 detail2 = details.SampleGrad(tiling, float3(i.uv2, d.second), ux, uy);
        albedo = lerp(albedo, color2.rgb * color2.rgb, color.a);
        surface = lerp(surface, detail2.xz, color.a);
        n = normalize(lerp(n, bend(smooth_normal, detail2.wy * 2 - 1, dx, dy, ux, uy), color.a));
    }
    // No two are quite the same.
    albedo *= lerp(float3(0.82, 0.86, 0.8), float3(1.14, 1.06, 1.0), i.tint);

    float3 sun = frame.sun_dir.xyz, view = -normalize(i.world);
    float3 up = normalize(i.world - frame.ground_center.xyz);
    Light  light = light_near_ground(frame, i.world, up);
    bool   leaves = d.cutoff > 0;
    float  nl = saturate(dot(n, sun));
#if SHADOWS
    if ((leaves || nl > 0) && any(light.sun > 0)) {
        float3 flat = sun;
        if (!leaves) {
            flat = normalize(cross(dx, dy));
            if (dot(flat, view) < 0) flat = -flat;
        }
        light.sun *= sun_shadow(shadow_map, shadow_range, shadows, i.world, flat, sun, pixel_noise(i.position.xy, frame.size.z));
    }
#endif
    // What the leaves above keep away of the sky, they give back in part as green.
    float3 sky = light.sky * (0.55 + 0.45 * dot(n, up)) * surface.x
               * lerp(float3(1), float3(0.62, 0.66, 0.40), (1 - i.shelter) / 0.65);
    float3 result;
    if (leaves) {
        // Light also comes through: yellower, and strongest towards the sun.
        float through = (0.55 * saturate(-dot(n, sun)) + 0.25 + 0.35 * pow(saturate(-dot(view, sun)), 6)) * i.shelter;
        float3 glow = albedo * float3(1.25, 1.1, 0.35);
        result = albedo / PI * (light.sun * (nl * 0.75 * i.shelter) + sky) + glow / PI * light.sun * (through * 0.6);
        result += light.sun * nl * ggx(n, view, sun, max(surface.y, 0.5), 0.03) * 0.3;
    } else {
        result = albedo / PI * (light.sun * nl + sky);
        if (nl > 0) result += light.sun * nl * ggx(n, view, sun, max(surface.y, 0.3), 0.04);
    }
    return float4(result, 1);
}
#endif
