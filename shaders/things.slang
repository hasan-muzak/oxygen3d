// Draws things that move by themselves, to the G-buffer or into a shadow map. Every vertex is put where it is now and
// where it was in the last frame, whatever moved it: the thing as a whole, its bones, a wave, or a new shape.
#include "things_common.slang"
#include "lighting_common.slang"

struct Shadow_View {
    float4x4 view_proj;  // from positions relative to the camera to the map
};

ConstantBuffer<Frame>          frame;
#if SHADOW
ConstantBuffer<Shadow_View>    view;
#endif
StructuredBuffer<Thing_Vertex> vertices;
#if MOVING
StructuredBuffer<Thing_Vertex> vertices_before;
#endif
StructuredBuffer<Bone>         bones;
StructuredBuffer<Body>         bodies;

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
#endif
};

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

#if !SHADOW
struct Target {
    GBuffer surface;
#if MOVING
    float4  moved : SV_Target2;  // see motion.slang
#endif
};

[shader("fragment")]
Target fragment_main(Varyings i) {
    Body b = bodies[i.body];
    Surface s;
    s.albedo = b.color.rgb;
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
