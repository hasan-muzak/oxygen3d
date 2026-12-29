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
    float4 pattern;  // xy: the camera's place in patterns that repeat every PATTERN metres
};

static const float PATTERN = 256;

#endif
