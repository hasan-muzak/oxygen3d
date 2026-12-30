// The last step's constants, and what depends on where a pixel is on the lens.
#ifndef OXYGEN_POST
#define OXYGEN_POST

// Must match Post_Constants in engine/render/develop.odin.
struct Post {
    float4 glare;    // x: share of the light, y: 1 when the picture is compressed, z: flare, w: width over height
    float4 local;    // x: open shadows, y: hold lights, z: local contrast, w: 1 when any is used
    float4 lens;     // x: sharpen, y: fringe (share of the width), z: distortion, w: seconds
    float4 vignette; // x: amount, y: where it begins, z: how round, w: grain
    float4 more;     // xy: middle of the vignette, z: size of the grain (pixels), w: its colour
    float4 sun;      // xy: place of the sun in the picture, z: 1 when it can be in it
};

// What lens.slang measures and smooths, for the next passes.
struct Lens {
    float4 sun;    // rgb: exposed light of what is seen of the sun
    float  focus;  // distance that is sharp (m)
    float  wanted; // distance it moves to
    float  started;
    float  unused;
};

// Where the light of a pixel comes from. Nothing outside the picture is ever needed, so there is no border to draw.
float2 bend(float2 uv, float amount, float aspect) {
    if (amount == 0) return uv;
    float2 p = (uv - 0.5) * float2(aspect, 1);
    // Barrel keeps the corners in place, pincushion the middle of the long sides.
    float  edge = amount > 0 ? 0.25 * (aspect * aspect + 1) : 0.25;
    return (uv - 0.5) * (1 + amount * dot(p, p) / edge) / (1 + amount) + 0.5;
}

// Brightness of an area, in stops from middle grey, against the brightness it should have.
float local_gain(Post p, Texture3D<float2> areas, SamplerState linear_clamp, float2 uv, float3 color) {
    uint w, h, d;
    areas.GetDimensions(w, h, d);
    float l = log2(max(dot(color, float3(0.2126, 0.7152, 0.0722)), 1e-6) / 0.18);
    float2 a = areas.SampleLevel(linear_clamp, float3(uv, (saturate((l + 12) / 20) * float(d - 1) + 0.5) / float(d)), 0);
    if (a.y < 1e-4) return 1;
    float area = a.x / a.y, detail = l - area;
    float to = area > 0 ? area * (1 - 0.6 * p.local.y) : area * (1 - 0.6 * p.local.x);
    return exp2(to + detail * (1 + p.local.z) - l);
}
#endif
