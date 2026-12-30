// Draws things that move by themselves, to the G-buffer or into a shadow map. Every vertex is put where it is now and
// where it was in the last frame, whatever moved it: the thing as a whole, its bones, a wave, or a new shape.
//
// With MATERIAL, the code that engine/material makes stands around this file and says what the surface is. It defines
//   MASKED   material_opacity: parts are not there      BENDS    material_offset: its points move by themselves
//   MODEL    see material_models.slang                  THIN     without thickness
//   SPECIAL  writes two more targets
//   PREVIEW  lit in one go, for the editor              GLASS    over the finished light
//   DECAL    a box that changes what is in the G-buffer inside it
//   WISH     draws nothing, only notes which pages of pictures it would read
#ifndef WHOLE_PICTURES
#define WHOLE_PICTURES 0  // pictures lie in memory with all their pixels, instead of in pages
#endif
#ifndef MATERIAL
#define MATERIAL 0
#define MODEL 0
#define THIN 0
#define MASKED 0
#define BENDS 0
#define SPECIAL 0
#define PREVIEW 0
#define GLASS 0
#define DECAL 0
#define WISH 0
#endif
#if PREVIEW || SPECIAL || GLASS
#define MODELS 1
#endif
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
#if !DECAL
StructuredBuffer<Thing_Vertex> vertices;
#endif
#if CROWD
// Places that stay on the GPU; see crowd_common.slang. They are stiff.
ConstantBuffer<Crowd_Eye>      eye;
StructuredBuffer<Chunk>        chunks;
StructuredBuffer<Placed>       placed;
StructuredBuffer<Placed>       before;
StructuredBuffer<Paint>        paints;
StructuredBuffer<uint>         state;
StructuredBuffer<uint2>        list;
#else
#if MOVING
StructuredBuffer<Thing_Vertex> vertices_before;
#endif
#if !DECAL
StructuredBuffer<Bone>         bones;
#endif
StructuredBuffer<Body>         bodies;
#endif
#if MATERIAL
// Must match Material_World in engine/render/materials.odin.
struct Material_World {
    float4 time;         // seconds, starting again every hour. x: now, y: in the last frame
    float4 weather;      // rain (mm/h), wetness, snow (m), storm
    float4 air;          // temperature (C), humidity, share of the year, sine of the sun's height
    float4 wind;         // xyz: m/s
    float4 wind_before;  // of the last frame
};
StructuredBuffer<float4>       numbers;  // parameters of all materials; the first registers belong to all of them
ConstantBuffer<Material_World> world;
static const uint FIRST_REGISTERS = 16384;  // from here on: where the numbers of each material begin. MAX_REGISTERS in materials.odin
#if WHOLE_PICTURES
Texture2DArray<float4>         pictures;
SamplerState                   tiling;
#else
// Must match Sheet in engine/render/textures.odin.
struct Sheet {
    uint shape;      // binary logarithms of width and height, 5 bits each, then the number of grids; highest bit: is there
    uint mean[3];
    uint first[12];  // page of each grid, then the one with the small mips. In the first sheet: frame, mips to be off by
};
StructuredBuffer<Sheet>          sheets;
StructuredBuffer<uint>           page_table;
RWStructuredBuffer<Atomic<uint>> page_wishes;
Texture2DArray<float4>           page_colors;
Texture2DArray<float2>           page_slopes;
Texture2DArray<float2>           page_rest;
SamplerState                     page_sampler;
#include "pages.slang"
#endif
#if GLASS
Texture2D<float4>              behind;    // the lit picture without glass, with smaller copies
Texture2DArray<float4>         sky;       // see sky_in_mirror
SamplerState                   linear_clamp;
StructuredBuffer<Exposure>     exposure;
#endif
#if DECAL
Texture2D<float>               depth;
// What was drawn so far at this pixel, one decal after the other. Last, since they take numbers of textures.
[[vk::input_attachment_index(0)]] SubpassInput<float4> color_there;
[[vk::input_attachment_index(1)]] SubpassInput<float4> normal_there;
#endif
#include "material_library.slang"
#endif

#if CROWD
StructuredBuffer<Lot>          lot;  // the last buffer, since it moves on with every draw

