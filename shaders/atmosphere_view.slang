// Tables that depend on the camera and sun: rebuilt every frame, small on purpose.
#include "atmosphere_common.slang"

ConstantBuffer<Frame> frame;
Texture2D<float4>     transmittance;
Texture2D<float4>     multi;
RWTexture2D<float4>   sky;
RWTexture3D<float4>   froxels;  // rgb: light scattered towards the camera, a: transmittance
SamplerState          linear_clamp;

[shader("compute")]
[numthreads(8, 8, 1)]
void build_sky(uint3 id : SV_DispatchThreadID) {
    float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
    float r = max(bottom + 0.002, bottom + frame.up.w * 1e-3);
    float3 dir = sky_dir(float2(id.xy) / (SKY_SIZE - 1), frame.up.xyz, frame.sun_dir.xyz, r, bottom);
    float3 origin = frame.up.xyz * r;
    float2 ground = hit_sphere(origin, dir, bottom);
    float t = hit_sphere(origin, dir, top).y;
    if (ground.x <= ground.y && ground.x > 0) t = ground.x;
    Scatter s = march(transmittance, multi, linear_clamp, origin, dir, frame.sun_dir.xyz, 0, t, 32, false, bottom, top);
    sky[id.xy] = float4(s.light, 1);
}

[shader("compute")]
[numthreads(4, 4, 1)]
void build_froxels(uint3 id : SV_DispatchThreadID) {
    uint w, h, d;
    froxels.GetDimensions(w, h, d);
    float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
    float3 dir = normalize(view_ray(frame, (float2(id.xy) + 0.5) / float2(w, h)));
    float3 origin = frame.up.xyz * max(bottom + 0.002, bottom + frame.up.w * 1e-3);
    float far = frame.planet.z * 1e-3;

    // One thread walks a whole column, so each slice continues from the last.
    float3 light = 0, trans = 1;
    float previous = 0;
    for (uint z = 0; z < d; z++) {
        float a = float(z + 1) / d;
        float next = far * a * a;
        Scatter s = march(transmittance, multi, linear_clamp, origin, dir, frame.sun_dir.xyz, previous, next, 2, true, bottom, top);
        light += trans * s.light;
        trans *= s.transmittance;
        previous = next;
        froxels[uint3(id.xy, z)] = float4(light, dot(trans, 1.0 / 3.0));
    }
}
