// Draws things that move by themselves, to the G-buffer or into a shadow map. Every vertex is put where it is now and
// where it was in the last frame, whatever moved it: the thing as a whole, its bones, a wave, or a new shape.
#include "things_common.slang"
#include "lighting_common.slang"
#if CROWD
#include "crowd_common.slang"
#endif

struct Shadow_View {
    float4x4 view_proj;  // from positions relative to the camera to the map
};

ConstantBuffer<Frame>          frame;
#if SHADOW
ConstantBuffer<Shadow_View>    view;
#endif
StructuredBuffer<Thing_Vertex> vertices;
#if CROWD
// Places that stay on the GPU; see crowd_common.slang. They are stiff.
ConstantBuffer<Crowd_Eye>      eye;
StructuredBuffer<Chunk>        chunks;
StructuredBuffer<Placed>       placed;
StructuredBuffer<Placed>       before;
StructuredBuffer<Paint>        paints;
StructuredBuffer<uint>         state;
StructuredBuffer<uint2>        list;
StructuredBuffer<Lot>          lot;

// What a fragment needs to know about the thing it belongs to.
Body body_of(uint place) {
    Paint  p = paints[place];
    Body   b = {};
    b.color = float4(f16tof32(p.color.x), f16tof32(p.color.x >> 16), f16tof32(p.color.y), f16tof32(p.color.y >> 16));
    b.info.w = p.info;
    b.own = p.own;
    return b;
}
#else
#if MOVING
StructuredBuffer<Thing_Vertex> vertices_before;
#endif
StructuredBuffer<Bone>         bones;
StructuredBuffer<Body>         bodies;

Body body_of(uint place) { return bodies[place]; }
#endif

struct Varyings {
    float4 position : SV_Position;
#if SIDE
    float  clip     : SV_ClipDistance;
#endif
#if !SHADOW
    float3 world    : TEXCOORD0;
    float3 normal   : TEXCOORD1;
    nointerpolation uint body : TEXCOORD2;
#if MOVING
    float4 was      : TEXCOORD3;  // on the screen, in the last frame
#endif
#if FADE
    nointerpolation uint fade : TEXCOORD7;
#endif
#endif
};

#if CROWD
[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    uint2  chosen = list[state[OFFSETS + lot[0].lot] + instance];
    Placed p = placed[chosen.x];
    int3   cell = chunks[chosen.x / CHUNK].cell;
    Thing_Vertex v = vertices[vertex];
    float4 turn = placed_turn(p.turn);
    float3 stretch = placed_stretch(p), at = float3(v.x, v.y, v.z);
    float3 world = from_cell(cell, p.at + turned(turn, at * stretch), eye.cell, eye.spot);
    Varyings o;
#if SHADOW
    o.position = mul(view.view_proj, float4(world, 1));
#else
    o.position = mul(frame.view_proj, float4(world, 1));
#if SIDE
    o.clip = dot(frame.clip.xyz, world) + frame.clip.w;
#endif
    o.world = world;
    o.normal = turned(turn, octahedral(v.normal) / stretch);
    o.body = chosen.x;
#if FADE
    o.fade = chosen.y;
#endif
#if MOVING
    if (eye.spot.w > 0) {
        Placed q = before[chosen.x];
        // One that was not there before has kind 0; the fragments ask for that.
        o.was = (q.kind & 4095u) == 0 ? float4(0) : mul(frame.previous_view_proj, float4(from_cell(cell, q.at + turned(placed_turn(q.turn), at * placed_stretch(q)), eye.cell_before, eye.spot_before), 1));
    } else o.was = mul(frame.previous_view_proj, float4(world + frame.camera_step.xyz, 1));
#endif
#endif
    return o;
}
#else

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Body b = bodies[instance];
    Thing_Vertex v = vertices[vertex];
    float3 n = octahedral(v.normal);
    float3 world = turn_by(b.now, float4(shape(b, bones, v, float3(v.x, v.y, v.z), true, n), 1));
    Varyings o;
#if SHADOW
    o.position = mul(view.view_proj, float4(world, 1));
#else
    o.position = mul(frame.view_proj, float4(world, 1));
#if SIDE
    o.clip = dot(frame.clip.xyz, world) + frame.clip.w;
#endif
    o.world = world;
    o.normal = turn_by(b.now, float4(n, 0));  // things grow the same in all directions, so this is enough
    o.body = instance;
#if MOVING
    Thing_Vertex w = vertices_before[vertex];
    float3 unused = n;
    o.was = mul(frame.previous_view_proj, float4(turn_by(b.before, float4(shape(b, bones, w, float3(w.x, w.y, w.z), false, unused), 1)), 1));
#endif
#endif
    return o;
}
#endif

#if !SHADOW
struct Target {
    GBuffer surface;
#if MOVING
    float4  moved : SV_Target2;  // see motion.slang
#endif
};

[shader("fragment")]
Target fragment_main(Varyings i) {
#if FADE
    // Two levels of detail that change over cover each other's holes.
    float noise = pixel_noise(i.position.xy, frame.size.z);
    if ((i.fade & 256u) != 0) noise = 1 - noise;
    if (float(i.fade & 255u) / 255 <= noise) discard;
#endif
    Body b = body_of(i.body);
    Surface s;
    s.albedo = b.color.rgb;
#if CROWD
    if (frame.debug.x == 31) {  // Crowd_Levels
        s.albedo = 0.5 + 0.5 * cos(float(lot[0].more & 255u) * 0.9 + float3(0, -2.094, 2.094));
#if FADE
        s.albedo *= 0.4;
#endif
    } else if (frame.debug.x == 32) {  // Crowd_Chunks
        uint h = (i.body / CHUNK) * 2654435761u;
        s.albedo = float3(h >> 24, (h >> 16) & 255u, (h >> 8) & 255u) / 255;
    }
#endif
    s.roughness = b.color.a;
    s.occlusion = 1;
    s.kind = b.info.w & 255u;
    // Both sides are drawn; the normal is for the one that is seen.
    float3 facing = cross(ddx(i.world), ddy(i.world)), n = normalize(i.normal);
    if (dot(facing, i.world - frame.eye.xyz) > 0) facing = -facing;
    s.normal = dot(n, facing) < 0 ? -n : n;
    Target o;
    o.surface = pack_surface(s);
#if MOVING
    bool fresh = (b.info.w & 256u) != 0 || i.was.w < frame.view.y;
    // Where the same spot would have been without its own movement; the motion pass adds that of the camera.
    float4 still = mul(frame.previous_view_proj, float4(i.world + frame.camera_step.xyz, 1));
    float2 step = fresh || still.w < frame.view.y ? float2(0) : (i.was.xy / i.was.w - still.xy / still.w) * float2(0.5, -0.5);
    o.moved = float4(step, fresh ? 0 : min(i.was.w, 60000), fresh ? 1 : 0);
#endif
    return o;
}
#endif
