#include "atmosphere_common.slang"
#include "terrain_vertex.slang"
#if SHADOWS
#include "shadow_common.slang"
#endif

ConstantBuffer<Frame>     frame;
StructuredBuffer<Patch>   patches;
#if SHADOWS
ConstantBuffer<Shadows>   shadows;
#endif
Texture2DArray<float4>    heights;
Texture2DArray<float4>    normals;
Texture2DArray<float4>    albedos;
#if SHADOWS
Texture2DArray<float>     shadow_map;
Texture2DArray<float2>    shadow_range;
#endif
SamplerState              linear_clamp;
#if ATMOSPHERE
Texture2D<float4>         transmittance;
Texture2D<float4>         multi;
#endif

struct Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;  // relative to the camera
    float3 up       : TEXCOORD1;
    float2 uv       : TEXCOORD2;
    nointerpolation uint slot : TEXCOORD3;
    nointerpolation int  parent : TEXCOORD4;
    float  morph    : TEXCOORD5;
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Patch q = patches[instance];
    Ground g = ground_vertex(frame, q, heights, vertex);
    Varyings o;
    o.position = mul(frame.view_proj, float4(g.world, 1));
    o.world = g.world;
    o.up = g.up;
    o.uv = (float2(g.grid) * float(TEXELS - 1) / float(QUADS) + 0.5) / float(TEXELS);
    o.slot = uint(q.info.y);
    o.parent = q.info.w;
    o.morph = g.morph;
    return o;
}

float ggx(float3 n, float3 v, float3 l, float roughness, float f0) {
    float3 h = normalize(v + l);
    float a = roughness * roughness, a2 = a * a;
    float nh = saturate(dot(n, h)), nl = saturate(dot(n, l)), nv = max(1e-3, dot(n, v));
    float d = a2 / (PI * pow(nh * nh * (a2 - 1) + 1, 2));
    float vis = 0.5 / max(1e-4, nl * sqrt(nv * nv * (1 - a2) + a2) + nv * sqrt(nl * nl * (1 - a2) + a2));
    float f = f0 + (1 - f0) * pow(1 - saturate(dot(v, h)), 5);
    return d * vis * f;
}

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    float3 uvw = float3(i.uv, i.slot);
    float3 packed = normals.Sample(linear_clamp, uvw).xyz;
    float4 a = albedos.Sample(linear_clamp, uvw);
    if (i.morph > 0 && i.parent >= 0) {
        // Fade to the parent's surface, or tiles of different detail meet in a line.
        float2 along = (i.uv * TEXELS - 0.5) / (TEXELS - 1);
        along = 0.5 * (along + float2(i.parent & 1, (i.parent >> 1) & 1));
        float3 above = float3((along * (TEXELS - 1) + 0.5) / TEXELS, i.parent >> 2);
        packed = lerp(packed, normals.SampleLevel(linear_clamp, above, 0).xyz, i.morph);
        a = lerp(a, albedos.SampleLevel(linear_clamp, above, 0), i.morph);
    }
    float3 n = normalize(packed * 2 - 1);
    float3 albedo = a.rgb * a.rgb;
    float water = a.a;
    float3 up = normalize(i.up);
    float3 view = -normalize(i.world);
    float3 sun = frame.sun_dir.xyz;

    float3 sun_light = frame.sun_color.rgb, sky_light = frame.sun_color.rgb * 0.05;
#if ATMOSPHERE
    {
        float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
        float3 p = up * (bottom + 0.01 + max(0, length(i.world - frame.ground_center.xyz) * 1e-3 - bottom));
        sun_light *= sun_transmittance(transmittance, linear_clamp, p, sun, bottom, top);
        // Rough sky irradiance until real global illumination arrives.
        float3 ms = multi_scatter(multi, linear_clamp, p, sun, bottom, top);
        sky_light = frame.sun_color.rgb * ms * PI * float3(1.0, 1.0, 1.05) * 2.6;
    }
#endif

    float nl = saturate(dot(n, sun));
#if SHADOWS
    if (nl > 0 && any(sun_light > 0)) {
        // Offsets follow the real triangles, not the finer normal map.
        float3 flat = normalize(cross(ddx(i.world), ddy(i.world)));
        if (dot(flat, up) < 0) flat = -flat;
        float noise = pixel_noise(i.position.xy, frame.size.z);
        sun_light *= sun_shadow(shadow_map, shadow_range, shadows, i.world, flat, sun, noise);
    }
#endif
    float ambient = 0.55 + 0.45 * dot(n, up);
    float3 color = albedo / PI * (sun_light * nl + sky_light * ambient);

    if (water > 0.01) {
        float fresnel = 0.02 + 0.98 * pow(1 - saturate(dot(up, view)), 5);
        float3 sea = sun_light * nl * ggx(up, view, sun, 0.28, 0.02) + sky_light / PI * fresnel;
        color += sea * water;
    }
    return float4(color, 1);
}