// What a fragment needs to know about the thing it belongs to.
Body body_of(uint place) {
    Paint  p = paints[place];
    Body   b = {};
    b.color = float4(f16tof32(p.color.x), f16tof32(p.color.x >> 16), f16tof32(p.color.y), f16tof32(p.color.y >> 16));
    b.info.w = p.info;
    b.own = p.own;
#if MATERIAL
    // The paint has the number of the material, since its registers move when shaders change. Its turn and its stretch
    // are kept apart, because members may be stretched in one direction, or mirrored.
    uint   number = p.info >> 16;
    b.info.w = (p.info & 0xffffu) | uint(numbers[FIRST_REGISTERS + (number >> 2)][number & 3]) << 16;
    Placed q = placed[place];
    float4 turn = placed_turn(q.turn);
    float3 x = turned(turn, float3(1, 0, 0)), y = turned(turn, float3(0, 1, 0)), z = turned(turn, float3(0, 0, 1));
    for (int i = 0; i < 3; i++) b.now[i] = float4(x[i], y[i], z[i], 0);
    b.wave.xyz = placed_stretch(q);
#endif
    return b;
}
float3 body_stretch(Body b) { return b.wave.xyz; }
#else
Body   body_of(uint place) { return bodies[place]; }
#if DECAL
float3 body_stretch(Body b) { return b.wave.xyz; }  // the size of the box
#else
float3 body_stretch(Body b) { return float3(body_size(b)); }
#endif
#endif

struct Varyings {
    float4 position : SV_Position;
#if SIDE
    float  clip     : SV_ClipDistance;
#endif
#if !SHADOW || MASKED
    float3 world    : TEXCOORD0;
    float3 normal   : TEXCOORD1;
    nointerpolation uint body : TEXCOORD2;
#if MOVING
    float4 was      : TEXCOORD3;  // on the screen, in the last frame
#endif
#if MATERIAL
    float2 uv       : TEXCOORD4;
    float3 rest     : TEXCOORD5;
    float3 rest_normal : TEXCOORD6;
#endif
#if FADE
    nointerpolation uint fade : TEXCOORD7;
#endif
#endif
};

#if MATERIAL
// All that does not need neighbouring pixels.
Material_In material_point(Body b, float3 at, float3 normal, float3 rest, float3 rest_normal, float2 uv, bool now) {
    Material_In m;
    m.place = frame.place.xyz * 512 + at;
    m.rest = rest * body_stretch(b);
    m.rest_normal = safe_normalize(rest_normal / body_stretch(b));
    m.normal = normal;
    m.up = normalize(frame.up.xyz + at / 6371000);
    m.distance = max(length(at - frame.eye.xyz), 1e-3);
    m.view = (frame.eye.xyz - at) / m.distance;
    m.sun = frame.sun.xyz;
    m.tangent = 0; m.dx = 0; m.dy = 0;
    for (int i = 0; i < 3; i++) m.turn[i] = b.now[i].xyz / body_size(b);
    m.uv = uv;
    m.screen = 0;
    m.own = b.own;
    m.color = b.color.rgb;
    m.wind = now ? world.wind.xyz : world.wind_before.xyz;
    m.height = frame.view.x + dot(at, m.up);
    m.random = float(b.info.w >> 9 & 127u) / 128;
    m.time = now ? world.time.x : world.time.y;
    m.noise = 0;
    m.sharper = 1;
    m.steady = 1;
    m.first = b.info.w >> 16;
    return m;
}
#endif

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
    float3 normal = turned(turn, octahedral(v.normal) / stretch);
#if BENDS
    Body b = body_of(chosen.x);
    world += material_offset(material_point(b, world, safe_normalize(normal), at, octahedral(v.normal), v.uv, true));
#endif
    Varyings o;
#if SHADOW
    o.position = mul(view.view_proj, float4(world, 1));
#else
    o.position = mul(frame.view_proj, float4(world, 1));
#if WISH
    o.position.xy += float2(asfloat(sheets[0].first[2]), asfloat(sheets[0].first[3])) * o.position.w;
#endif
#if SIDE
    o.clip = dot(frame.clip.xyz, world) + frame.clip.w;
