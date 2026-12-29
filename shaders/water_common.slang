// Shared by the wave simulation and the water surface.
#ifndef OXYGEN_WATER
#define OXYGEN_WATER

static const int WAVE_SIZE = 256;    // samples along a wave texture
static const int WAVE_CASCADES = 3;  // large, middle and small waves

// Must match Water_Constants in engine/render/water.odin.
struct Water {
    float4 east;     // xyz: the first axis of the wave textures, w: seconds, starting over every hour
    float4 north;    // xyz: the second one, w: seconds since the last frame
    float4 offset[WAVE_CASCADES]; // xy: the camera's place in the texture (m), z: size of the texture (m), w: height of its waves (m)
    float4 pattern;  // xy: the camera's place in patterns that repeat every PATTERN metres, z: number of falls near by, w: seconds since the last step of the current
};

static const float PATTERN = 256;

// See current.slang. As wide as the patterns, so both share their place.
static const float CURRENT_SIZE = 512;   // texels
static const float CURRENT_CELL = PATTERN / CURRENT_SIZE;
static const float RUN          = 7;     // m/s where the map says 1

struct Fall {
    float4 edge;  // xyz: middle of the edge relative to the camera (m), w: width (m)
    float4 way;   // xyz: the horizontal way it falls, w: height (m)
    float4 up;    // xyz, w: something that differs between falls
};

static const float GRAVITY  = 9.81;
static const float FASTEST  = 17;   // m/s, where the air holds falling water back
static const float THROW    = 3.0;  // m/s that the river has at the edge

// Falling water after `t` seconds: how far out and how far down.
float2 fallen(float t, float push) {
    float x = GRAVITY * t / FASTEST;
    return float2(push * (1 - exp(-0.45 * t)) / 0.45, FASTEST * FASTEST / GRAVITY * (x + log(0.5 + 0.5 * exp(-2 * x))));
}

float fall_time(float height) {
    float e = exp(height * GRAVITY / (FASTEST * FASTEST));
    return FASTEST / GRAVITY * log(e + sqrt(e * e - 1));
}

// Waves of a fast river stand still above the rocks that raise them, and rise
// and sink there. `rapids` holds their height and slopes. x: height, yz: its
// slopes, for waves of about 1 m; `p` in metres of the pattern.
float3 standing_waves(Texture2D<float4> rapids, SamplerState tiling, float2 p, float2 run, float time, float lod) {
    float2 across = float2(-run.y, run.x) / max(length(run), 0.01) * 1.7;
    float  turn = time * 0.9;
    float3 sum = 0;
    // They lie across the current.
    for (int k = -1; k <= 1; k++) {
        float2 uv = (p + across * float(k)) / 64;
        sum += cos(turn) * rapids.SampleLevel(tiling, uv, lod).xyz + sin(turn) * rapids.SampleLevel(tiling, uv.yx + 0.37, lod).xzy;
    }
    return sum * float3(0.48, 0.48 / 64, 0.48 / 64);
}

float standing_height(float depth, float rough, float speed) {
    return min(0.55, depth * 0.3) * smoothstep(0.12, 0.8, rough) * lerp(0.35, 1, smoothstep(1.2, 4, speed));
}

#endif
