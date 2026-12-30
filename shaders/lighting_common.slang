// Surfaces and how they reflect light. Used by the lighting pass; things drawn after
// it, such as water, call the same functions.
#ifndef OXYGEN_LIGHTING_COMMON
#define OXYGEN_LIGHTING_COMMON
#include "common.slang"
#ifndef MODELS
#define MODELS 0  // 1 where varnish, cloth, brushed metal, skin and light of their own are known; see material_models.slang
#endif

// What a surface is made of, beyond its colour.
static const uint SOLID = 0;
static const uint LEAF  = 1;  // lets light through
static const uint METAL = 2;
static const uint CROWN = 3;  // many leaves together, seen from too far away to tell them apart

// Leaves shade each other. These shares of the light of the sun and of the sky reach those that are seen, measured against a crown whose
// leaves are all drawn: pictures_stand_for_far_trees in tests/forest_test.odin.
static const float CROWN_SUN = 0.30, CROWN_SKY = 0.5;

struct Surface {
    float3 albedo;
    float3 normal;
    float  roughness;  // as painted; its square goes into the formulas
    float  occlusion;  // share of the sky it sees
    uint   kind;
#if MODELS
    uint   model;      // of the formulas, see material_models.slang
    float  specular;   // what other things than metals mirror at right angles, times 8 %
    float4 extra;      // what the model needs beyond this
    float3 glow;       // light of its own (cd/m2)
#endif
};

bool leafy(uint kind) { return kind == LEAF || kind == CROWN; }

// Share of the sky that gets through a forest to something at a height in it, from 0 at the
// ground to 1 at the tree tops. `cover` is how closed the forest is.
float canopy_light(float cover, float height) {
    return exp(-1.05 * cover * (1 - saturate(height)));
}

// ---------------------------------------------------------------- the G-buffer

float2 octahedron(float3 n) {
    n /= abs(n.x) + abs(n.y) + abs(n.z);
    float2 fold = (1 - abs(n.yx)) * select(n.xy >= 0, float2(1), float2(-1));
    return n.z >= 0 ? n.xy : fold;
}

float3 from_octahedron(float2 p) {
    float3 n = float3(p, 1 - abs(p.x) - abs(p.y));
    float t = saturate(-n.z);
    n.xy += select(n.xy >= 0, float2(-t), float2(t));
    return normalize(n);
}

struct GBuffer {
    float4 color  : SV_Target0;  // rgb: square root of the albedo, a: occlusion
    float4 normal : SV_Target1;  // xy: normal on an octahedron, z: roughness, w: kind
};

GBuffer pack_surface(Surface s) {
    GBuffer g;
    g.color = float4(sqrt(saturate(s.albedo)), s.occlusion);
    g.normal = float4(octahedron(s.normal) * 0.5 + 0.5, s.roughness, float(s.kind) / 3);
    return g;
}

Surface unpack_surface(float4 color, float4 normal) {
    Surface s;
#if MODELS
    s.model = 0;
    s.specular = 0.5;
    s.extra = 0;
    s.glow = 0;
#endif
    s.albedo = color.rgb * color.rgb;
    s.occlusion = color.a;
    s.normal = from_octahedron(normal.xy * 2 - 1);
    s.roughness = normal.z;
    s.kind = uint(normal.w * 3 + 0.5);
    return s;
}

// ---------------------------------------------------------------- reflection

float3 reflectance(Surface s) {
#if MODELS
    return s.kind == METAL ? s.albedo : float3(0.08 * s.specular);
#else
    return s.kind == METAL ? s.albedo : float3(0.04);
#endif
}

float3 body_color(Surface s) {
    return s.kind == METAL ? float3(0) : s.albedo;
}

float3 fresnel(float3 f0, float c) {
    float k = pow(1 - saturate(c), 5);
    return f0 + (1 - f0) * k;
}

// GGX with height-correlated masking, already divided by 4 n.l n.v.
float ggx(float a, float nl, float nv, float nh) {
    float a2 = a * a, d = (nh * a2 - nh) * nh + 1;
    float v = nl * sqrt(nv * nv * (1 - a2) + a2) + nv * sqrt(nl * nl * (1 - a2) + a2);
    return a2 / (PI * d * d) * 0.5 / max(v, 1e-5);
}

