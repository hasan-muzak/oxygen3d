#include "atmosphere_common.slang"
#include "planet.slang"

ConstantBuffer<Frame>     frame;
StructuredBuffer<Patch>   patches;
Texture2DArray<float4>    heights;
Texture2DArray<float4>    normals;
Texture2DArray<float4>    albedos;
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
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Patch q = patches[instance];
    int2 v;
    float skirt = 0;
    const uint GRID = (QUADS + 1) * (QUADS + 1);
    if (vertex < GRID) {
        v = int2(vertex % (QUADS + 1), vertex / (QUADS + 1));
    } else {
        // Skirts hang below the patch edge, counter-clockwise from the corner,
        // and cover hairline gaps between neighbouring patches.
        int side = int(vertex - GRID) / int(QUADS), along = int(vertex - GRID) % int(QUADS), q = int(QUADS);
        v = side == 0 ? int2(along, 0) : side == 1 ? int2(q, along) : side == 2 ? int2(q - along, q) : int2(0, q - along);
        skirt = 0.01;
    }
    float2 h = heights.Load(int4(v, q.info.y, 0)).xy;

    // LOD distance is measured to the bare sphere raised to the ground under the
    // camera. It does not depend on the patch, so neighbours always agree.
    float2 p = float2(v) / float(QUADS) * 2 - 1;
    float3 offset = patch_offset(q, p);
    float3 on_sphere = q.center.xyz + offset * q.angles.w;
    float3 up = normalize(q.dir.xyz + offset);
    float distance = length(on_sphere + up * (frame.ground_center.w - q.angles.w));
    float morph = saturate((distance / q.center.w - 0.85) / 0.15);

    // Slide odd vertices onto the parent's edges while the height blends.
    int2 odd = v & 1;
    int2 step = odd.x == 1 && odd.y == 1 ? int2(1, -1) : odd;
    float3 a = patch_offset(q, float2(v - step) / float(QUADS) * 2 - 1);
    float3 b = patch_offset(q, float2(v + step) / float(QUADS) * 2 - 1);
    float3 parent_offset = 0.5 * (a + b);
    float height = max(0, lerp(h.x, h.y, morph)) - skirt * q.angles.z * q.angles.w;
    float3 world = q.center.xyz + lerp(offset, parent_offset, morph) * q.angles.w + up * height;

    Varyings o;
    o.position = mul(frame.view_proj, float4(world, 1));
    o.world = world;
    o.up = up;
    o.uv = (float2(v) * float(TEXELS - 1) / float(QUADS) + 0.5) / float(TEXELS);
    o.slot = uint(q.info.y);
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
    float3 n = normalize(normals.Sample(linear_clamp, uvw).xyz * 2 - 1);
    float4 a = albedos.Sample(linear_clamp, uvw);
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
        sky_light = frame.sun_color.rgb * ms * PI * float3(0.75, 1.0, 1.45) * 1.6;
    }
#endif

    float nl = saturate(dot(n, sun));
    float ambient = 0.55 + 0.45 * dot(n, up);
    float3 color = albedo / PI * (sun_light * nl + sky_light * ambient);

    if (water > 0.01) {
        float fresnel = 0.02 + 0.98 * pow(1 - saturate(dot(up, view)), 5);
        float3 sea = sun_light * nl * ggx(up, view, sun, 0.28, 0.02) + sky_light / PI * fresnel;
        color += sea * water;
    }
    return float4(color, 1);
}