#endif
#endif
#if !SHADOW || MASKED
    o.world = world;
    o.normal = normal;
    o.body = chosen.x;
#if MATERIAL
    o.uv = v.uv;
    o.rest = at;
    o.rest_normal = octahedral(v.normal);
#endif
#if FADE
    o.fade = chosen.y;
#endif
#if MOVING
    if (eye.spot.w > 0) {
        Placed q = before[chosen.x];
        float3 was = from_cell(cell, q.at + turned(placed_turn(q.turn), at * placed_stretch(q)), eye.cell_before, eye.spot_before);
#if BENDS
        was += material_offset(material_point(b, was - frame.camera_step.xyz, safe_normalize(normal), at, octahedral(v.normal), v.uv, false));
#endif
        // One that was not there before has kind 0; the fragments ask for that.
        o.was = (q.kind & 4095u) == 0 ? float4(0) : mul(frame.previous_view_proj, float4(was, 1));
    } else o.was = mul(frame.previous_view_proj, float4(world + frame.camera_step.xyz, 1));
#endif
#endif
    return o;
}
#elif DECAL

struct Box_Corner {
    float4 position : SV_Position;
    nointerpolation uint body : TEXCOORD0;
};

// The six sides of the box, two triangles each.
[shader("vertex")]
Box_Corner vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    static const uint2 CORNERS[6] = {uint2(0, 0), uint2(1, 0), uint2(1, 1), uint2(0, 0), uint2(1, 1), uint2(0, 1)};
    uint   side = vertex / 6, corner = vertex % 6;
    float2 q = float2(CORNERS[corner]) - 0.5;
    float  out_ = side < 3 ? 0.5 : -0.5;
    if (side >= 3) q.x = -q.x;  // so that all of them turn the same way
    float3 p = side % 3 == 0 ? float3(out_, q) : side % 3 == 1 ? float3(q.y, out_, q.x) : float3(q, out_);
    Body   b = bodies[instance];
    Box_Corner o;
    o.position = mul(frame.view_proj, float4(body_now(b, p * b.wave.xyz), 1));
    o.body = instance;
    return o;
}
#else

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    uint index = body_index(instance);
    Body b = bodies[index];
    Thing_Vertex v = vertices[vertex];
    float3 rest = float3(v.x, v.y, v.z), rest_normal = octahedral(v.normal), n = rest_normal;
    float3 at = body_now(b, shape(b, bones, v, rest, true, n));
    float3 normal = body_turn(b, n);
#if BENDS
    at += material_offset(material_point(b, at, safe_normalize(normal), rest, rest_normal, v.uv, true));
#endif
    Varyings o;
#if SHADOW
    o.position = mul(view.view_proj, float4(at, 1));
#else
    o.position = mul(frame.view_proj, float4(at, 1));
#if WISH
    o.position.xy += float2(asfloat(sheets[0].first[2]), asfloat(sheets[0].first[3])) * o.position.w;
#endif
#if SIDE
    o.clip = dot(frame.clip.xyz, at) + frame.clip.w;
#endif
#endif
#if !SHADOW || MASKED
    o.world = at;
    o.normal = normal;
    o.body = index;
#if MATERIAL
    o.uv = v.uv;
    o.rest = rest;
    o.rest_normal = rest_normal;
#endif
#if MOVING
    Thing_Vertex w = vertices_before[vertex];
    float3 before_rest = float3(w.x, w.y, w.z), n_before = octahedral(w.normal);
    float3 was = body_before(b, shape(b, bones, w, before_rest, false, n_before));
#if BENDS
    // Relative to where the camera was; what a material can see of the difference is nothing.
    was += material_offset(material_point(b, was - frame.camera_step.xyz, safe_normalize(body_turn(b, n_before)), before_rest, octahedral(w.normal), v.uv, false));
#endif
    o.was = mul(frame.previous_view_proj, float4(was, 1));
#endif
#endif
    return o;
}
#endif