// Share of light from all around that a rough surface reflects: x for f0, y added to it.
// Fit of Karis 2014 to the integral of the GGX lobe.
float2 reflected_share(float roughness, float nv) {
    float4 r = roughness * float4(-1, -0.0275, -0.572, 0.022) + float4(1, 0.0425, 1.04, -0.04);
    float a = min(r.x * r.x, exp2(-9.28 * nv)) * r.x + r.y;
    return float2(-1.04, 1.04) * a + r.zw;
}

// Light that bounces more than once between the facets of a rough surface is missing from the
// lobe, which darkens rough metals (Fdez-Aguera 2019). The share that is missing was fitted
// to the integral of the lobe; what results is 0.89 to 1.03 times what it should be.
float3 bounced_mirror(float3 f0, float roughness, float nv) {
    float a = roughness * roughness;
    return 1 + f0 * a * a / max(0.56, 0.54 * a / (saturate(nv) + 0.02));
}

// Reflected radiance per unit of light that falls on a plane facing the light.
// `size` is the angular radius of the source. All of it, both ways, adds up to less than 1.
float3 reflect_light(Surface s, float3 v, float3 l, float size) {
    float nl = dot(s.normal, l), nv = max(dot(s.normal, v), 1e-3);
    float3 f0 = reflectance(s), body = body_color(s);
    float3 h = normalize(v + l);
    float3 f = fresnel(f0, dot(v, h));
    float3 sum = 0;
    if (nl > 0) {
        float a = saturate(max(s.roughness * s.roughness, 0.002) + size * 0.5);
        // The body gets only what the surface has not mirrored, on the way in and on the way out
        // (Kelemen and Szirmay-Kalos 2001).
        float2 enter = reflected_share(s.roughness, nl), leave = reflected_share(s.roughness, nv);
        float3 inner = body / PI * (1 - f0 * enter.x - enter.y) * (1 - f0 * leave.x - leave.y);
        sum = (inner + ggx(a, nl, nv, saturate(dot(s.normal, h))) * f * bounced_mirror(f0, s.roughness, nv)) * nl;
    }
    if (s.kind == LEAF) {
        // A leaf sends about as much through as back, yellower, and rather straight on. The colour
        // is what it sends back, so one of more than about half could not be real.
        float real = 1 / max(1, 2.25 * max(body.r, max(body.g, body.b)));
        sum *= real;
        float3 across = body * float3(1.05, 1.0, 0.6) * real;
        float ahead = pow(saturate(-dot(v, l)), 4);
        sum = sum * 0.75 + across / PI * (0.55 * saturate(-nl) + 0.25 * saturate(0.5 - 0.5 * nl) + 0.9 * ahead * saturate(0.6 - 0.4 * nl));
    }
    if (s.kind == CROWN) {
        // Some light finds its way between the leaves to the far side.
        sum = sum * CROWN_SUN + body / PI * (0.05 * saturate(0.5 - 0.5 * nl));
    }
    return sum;
}

// ---------------------------------------------------------------- light of the sky

// Light on a plane from nine coefficients that already hold the cosine.
float3 sky_on_plane(StructuredBuffer<float4> h, float3 n) {
    float3 c = h[0].rgb + h[1].rgb * n.y + h[2].rgb * n.z + h[3].rgb * n.x
             + h[4].rgb * (n.x * n.y) + h[5].rgb * (n.y * n.z) + h[6].rgb * (3 * n.z * n.z - 1)
             + h[7].rgb * (n.x * n.z) + h[8].rgb * (n.x * n.x - n.y * n.y);
    return max(c, 0);
}

static const int MIRROR_LAYERS = 6;  // from smooth to rough

// The outermost texels repeat what lies across the edge, so filtering has no seam.
float2 mirror_uv(float3 d, float size) {
    return (octahedron(d) * 0.5 + 0.5) * ((size - 2) / size) + 1 / size;
}

float3 mirror_direction(float2 texel, float size) {
    float2 p = (texel + 0.5 - 1) / (size - 2) * 2 - 1;
    // Past an edge, the octahedron goes on mirrored.
    if (abs(p.x) > 1) p = float2(sign(p.x) * (2 - abs(p.x)), -p.y);
    if (abs(p.y) > 1) p = float2(-p.x, sign(p.y) * (2 - abs(p.y)));
    return from_octahedron(p);
}

