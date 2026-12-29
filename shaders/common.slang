// Shared by every shader. Frame must match Frame_Constants in engine/render/frame.odin.
#ifndef OXYGEN_COMMON
#define OXYGEN_COMMON

static const float PI = 3.14159265358979;

// Nothing is lit: every surface shows its own colour, this bright beside the sky.
static const float SURFACE_BRIGHTNESS = 1 / PI;

struct Frame {
    float4x4 view_proj;     // camera-relative world to clip, reversed infinite Z
    float4   ray_x;         // world ray = ray_z + ndc.x * ray_x + ndc.y * ray_y
    float4   ray_y;
    float4   ray_z;
    float4   up;            // xyz: planet up at the camera, w: camera height above zero (m)
    float4   sun_dir;       // xyz: towards the sun, w: cos of the angular radius
    float4   sun_color;     // rgb: irradiance outside the atmosphere, w: exposure
    float4   planet;        // x: radius (m), y: atmosphere top height (m), z: froxel far (m), w: near plane (m)
    float4   ground_center; // xyz: planet center relative to the camera (m), w: LOD reference radius (m)
    uint4    size;          // xy: render size, z: noise step, w: frame number
    float4x4 previous_view_proj; // last frame's view_proj without jitter
    float4   camera_step;   // xyz: camera movement since the last frame (m)
    float4   jitter;        // xy: shift of this frame in clip space
};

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