#if MATERIAL && !DECAL && (!SHADOW || MASKED)
Material_In material_pixel(Varyings i, Body b, float3 n) {
#if !WHOLE_PICTURES
    pages_seen_from(i.position);
#endif
    Material_In m = material_point(b, i.world, n, i.rest, safe_normalize(i.rest_normal), i.uv, true);
    m.dx = ddx(i.world); m.dy = ddy(i.world);
    float2 ux = ddx(i.uv), uy = ddy(i.uv);
    float3 y;
    surface_axes(m, ux, uy, m.tangent, y);
#if !SHADOW
#if WISH
    m.screen = i.position.xy * WISH_SCALE / float2(frame.size.xy);
#else
    m.screen = i.position.xy / float2(frame.size.xy);
#endif
    m.noise = pixel_noise(i.position.xy, frame.size.z);
    m.sharper = frame.jitter.w;
#endif
    return m;
}
#endif

#if SHADOW && MASKED
[shader("fragment")]
void fragment_main(Varyings i) {
    if (material_opacity(material_pixel(i, body_of(i.body), safe_normalize(i.normal))) < CUTOFF) discard;
}
#endif

#if !SHADOW
#if MATERIAL
// What the graph says, as the light wants it.
Surface material_result(Material_In m, Material_Out o, Body b) {
    Surface s;
    s.albedo = saturate(o.base_color);
    s.normal = bumped_normal(m, o.normal);
    // Bumps smaller than a pixel are roughness, or they would sparkle (Tokuyoshi and Kaplanyan 2019).
    float3 nx = STEP_X(s.normal), ny = STEP_Y(s.normal);
    float  rough = saturate(o.roughness), a2 = rough * rough;
    a2 = sqrt(saturate(a2 * a2 + min(0.32 * (dot(nx, nx) + dot(ny, ny)), 0.18)));
    s.roughness = sqrt(a2);
    s.occlusion = saturate(o.occlusion);
    // The G-buffer only knows metals and others. A share of the pixels stands for what lies between.
    bool metal = o.metallic > (frame.size.z == 0 ? 0.5 : clamp(frac(m.noise * 3.7 + 0.13), 0.01, 0.99));
    s.kind = metal ? METAL : MODEL == 1 || MODEL == 5 && o.thickness < 0.9 ? LEAF : SOLID;
#if MODELS
    s.model = MODEL;
    s.specular = saturate(o.specular);
    s.glow = max(o.emissive, 0);
#if MODEL == 2
    s.extra = float4(saturate(o.clear_coat), saturate(max(o.clear_coat_roughness, sqrt(sqrt(min(0.32 * (dot(ddx(m.normal), ddx(m.normal)) + dot(ddy(m.normal), ddy(m.normal))), 0.18))))), octahedron(m.normal));
#elif MODEL == 3
    float3 along = m.tangent * cos(o.anisotropy_angle * 2 * PI) + cross(s.normal, m.tangent) * sin(o.anisotropy_angle * 2 * PI);
    s.extra = float4(clamp(o.anisotropy, -0.95, 0.95), pack_tangent(s.normal, along), 0, 0);
#elif MODEL == 4
    s.extra = float4(saturate(o.sheen_color), saturate(o.sheen_roughness));
#elif MODEL == 5
    s.extra = float4(saturate(o.subsurface_color), saturate(o.thickness));
#else
    s.extra = 0;
#endif
#endif
    return s;
}
#endif

#if GLASS || PREVIEW && MODEL == 7
// The way out of something solid, for a ray that enters where the normal is n. The far side is taken for what it would be
// on a ball: exact there, and close on anything round.
float3 through_glass(float3 d, float3 n, float index, out float inside) {
#if THIN
    inside = 0;
    return d;
#else
    float3 t = refract(d, n, 1 / index);
    inside = 2 * abs(dot(t, n));
    float3 m = safe_normalize(n + t * inside), o = refract(t, -m, index);  // the ray comes from inside
    return dot(o, o) < 0.5 ? reflect(t, m) : o;
#endif
}

float index_of(float specular) { float r = sqrt(clamp(0.08 * specular, 0, 0.9)); return (1 + r) / (1 - r); }
#endif

