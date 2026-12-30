// Reflections that the picture does not hold: flat mirrors, seen by a second camera behind them, and probes, pictures
// of everything around a place. See engine/render/reflections.odin. All light is for a sun of 1 lux.
#ifndef OXYGEN_REFLECTIONS
#define OXYGEN_REFLECTIONS
#include "lighting_common.slang"

static const int MAX_PLANAR = 2, MAX_PROBES = 32;

// These match engine/render/reflections.odin. Places are relative to the camera.
struct Planar_View {
    float4x4 view_proj;  // from places relative to `eye`
    float4   eye;        // xyz: the camera behind the mirror, w: pixels of its picture per radian
    float4   plane;      // xyz: normal, w: so that dot(normal, p) + w is the height above the mirror (m)
    float4   right, up;  // w: half the size (m), or 0 without an end
    float4   middle;     // w: how far a surface may lie from the plane and still mirror this (m)
};

struct Probe_View {
    float4 x, y, z;      // axes; w: half the size of the box along them (m), for a ball its radius
    float4 middle;       // w: distance over which it fades at the edge (m)
    float4 eye;          // where the picture was taken; w: slot
    float4 info;         // x: 1 for a ball, y: strength
};

struct Reflections {
    int4        count;   // x: mirrors, y: probes
    Planar_View planar[MAX_PLANAR];
    Probe_View  probes[MAX_PROBES];
};

// What was found along a mirrored ray. Whatever knows best takes its part first, and nothing counts twice.
struct Found {
    float3 light;
    float  sky;    // share of the reflection that shows the open sky
    float  left;   // share that nothing knows about yet
};

float planar_share(Planar_View v, float3 world, float distance, float3 n) {
    float high = dot(v.plane.xyz, world) + v.plane.w;
    if (abs(high) > v.middle.w + distance * 0.002) return 0;
    float3 q = world - v.middle.xyz;
    if (v.right.w > 0 && (abs(dot(q, v.right.xyz)) > v.right.w + 0.02 || abs(dot(q, v.up.xyz)) > v.up.w + 0.02)) return 0;
    return smoothstep(0.80, 0.94, dot(n, v.plane.xyz));
}

// `most` is the part that may be taken.
void look_planar(Reflections k, Texture2DArray<float4> colors, Texture2DArray<float> far, SamplerState s, float3 world, float distance,
                 float3 n, float3 r, float roughness, float pixel, float most, inout Found o) {
    for (int i = 0; i < k.count.x && most > 0; i++) {
        Planar_View v = k.planar[i];
        float share = planar_share(v, world, distance, n) * most;
        if (share <= 0) continue;
        float3 p = world - v.eye.xyz;
        float4 c = mul(v.view_proj, float4(p, 1));
        if (c.w <= 0) continue;
        float2 uv = c.xy / c.w * float2(0.5, -0.5) + 0.5;
        uint w, h, layers, levels;
        colors.GetDimensions(0, w, h, layers, levels);
        // How far away the thing in the mirror is, so that waves shift it by the right amount.
        float beyond = max(far.SampleLevel(s, float3(uv, i), 0) - length(p), 0);
        c = mul(v.view_proj, float4(p + r * beyond, 1));
        if (c.w <= 0) continue;
        uv = c.xy / c.w * float2(0.5, -0.5) + 0.5;
        float2 edge = saturate((0.5 - abs(uv - 0.5)) * 60);
        share *= edge.x * edge.y;
        float blur = max(2 * roughness * roughness * beyond / (beyond + length(p)), pixel) * v.eye.w;
        float4 seen = colors.SampleLevel(s, float3(uv, i), clamp(log2(max(blur, 1)), 0, float(levels) - 1));
        o.light += seen.rgb * share;
        o.sky += (1 - seen.a) * share;
        o.left -= share;
        most -= share;
    }
}

// Share of a probe at a place: 1 inside, falling to 0 at its edge.
float probe_share(Probe_View v, float3 world) {
    float3 q = world - v.middle.xyz;
    q = float3(dot(q, v.x.xyz), dot(q, v.y.xyz), dot(q, v.z.xyz));
    float3 inside = float3(v.x.w, v.y.w, v.z.w) - abs(q);
    float  deep = v.info.x > 0 ? v.x.w - length(q) : min(inside.x, min(inside.y, inside.z));
    return saturate(deep / max(v.middle.w, 1e-3)) * v.info.y;
}

// The direction from where the picture was taken to what the ray meets on the walls of the volume.
float3 probe_direction(Probe_View v, float3 world, float3 r) {
    float3 q = world - v.middle.xyz;
    float  t;
    if (v.info.x > 0) {
        float b = dot(q, r);
        t = -b + sqrt(max(b * b - dot(q, q) + v.x.w * v.x.w, 0));
    } else {
        float3 a = float3(dot(q, v.x.xyz), dot(q, v.y.xyz), dot(q, v.z.xyz)), d = float3(dot(r, v.x.xyz), dot(r, v.y.xyz), dot(r, v.z.xyz));
        float3 to = (select(d >= 0, float3(1), float3(-1)) * float3(v.x.w, v.y.w, v.z.w) - a) / select(abs(d) > 1e-6, d, float3(1e-6));
        t = max(min(to.x, min(to.y, to.z)), 0);
    }
    return normalize(world + r * t - v.eye.xyz);
}

float4 probe_light(Texture2DArray<float4> light, SamplerState s, int slot, float3 d, float roughness) {
    uint w, h, n;
    light.GetDimensions(w, h, n);
    float  layer = saturate(roughness) * float(MIRROR_LAYERS - 1), low = floor(layer);
    float2 uv = mirror_uv(d, float(w));
    float  first = float(slot * MIRROR_LAYERS);
    return lerp(light.SampleLevel(s, float3(uv, first + low), 0), light.SampleLevel(s, float3(uv, first + min(low + 1, float(MIRROR_LAYERS - 1))), 0), layer - low);
}

// They come sorted: the more important first, then the smaller.
void look_probes(Reflections k, Texture2DArray<float4> light, SamplerState s, float3 world, float3 r, float roughness, float open, inout Found o) {
    for (int i = 0; i < k.count.y && o.left > 0.01; i++) {
        Probe_View v = k.probes[i];
        float share = probe_share(v, world) * o.left;
        if (share <= 0) continue;
        float4 seen = probe_light(light, s, int(v.eye.w), probe_direction(v, world, r), roughness);
        o.light += seen.rgb * (share * open);
        o.sky += (1 - seen.a) * share * open;
        o.left -= share;
    }
}
#endif