float3 sky_in_mirror(Texture2DArray<float4> mirror, SamplerState s, float3 d, float roughness) {
    uint w, h, n;
    mirror.GetDimensions(w, h, n);
    float layer = saturate(roughness) * float(MIRROR_LAYERS - 1);
    float2 uv = mirror_uv(d, float(w));
    float3 a = mirror.SampleLevel(s, float3(uv, floor(layer)), 0).rgb;
    float3 b = mirror.SampleLevel(s, float3(uv, min(floor(layer) + 1, float(MIRROR_LAYERS - 1))), 0).rgb;
    float3 c = lerp(a, b, frac(layer));
    return c * c;
}

// Light that reaches a point after bouncing between nearby surfaces of the same colour is
// not lost. After Jimenez et al. 2016.
float3 bounced_occlusion(float ao, float3 albedo) {
    float3 a = 2.0404 * albedo - 0.3324, b = -4.7951 * albedo + 0.6417, c = 2.7552 * albedo + 0.6903;
    return max(ao, ((ao * a + b) * ao + c) * ao);
}

// Share of what a surface mirrors that the open cone around `open` lets through. After Jimenez et al. 2016: the overlap of
// that cone with the one that holds most of the reflection.
float seen_by_mirror(float share, float roughness, float3 open, float3 r) {
    float a = acos(sqrt(saturate(1 - share))), b = acos(clamp(exp2(-3.32193 * roughness * roughness), 0, 1));
    float between = acos(clamp(dot(open, r), -1, 1)), least = min(a, b);
    // 1 when the smaller cone lies in the larger one, 0 when they are apart. Relative to all of the reflection.
    float overlap = smoothstep(0, 1, 1 - saturate((between - abs(a - b)) / max(a + b - abs(a - b), 1e-3)));
    return saturate(overlap * (1 - cos(least)) / max(1 - cos(b), 1e-4));
}

// Radiance reflected from the sky. `plane` is its light on the surface and on the back of it,
// `mirror` what the surface mirrors.
float3 reflect_sky(Surface s, float3 v, float3 plane, float3 back, float3 mirror) {
    float nv = saturate(dot(s.normal, v));
    float2 share = reflected_share(s.roughness, nv);
    float3 f0 = reflectance(s), shiny = (f0 * share.x + share.y) * bounced_mirror(f0, s.roughness, nv);
    float3 body = body_color(s);
    if (s.kind == LEAF) plane = lerp(plane, back * float3(1.05, 1.0, 0.6), 0.45);
    if (s.kind == CROWN) plane *= CROWN_SKY;
    float hidden = saturate(pow(nv + s.occlusion, exp2(-16 * s.roughness - 1)) - 1 + s.occlusion);
    return body / PI * (1 - shiny) * plane * bounced_occlusion(s.occlusion, body) + mirror * shiny * hidden;
}

// Views of streamed pictures, from 45 on; see Debug_View in lighting.odin. `asked` and `got` are mips, `place` is a number
// for what is read, and `edge` says that the pixel lies at its border.
static const uint SHOW_PICTURES = 45;
float3 picture_view(uint show, float asked, float got, bool there, uint place, bool edge) {
    if (!there) return float3(0.8, 0.05, 0.7);
    if (show == SHOW_PICTURES) {
        float late = got - asked;
        return late < 0.5 ? float3(0.08, 0.45, 0.12) : late < 1.5 ? float3(0.75, 0.65, 0.08) : late < 2.5 ? float3(0.85, 0.3, 0.05) : float3(0.7, 0.03, 0.03);
    }
    if (show == SHOW_PICTURES + 3) {
        uint h = (place + 1) * 2654435761u;
        return edge ? float3(0.01) : 0.1 + 0.8 * float3(h >> 24, (h >> 16) & 255u, (h >> 8) & 255u) / 255;
    }
    // Red for all pixels of the picture, then a colour for each mip.
    float mip = floor((show == SHOW_PICTURES + 1 ? asked : got) + 0.5);
    return (0.5 + 0.45 * cos(mip * 0.8 + float3(0, -2.094, 2.094))) * (mip > 7 ? 0.4 : 1);
}
#if MODELS
#include "material_models.slang"
#endif
#endif