#if GLASS
[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target0 {
    Body   b = bodies[i.body];
    float3 facing_ = cross(ddx(i.world), ddy(i.world)), n = safe_normalize(i.normal);
#if !THIN
    // No depth is written here, and the way through already counts the far side.
    if (dot(n, i.world - frame.eye.xyz) > 0) discard;
#endif
    if (dot(facing_, i.world - frame.eye.xyz) > 0) facing_ = -facing_;
    if (dot(n, facing_) < 0) n = -n;
    Material_In m = material_pixel(i, b, n);
#if MASKED
    if (material_opacity(m) < CUTOFF) discard;
#endif
    Material_Out o = material_surface(m);
    Surface s = material_result(m, o, b);
    float3 d = -m.view;
    float  inside, light = exposure[0].now;
    float3 way = through_glass(d, s.normal, index_of(s.specular), inside);
    // What lies there is taken from the picture, as if it were far away compared with the thing.
    float4 seen = mul(frame.view_proj, float4(i.world + way * max(m.distance * 2, 10), 1));
    float2 uv = seen.w > 0 ? seen.xy / seen.w * float2(0.5, -0.5) + 0.5 : float2(-1);
    float2 room = min(uv, 1 - uv);
    float  known = saturate(min(room.x, room.y) * 12);
    float3 open = sky_in_mirror(sky, linear_clamp, way, s.roughness) * frame.sun_color.rgb * light, color = open;
    if (known > 0) {
        // Rough glass spreads the light over a cone: several looks, each into a copy that is as coarse as they are apart.
        float  wide = s.roughness * s.roughness * 0.6, level = max(log2(wide * float(frame.size.y) * 0.35), 0), turn = m.noise * 2 * PI;
        float2 shape = float2(float(frame.size.y) / float(frame.size.x), 1) * wide;
        float3 sum = 0;
        const int LOOKS = 6;
        for (int k = 0; k < LOOKS; k++) {
            float a = turn + float(k) * 2.399963, far = sqrt((float(k) + 0.5) / float(LOOKS));
            sum += behind.SampleLevel(linear_clamp, uv + float2(cos(a), sin(a)) * far * shape, level).rgb;
        }
        color = lerp(open, sum / float(LOOKS), known);
    }
    // Beer and Lambert: the colour is what is left after a thickness of 1.
    color *= pow(max(s.albedo, 1e-4), max(o.thickness, 0) * (THIN ? 1.0 : saturate(inside * 0.5 + 0.1)));
    float  nv = saturate(dot(s.normal, m.view));
    float3 f = fresnel(reflectance(s), nv);
    float2 share = reflected_share(s.roughness, nv);
    float3 shine = sky_in_mirror(sky, linear_clamp, reflect(d, s.normal), s.roughness) * (reflectance(s) * share.x + share.y) * frame.sun_color.rgb;
    float3 body = s.albedo;
    s.albedo = 0;
    float3 sun = reflect_light(s, m.view, frame.sun.xyz, frame.sun.w) * frame.sun_color.rgb;
    color = color * (1 - f) * (THIN ? float3(1) : 1 - reflectance(s)) + (shine + sun + s.glow) * light;
    return float4(min(color, 60000), 1);
}
#elif PREVIEW
// Lights the thing by itself: a sun, and a sky that is brighter towards it. Must match Preview_Light in materials.odin,
// which puts it into fields of the frame that a preview does not need otherwise.
float3 preview_sky(float3 d, float roughness) {
    float  up = dot(d, frame.up.xyz), soft = 0.05 + roughness;
    float3 sky = lerp(float3(0.75, 0.82, 0.95), float3(0.25, 0.42, 0.8), saturate(up)), ground = float3(0.16, 0.14, 0.12);
    float  near_sun = pow(saturate(dot(d, frame.sun.xyz)), 8 / soft) / soft * 0.4;
    return (lerp(ground, sky, smoothstep(-soft, soft, up)) + near_sun) * frame.air.x;
}

float3 preview_shown(float3 c) {
    c *= frame.air.y;
    c = saturate(c * (2.51 * c + 0.03) / (c * (2.43 * c + 0.59) + 0.14));  // Narkowicz 2015
    return select(c <= 0.0031308, c * 12.92, 1.055 * pow(max(c, 1e-6), 1 / 2.4) - 0.055);
}

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target0 {
    Body   b = bodies[i.body];
    float3 facing_ = cross(ddx(i.world), ddy(i.world)), n = safe_normalize(i.normal);
    if (dot(facing_, i.world - frame.eye.xyz) > 0) facing_ = -facing_;
    if (dot(n, facing_) < 0) n = -n;
    Material_In m = material_pixel(i, b, n);
#if MASKED
    if (material_opacity(m) < CUTOFF) discard;
#endif
    Material_Out o = material_surface(m);
    Surface s = material_result(m, o, b);
    switch (int(frame.debug.x)) {
    case 1:  return float4(sqrt(s.albedo), 1);
    case 2:  return float4(s.normal * 0.5 + 0.5, 1);
    case 3:  return float4(float3(s.roughness), 1);
    case 4:  return float4(float3(saturate(o.metallic)), 1);
    case 5:  return float4(float3(s.occlusion), 1);
    case 6:  return float4(sqrt(saturate(s.glow * frame.air.y)), 1);
    case 7:  return float4(frac(m.uv), 0, 1);
    case 8:  return float4(abs(s.extra.rgb), 1);
    }
    if (s.kind == LEAF && MODEL == 5) s.kind = SOLID;
    float3 r = reflect(-m.view, mirror_normal(s, m.view)), over = MODEL == 2 ? preview_sky(reflect(-m.view, m.normal), s.extra.y) : float3(0);
    float3 plane = preview_sky(s.normal, 1) * PI, back = preview_sky(-s.normal, 1) * PI;
    float3 c = reflect_light_special(s, m.view, frame.sun.xyz, 0.02) * frame.sun_color.rgb
             + reflect_sky_special(s, m.view, plane, back, preview_sky(r, s.roughness), over) + s.glow;
#if MODEL == 7
    float  inside;
    float3 through = preview_sky(through_glass(-m.view, s.normal, index_of(s.specular), inside), s.roughness) * pow(max(s.albedo, 1e-4), max(o.thickness, 0));
    s.albedo = 0;
    c = through * (1 - fresnel(reflectance(s), saturate(dot(s.normal, m.view)))) + reflect_light(s, m.view, frame.sun.xyz, 0.02) * frame.sun_color.rgb + reflect_sky(s, m.view, 0, 0, preview_sky(r, s.roughness)) + s.glow;
#endif
    return float4(preview_shown(c), 1);
}
#elif DECAL

// Finds the point that the picture shows here, in the box, and mixes what the graph says into what is there.
[shader("fragment")]
GBuffer fragment_main(Box_Corner i) {
    Body    b = bodies[i.body];
    float   z = depth.Load(int3(int2(i.position.xy), 0)), away = frame.view.y / max(z, 1e-9);
    Surface s = unpack_surface(color_there.SubpassLoad(), normal_there.SubpassLoad());
    float2  size = float2(frame.size.xy);
    float3  ray = view_ray(frame, i.position.xy / size), at = ray * away, n = s.normal;
    float3  from = at - float3(b.now[0].w, b.now[1].w, b.now[2].w), stretch = b.wave.xyz;
    float3  x = float3(b.now[0].x, b.now[1].x, b.now[2].x), y = float3(b.now[0].y, b.now[1].y, b.now[2].y), axis = float3(b.now[0].z, b.now[1].z, b.now[2].z);
    float3  q = float3(dot(from, x), dot(from, y), dot(from, axis)) / stretch;
    // Where the rays of the next pixels meet the plane of this one.
    float3  right = frame.ray_x.xyz * 2 / size.x, down = frame.ray_y.xyz * -2 / size.y;
    float   facing = min(dot(n, ray), -0.05 * length(ray));
    float2  deeper = -away * float2(dot(n, right), dot(n, down)) / facing;
    float2  wide = away * float2(length(right), length(down));
    float2  steady = float2(select(abs(float2(ddx(away), ddy(away)) - deeper) < 4 * wide + 2 * abs(deeper), float2(1), float2(0)));
    if (z <= 0 || any(abs(q) > 0.5)) discard;

#if !WHOLE_PICTURES
    pages_seen_from(i.position);
#endif
    Material_In m = material_point(b, at, n, q, float3(dot(n, x), dot(n, y), dot(n, axis)) * stretch, float2(q.x + 0.5, 0.5 - q.y), true);
    m.dx = away * right + ray * deeper.x;
    m.dy = away * down + ray * deeper.y;
    m.steady = steady;
    m.tangent = safe_normalize(x - n * dot(x, n));
    m.screen = i.position.xy / size;
    m.noise = pixel_noise(i.position.xy, frame.size.z);
    m.sharper = frame.jitter.w;

    // Less on what turns away from it, and towards both ends of the box.
    float share = b.push.x * saturate((dot(n, axis) - b.push.y) / max(b.push.z - b.push.y, 1e-3)) * saturate((0.5 - abs(q.z)) * 10);
#if MASKED
    share *= saturate(material_opacity(m));
#endif
    Surface d = material_result(m, material_surface(m), b);
    if (share < 1.0 / 512) discard;
    s.albedo = lerp(s.albedo, d.albedo, share);
    s.roughness = lerp(s.roughness, d.roughness, share);
    s.occlusion *= lerp(1, d.occlusion, share);
    s.normal = safe_normalize(lerp(n, d.normal, share));
    // Metal is one bit, so a share of the pixels gets it.
    if (share > (frame.size.z == 0 ? 0.5 : clamp(m.noise, 0.01, 0.99))) s.kind = d.kind;
    return pack_surface(s);
}
#else

struct Target {
    GBuffer surface;
#if MOVING
    float4  moved : SV_Target2;  // see motion.slang
#endif
#if SPECIAL && MOVING
    float4  extra : SV_Target3;
    float4  glow  : SV_Target4;
#elif SPECIAL
    float4  extra : SV_Target2;
    float4  glow  : SV_Target3;
#endif
};

#if WISH
[shader("fragment")]
#if !MASKED
[earlydepthstencil]
#endif
void fragment_main(Varyings i) {
    float3 facing = cross(ddx(i.world), ddy(i.world)), n = normalize(i.normal);
    if (dot(facing, i.world - frame.eye.xyz) > 0) facing = -facing;
    if (dot(n, facing) < 0) n = -n;
    Material_In m = material_pixel(i, body_of(i.body), n);
#if MASKED
    if (material_opacity(m) < CUTOFF) discard;
#endif
    material_surface(m);
}
#else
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
    // Both sides are drawn; the normal is for the one that is seen.
    float3 facing = cross(ddx(i.world), ddy(i.world)), n = normalize(i.normal);
    if (dot(facing, i.world - frame.eye.xyz) > 0) facing = -facing;
    if (dot(n, facing) < 0) n = -n;
#if MATERIAL
    Material_In m = material_pixel(i, b, n);
#if MASKED
    float opacity = material_opacity(m);
    // Soft edges: the filter over time averages the noise. Without one they are hard.
    if (frame.size.z == 0 ? opacity < CUTOFF : saturate((opacity - CUTOFF) / max(fwidth(opacity), 1e-3) + 0.5) <= m.noise) discard;
#endif
    s = material_result(m, material_surface(m), b);
#else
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
    s.normal = n;
#endif
#if !CROWD
    if (b.soil.w > 0) {
        // Earth lies on what faces up, and climbs less where it is steep.
        float high = dot(i.world, b.foot.xyz) - b.foot.w, flat_ = saturate(dot(s.normal, b.foot.xyz));
        float much = 1 - smoothstep(0, 1, high / (b.soil.w * (0.45 + 0.55 * flat_)));
        // Rough stones let it go farther up in their hollows.
        much = saturate(much * (1 + 0.6 * (1 - s.occlusion)));
        s.albedo = lerp(s.albedo, b.soil.rgb, much);
        s.roughness = lerp(s.roughness, 0.92, much);
        // Not where the body turns its back to the sun: lit there, it would show the coarse edge of its own shadow.
        float bend = much * 0.6 * smoothstep(0.05, 0.35, dot(s.normal, frame.sun.xyz));
        s.normal = normalize(lerp(s.normal, b.foot.xyz, bend) + b.foot.xyz * 1e-4);
        if (much > 0.5) s.kind = SOLID;
    }
#endif
    Target o;
    o.surface = pack_surface(s);
#if SPECIAL
    Special special = pack_special(s);
    o.extra = special.extra;
    o.glow = special.glow;
#endif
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
#endif
#endif
