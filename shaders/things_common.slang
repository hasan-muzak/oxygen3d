// Things that move by themselves; see engine/render/things.odin, which these match.
#ifndef OXYGEN_THINGS
#define OXYGEN_THINGS
#include "common.slang"

struct Thing_Vertex {
    float x, y, z;
    uint  normal;   // on an octahedron, two 16-bit numbers
    uint  joints;   // four 8-bit numbers of joints
    uint  weights;  // how much each of them counts, 8 bits
    float2 uv;
};

struct Bone {
    float4 rows[3];
};

struct Body {
    float4 now[3];     // from the model to the world, relative to the camera
    float4 before[3];  // the same in the last frame, relative to where the camera was then
    float4 color;      // rgb: albedo, a: roughness
    float4 wave;       // xyz: radians per metre along it, w: where it is now
    float4 push;       // xyz: how far it moves a point (m), w: where the wave was
    uint4  info;       // x: first bone, y: that of the last frame, z: 1 with bones, w: kind of surface, plus 256 when there was no last frame, plus 512 times a number from 0 to 127 that stays with the body, plus 65536 times the first register of its material
    float4 own;        // numbers of this body alone, for its material
    float4 foot;       // xyz: up from the ground it stands in, w: that times a place on the ground, relative to the camera
    float4 soil;       // rgb: colour of that ground, w: height up to which it is seen on the body (m), 0 for none
};

float3 turn_by(float4 rows[3], float4 p) { return float3(dot(rows[0], p), dot(rows[1], p), dot(rows[2], p)); }

// Which body an instance is, where a point of the body is now and was in the last frame, and which way a direction of it
// points. Shaders get all of these from here.
uint   body_index(uint instance) { return instance; }
float3 body_now(Body b, float3 p) { return turn_by(b.now, float4(p, 1)); }
float3 body_before(Body b, float3 p) { return turn_by(b.before, float4(p, 1)); }
float3 body_turn(Body b, float3 d) { return turn_by(b.now, float4(d, 0)); }
float  body_size(Body b) { return length(b.now[0].xyz); }  // things grow the same in all directions; members of a crowd need not

float3 octahedral(uint packed) {
    float2 f = float2(int2(int(packed << 16) >> 16, int(packed) >> 16)) / 32767;
    float3 n = float3(f, 1 - abs(f.x) - abs(f.y));
    float  t = saturate(-n.z);
    n.xy += select(n.xy >= 0, float2(-t), float2(t));
    return normalize(n);
}

// Bends a vertex by its bones and the wave that runs through the model.
float3 shape(Body b, StructuredBuffer<Bone> bones, Thing_Vertex v, float3 at, bool now, inout float3 normal) {
    float3 p = at;
    if (b.info.z > 0) {
        float3 sum = 0, bent = 0;
        uint   first = now ? b.info.x : b.info.y;
        for (uint i = 0; i < 4; i++) {
            float w = float(v.weights >> (i * 8) & 255u) / 255;
            if (w <= 0) continue;
            Bone k = bones[first + (v.joints >> (i * 8) & 255u)];
            sum += w * turn_by(k.rows, float4(p, 1));
            bent += w * turn_by(k.rows, float4(normal, 0));
        }
        p = sum;
        normal = bent;
    }
    float3 push = b.push.xyz;
    if (any(push != 0)) {
        float a = dot(b.wave.xyz, p) - (now ? b.wave.w : b.push.w), c = cos(a);
        normal = normal * (1 + dot(push, b.wave.xyz) * c) - b.wave.xyz * (c * dot(push, normal));
        p += push * sin(a);
    }
    return p;
}
#endif
