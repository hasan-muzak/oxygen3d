// Shared by every shader. Frame must match Frame_Constants in engine/render/renderer.odin.
#ifndef OXYGEN_COMMON
#define OXYGEN_COMMON

static const float PI = 3.14159265358979;
static const float3 LUMA = float3(0.2126, 0.7152, 0.0722);

struct Frame {
    float4x4 view_proj;     // camera-relative world to clip, reversed infinite Z
    float4   ray_x;         // world ray = ray_z + ndc.x * ray_x + ndc.y * ray_y
    float4   ray_y;
    float4   ray_z;
    float4   view;          // x: camera height above the bare sphere (m), y: near plane (m), z: LOD reference radius (m), w: metres across a pixel at 1 m
    uint4    size;          // xy: render size, z: noise step, w: frame number
    float4x4 previous_view_proj; // last frame's view_proj without jitter
    float4   camera_step;   // xyz: camera movement since the last frame (m)
    float4   jitter;        // xy: shift of this frame in clip space, z: levels by which textures are read finer than the pixels ask for, w: the same as a factor of gradients
    float4   up;            // xyz: away from the planet's centre at the camera
    float4   sun;           // xyz: towards the sun, w: its angular radius
    float4   sun_color;     // rgb: illuminance above the air (lux), w: 1 / its solid angle
    float4   air;           // x: reach of the air volume (m), y: 1 to march every pixel, z: steps of that
    uint4    debug;         // x: Debug_View, y: layer or cascade to show, z: 1 to leave out tone mapping, w: steps of a reflected ray
    float4   wind;          // xyz: near the ground (m/s), w: seconds, starting again every hour
    float4   place;         // xyz: camera in tiles of 512 m that lie still in the world
    float4   wind_before;   // `wind` of the last frame
    float4   eye;           // xyz: where the rays of this picture begin, relative to the camera; not 0 for mirrors and probes
    float4   clip;          // for those: only where dot(xyz, p) + w > 0 is anything drawn
    float4   gusts;         // xyz: how far they have come with the wind, in tiles of 512 m; see wind.slang
    float4   gusts_before;  // `gusts` of the last frame
};

// What the exposure pass leaves behind. Colours in the scene are luminance times `now`.
struct Exposure {
    float now;      // 1 / (cd/m2)
    float before;   // the one of the last frame
    float ev;       // at ISO 100
    float metered;  // luminance it saw (cd/m2)
};

// How a picture is stored between passes. The temporal filter compresses it, so that one bright pixel cannot
// outweigh its neighbours; whatever adds up light has to open it first.
float3 compress(float3 c) { return c / (1 + max(c.r, max(c.g, c.b))); }

float3 expand(float3 c) { return c / max(1 - max(c.r, max(c.g, c.b)), 1.0 / 4000); }

float3 view_ray(Frame f, float2 uv) {
    float2 ndc = float2(uv.x * 2 - 1, 1 - uv.y * 2);
    return f.ray_z.xyz + ndc.x * f.ray_x.xyz + ndc.y * f.ray_y.xyz;
}

// Interleaved gradient noise in [0, 1), shifted every step for temporal filtering.
float pixel_noise(float2 pixel, uint step) {
    pixel += 5.588238 * float(step % 64);
    return frac(52.9829189 * frac(dot(pixel, float2(0.06711056, 0.00583715))));
}

// Vertex shader output for a triangle that covers the screen.
struct Screen {
    float4 position : SV_Position;
    float2 uv       : TEXCOORD0;
};

Screen screen_triangle(uint id) {
    Screen o;
    o.uv = float2((id << 1) & 2, id & 2);
    o.position = float4(o.uv.x * 2 - 1, 1 - o.uv.y * 2, 0, 1);
    return o;
}

#endif
