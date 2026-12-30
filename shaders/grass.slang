// Draws blades of grass. Each is a strip that bends more towards its tip; its foot never moves.
#include "common.slang"
#include "lighting_common.slang"
#include "grass_common.slang"

struct Grass_Draw {
    uint first;   // blade of this level of detail
    uint rows;    // of vertices below the tip
    uint unused[2];
};

ConstantBuffer<Frame>         frame;
ConstantBuffer<Grass_Numbers> k;
StructuredBuffer<Blade>       blades;
StructuredBuffer<Grass_Draw>  draw;

struct Varyings {
    float4 position : SV_Position;
    float3 normal   : TEXCOORD0;
    float  along    : TEXCOORD1;  // 0 at the foot, 1 at the tip
    nointerpolation uint look : TEXCOORD2;
    nointerpolation uint land : TEXCOORD3;
#if MOVING
    float3 moved    : TEXCOORD4;
#endif
};

// Where the wind has the tip and the middle of a blade.
struct Bend {
    float3 middle, tip;  // relative to the foot
};

// `push` is how fast the wind blows there.
Bend bend_blade(float3 up, float3 out_, float height, float hang, float stiff, float own, float4 wind, float push) {
    float  speed = length(wind.xyz);
    // Grass leans until its springing back holds the wind: quickly at first, then hardly any more.
    float  lean = 1 - exp(-push * push * 0.006 * height / max(stiff, 0.1) * 3);
    float  shake = sin(2 * PI * ((1.1 + own) * wind.w + own * 7)) * min(push * 0.02, 0.18);
    float3 blown = speed > 0.01 ? wind.xyz / speed : float3(0);
    blown -= up * dot(blown, up);
    float3 side = out_ * (hang * 0.75 + shake) + blown * (lean * 1.5);
    // The same length whichever way it points.
    Bend b;
    b.tip = normalize(up + side) * height;
    b.middle = normalize(up + side * 0.35) * height * 0.55;
    return b;
}

float3 on_blade(Bend b, float t) { return b.middle * (2 * t * (1 - t)) + b.tip * (t * t); }

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Grass_Draw d = draw[0];
    Blade b = blades[d.first + instance];
    float  turn = float(b.shape & 255) / 255 * 2 * PI, height = float(b.shape >> 8 & 255) / 255 * 1.6;
    float  width = float(b.shape >> 16 & 255) / 255 * 0.08, hang = float(b.shape >> 24) / 255;
    float  own = float(b.look >> 3 & 31) / 31;
    Grass_Kind g = k.kinds[b.look & 7];
    float3 ground = from_octahedron(float2(b.look >> 16 & 255, b.look >> 24) / 255 * 2 - 1);
    float3 up = normalize(frame.up.xyz + ground * 0.3);
    float3 a = normalize(cross(abs(up.z) < 0.9 ? float3(0, 0, 1) : float3(1, 0, 0), up));
    float3 out_ = a * cos(turn) + cross(up, a) * sin(turn), across = cross(up, out_);

    uint  row = vertex / 2;
    float t = float(row) / float(d.rows);
    float side = row == d.rows ? 0 : (vertex & 1) == 0 ? -1 : 1;
    Bend  now = bend_blade(up, out_, height, hang, g.root.w, own, frame.wind, f16tof32(b.wind & 0xffffu));
    float3 p = on_blade(now, t);
    float3 along = normalize(now.middle * (1 - 2 * t) + now.tip * t + up * 1e-4);
    float3 world = b.foot + p;

    // Seen from its edge a blade would vanish, and thinner than a pixel it would flicker.
    float  away = length(b.foot);
    float3 eye = normalize(world - frame.eye.xyz);
    float3 flat = normalize(cross(along, eye));
    float  edge = 1 - abs(dot(across, flat));
    float3 wide = normalize(across + flat * (dot(across, flat) < 0 ? -1 : 1) * edge * 0.8);
    float  taper = 1 - t * t * 0.75;
    float  half_width = max(width * 0.5, frame.view.w * away * 0.45) * taper;
    float3 shift = wide * side * half_width;
    world += shift;

    Varyings o;
    o.position = mul(frame.view_proj, float4(world, 1));
    float3 face = normalize(cross(wide, along));
    if (dot(face, eye) > 0) face = -face;
    // Rounded across, and with distance more like the meadow as a whole.
    float whole = saturate(away / k.look.x * 1.6);
    o.normal = normalize(lerp(normalize(face + wide * side * 0.5), ground, lerp(0.45, 1, whole)));
    o.along = t;
    o.look = b.look;
    o.land = b.land;
#if MOVING
    Bend   before = bend_blade(up, out_, height, hang, g.root.w, own, frame.wind_before, f16tof32(b.wind >> 16));
    float3 old = b.foot + on_blade(before, t) + shift;
    float4 was = mul(frame.previous_view_proj, float4(old + frame.camera_step.xyz, 1)), is = mul(frame.previous_view_proj, float4(world + frame.camera_step.xyz, 1));
    o.moved = min(was.w, is.w) > 0.05 ? float3((was.xy / was.w - is.xy / is.w) * float2(0.5, -0.5), min(was.w, 60000)) : float3(0);
#endif
    return o;
}

struct Target {
    GBuffer surface;
#if MOVING
    float4 moved : SV_Target2;  // see motion.slang
#endif
};

[shader("fragment")]
[earlydepthstencil]
Target fragment_main(Varyings i) {
    Grass_Kind g = k.kinds[i.look & 7];
    float  own = float(i.look >> 3 & 31) / 31;
    float3 land = float3(i.land & 255, i.land >> 8 & 255, i.land >> 16 & 255) / 255;
    Surface s;
    float3 straw = float3(0.30, 0.235, 0.115);
    float3 tip = lerp(g.tip.rgb, straw, saturate(g.tip.w * 1.6 - own * 0.8) * 0.9);
    float3 color = lerp(g.root.rgb, tip, i.along) * lerp(0.8, 1.2, frac(own * 7.3));
    // There a blade is no leaf any more that light shines through, but part of the ground. Bit by bit, or a line would show.
    float merged = smoothstep(0.6, 0.98, float(i.land >> 24) / 255);
    // From far away grass and ground are one.
    s.albedo = lerp(color, land * land * lerp(lerp(0.7, 1.3, i.along), 1, merged), float(i.land >> 24) / 255);
    s.normal = normalize(i.normal);
    s.roughness = lerp(0.62, 0.9, merged);
    s.kind = merged > pixel_noise(i.position.xy, frame.size.z) ? SOLID : LEAF;
    // Down between the others it is dark.
    s.occlusion = float(i.look >> 8 & 255) / 255 * lerp(lerp(0.35, 1, merged), 1, saturate(i.along * 1.3));
    Target o;
    o.surface = pack_surface(s);
#if MOVING
    o.moved = float4(i.moved, 0);
#endif
    return o;
}
