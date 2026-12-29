// The weather around the camera. Everything that depends on it reads the same map.
#ifndef OXYGEN_WEATHER
#define OXYGEN_WEATHER
#include "common.slang"

static const int LIGHT_LEVELS = 3;

// Must match Weather_Constants in engine/render/weather.odin.
struct Weather {
    float4 east;     // xyz: axis of the plane that the map lies on, w: camera along it from the middle of the map (m)
    float4 north;
    float4 up;       // w: from the middle of the map to its edge (m)
    float4 center;   // xy: middle of the map on the plane (m), z: camera along `up` above the planet's radius (m), w: that radius
    float4 layer;    // of the clouds, x: bottom, y: top, z: usual thickness (m), w: scattering (1/m)
    float4 high;     // of the ice clouds, x: bottom, y: thickness (m), z: scattering (1/m)
    float4 shape;    // tiling noise, xyz: place of the camera, w: tiles per metre
    float4 wide;     // the shape again, turned and larger
    float4 detail;
    float4 large;
    float4 streaks;
    float4 along;    // xyz: direction of the streaks of the ice clouds, w: seconds
    float4 levels[LIGHT_LEVELS]; // light in the clouds, xy: place of the camera, z: 1 / width, w: width (m)
    float4 drift;    // xyz: movement of the clouds since the last frame (m), w: 1 when nothing of it can be used
    float4 mist;     // noise of mist, xyz: place of the camera, w: tiles per metre
    float4 ground;   // noise that lies still on the ground
    float4 fog;      // x: 1 when there is any, y: reach of its volume (m), z: slices, w: what the last picture is, 0: none, 1: plain, 2: compressed
    float4 flash;    // of lightning, xyz: place (m), w: power, 0 for none
    float4 steps;    // x: steps of a ray, y: samples towards the sun, z: one of z * z pixels per frame, w: slices of the light
};

// Layers of the map.
static const int SKY = 0;     // cover, kind, cover of ice clouds, rain (mm/h)
static const int GROUND = 1;  // fog, dust, wetness, storm
static const int SNOW = 2;    // metres, at heights of 0, 1, 2 and 4 km
static const int AIR = 3;     // wind to the east and north (m/s), temperature at sea level, humidity

float2 on_plane(Weather w, float3 p) {
    return float2(dot(w.east.xyz, p), dot(w.north.xyz, p));
}

// `p` is relative to the camera, as everywhere.
float2 map_uv(Weather w, float3 p) {
    return (on_plane(w, p) + float2(w.east.w, w.north.w)) / (2 * w.up.w) + 0.5;
}

float4 weather_at(Weather w, Texture2DArray<float4> map, SamplerState linear_clamp, float3 p, int layer) {
    return map.SampleLevel(linear_clamp, float3(map_uv(w, p), layer), 0);
}

// Light of a stroke of lightning on something that faces it, for a sun of 1 lux.
float3 flash_at(Weather w, float3 p) {
    if (w.flash.w <= 0) return 0;
    float3 to = w.flash.xyz - p;
    return float3(0.75, 0.88, 1.25) * w.flash.w / (4 * PI * max(dot(to, to), 2.5e5));
}

// Height above sea level.
float height_of(Weather w, Frame f, float3 p) {
    float R = w.center.w, h = f.view.x;
    float q = h * (2 * R + h) + 2 * (R + h) * dot(p, f.up.xyz) + dot(p, p);
    return q / (R + sqrt(max(R * R + q, 0)));
}

// The point at a height over a place on the plane, given relative to the camera.
float3 over_plane(Weather w, float2 at, float h) {
    float2 q = at + w.center.xy + float2(w.east.w, w.north.w);
    float R = w.center.w + h, r2 = dot(q, q);
    float drop = r2 / (R + sqrt(max(R * R - r2, 0)));
    return w.east.xyz * at.x + w.north.xyz * at.y + w.up.xyz * (h - drop - w.center.z);
}
#endif
