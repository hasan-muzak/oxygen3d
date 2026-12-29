// Seas, lakes, rivers and waterfalls. Drawn after the ground, of which it has a
// copy: that is what shows through the water and what is mirrored in it.
#include "atmosphere_common.slang"
#include "terrain_vertex.slang"
#include "water_common.slang"
#if SHADOWS
#include "shadow_common.slang"
#endif

ConstantBuffer<Frame>     frame;
StructuredBuffer<Patch>   patches;
ConstantBuffer<Water>     water;

// Must match Fall_Constants in engine/render/water.odin.
struct Fall {
    float4 edge; // xyz: middle of its edge relative to the camera, w: width (m)
    float4 way;  // xyz: where it falls, w: height (m)
    float4 up;   // xyz: up, w: something that differs between falls
};
StructuredBuffer<Fall>    falls;
#if SHADOWS
ConstantBuffer<Shadows>   shadows;
#endif
Texture2DArray<float4>    heights;
Texture2DArray<float4>    levels;
Texture2DArray<float4>    flows;
Texture2DArray<float4>    waves;
Texture2DArray<float4>    slopes;
Texture2D<float4>         foam_map;  // see make_foam_map in engine/render/water.odin
Texture2D<float4>         behind;    // the scene without water
Texture2D<float>          behind_depth;
Texture2D<float>          coarse_depth; // the nearest in squares of 8 x 8 pixels
#if SHADOWS
Texture2DArray<float>     shadow_map;
Texture2DArray<float2>    shadow_range;
#endif
#if ATMOSPHERE
Texture2D<float4>         transmittance;
Texture2D<float4>         multi;
Texture2D<float4>         sky;
#endif
SamplerState              linear_clamp;
SamplerState              tiling;

struct Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;  // relative to the camera
    float4 flat     : TEXCOORD1;  // xy: place east and north before the waves moved it, z: depth of the water (m), w: height of the wave (m)
    float3 up       : TEXCOORD2;
    float4 flow     : TEXCOORD3;  // east, south, roughness, strength of the waves
    float  steep    : TEXCOORD4;  // how fast its level falls (m/m)
};

[shader("vertex")]
Varyings vertex_main(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Patch q = patches[instance];
    Spot s = patch_vertex(frame, q, vertex);
    int4 at = int4(s.grid, q.info.y, 0);
    float2 h = heights.Load(at).xy, l = levels.Load(at).xy;
    float4 flow = flows.Load(at);
    float ground = lerp(h.x, h.y, s.morph), level = lerp(l.x, l.y, s.morph);
    float depth = level - ground;
    int2  last = int2(int(QUADS)), a = max(s.grid - 1, 0), b = min(s.grid + 1, last);
    float2 falling = float2(levels.Load(int4(b.x, s.grid.y, at.zw)).x - levels.Load(int4(a.x, s.grid.y, at.zw)).x,
                            levels.Load(int4(s.grid.x, b.y, at.zw)).x - levels.Load(int4(s.grid.x, a.y, at.zw)).x) / float2(b - a);
    float3 world = q.center.xyz + s.offset * q.angles.w + s.up * level;

    Varyings o;
    o.flat.xy = float2(dot(world, water.east.xyz), dot(world, water.north.xyz));
    o.flow = float4(flow.xy * (255.0 / 127.5) - 1, flow.zw);
    o.steep = length(falling) / (2 * q.angles.z * q.angles.w / float(QUADS));
    // Waves that the triangles can hold; the mips have lost the shorter ones.
    float  quad = 2 * q.angles.z * q.angles.w / float(QUADS) * (1 + s.morph);
    float3 move = 0;
    if (depth > 0 && quad < 100) {
        for (int i = 0; i < WAVE_CASCADES; i++) {
            float size = water.offset[i].z;
            float mip = log2(max(quad * float(WAVE_SIZE) / size, 1)) + 0.5;
            if (mip > 7) continue;
            move += waves.SampleLevel(tiling, float3((water.offset[i].xy + o.flat.xy) / size, i), mip).xyz;
        }
        // Waves lose height in the shallows.
        move *= o.flow.w * saturate(depth / 5);
    }
    // Rapids heave.
    if (depth > 0 && quad < 8 && o.flow.z > 0.05) {
        float2 run = float2(o.flow.x, -o.flow.y) * 7;
        float  t = water.east.w / 2.5, heave = 0;
        for (int k = 0; k < 2; k++) {
            float  phase = frac(t + 0.5 * k);
            float2 at_wave = o.flat.xy - run * ((phase - 0.5) * 2.5) + water.offset[2].xy;
            heave += (1 - abs(2 * phase - 1)) * waves.SampleLevel(tiling, float3(at_wave / water.offset[2].z, 2), log2(max(quad * float(WAVE_SIZE) / water.offset[2].z, 1))).z;
        }
        move.z += heave / max(water.offset[2].w, 0.05) * o.flow.z * min(0.9, depth * 0.5);
    }
    world += water.east.xyz * move.x + water.north.xyz * move.y + s.up * move.z;
    o.flat.zw = float2(depth, move.z);
    o.world = world;
    o.up = s.up;
    o.position = mul(frame.view_proj, float4(world, 1));
    return o;
}

uint scramble(uint2 c) {
    uint h = c.x * 0x8da6b343u ^ c.y * 0xd8163841u;
    h ^= h >> 13; h *= 0x2c1b3c6du;
    return h ^ (h >> 16);
}

// How much of the water foam hides, for an amount from 0 to 1. Little foam is a
// net of thin threads, more of it closes the holes.
// y: how thick it is.
float2 foam_cover(float2 p, float amount, float2 dx, float2 dy) {
    float wide = foam_map.SampleGrad(tiling, p / 16, dx / 16, dy / 16).r;
    float fine = foam_map.SampleGrad(tiling, p.yx / 4, dx.yx / 4, dy.yx / 4).r;
    float footprint = max(length(dx), length(dy));
    float soft = 0.10 + 0.4 * saturate(footprint * 0.8);
    float v = lerp(wide * 0.62 + fine * 0.38, 0.5, saturate(footprint * 0.4 - 0.1));
    return float2(smoothstep(1 - amount - soft, 1 - amount + soft, v) * smoothstep(0, 0.12, amount), saturate((v - 1 + amount) * 1.6));
}

struct Light {
    float3 sun, sky;
};

// Sun and sky at a point near the ground.
Light light_at(float3 world, float3 up, float2 pixel) {
    float3 sun = frame.sun_dir.xyz;
    Light l = {frame.sun_color.rgb, frame.sun_color.rgb * 0.05};
#if ATMOSPHERE
    float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
    float3 at = up * (bottom + 0.01 + max(0, length(world - frame.ground_center.xyz) * 1e-3 - bottom));
    l.sun *= sun_transmittance(transmittance, linear_clamp, at, sun, bottom, top);
    l.sky = frame.sun_color.rgb * multi_scatter(multi, linear_clamp, at, sun, bottom, top) * PI * 2.6;
#endif
#if SHADOWS
    l.sun *= sun_shadow(shadow_map, shadow_range, shadows, world, up, sun, pixel_noise(pixel, frame.size.z));
#endif
    return l;
}

float3 sky_light(float3 dir) {
#if ATMOSPHERE
    float bottom = frame.planet.x * 1e-3;
    float radius = max(bottom + frame.up.w * 1e-3, bottom + 0.002);
    return frame.sun_color.rgb * sky.SampleLevel(linear_clamp, sky_uv(dir, frame.up.xyz, frame.sun_dir.xyz, radius, bottom), 0).rgb;
#else
    return float3(0.02, 0.03, 0.05);
#endif
}

// Distance along the view axis of the ground at a place on the screen.
float ground_distance(float2 uv) {
    float z = behind_depth.Load(int3(int2(clamp(uv, 0.0, 0.9999) * float2(frame.size.xy)), 0));
    return z > 0 ? frame.planet.w / z : 1e9;
}

float coarse_distance(float2 uv) {
    float z = coarse_depth.Load(int3(int2(clamp(uv, 0.0, 0.9999) * float2(frame.size.xy)) / 8, 0));
    return z > 0 ? frame.planet.w / z : 1e9;
}

float3 to_screen(float3 world) { // uv and distance along the view axis
    float4 c = mul(frame.view_proj, float4(world, 1));
    return float3(c.x / c.w * 0.5 + 0.5, 0.5 - c.y / c.w * 0.5, c.w);
}

// Follows a mirrored ray across the picture. w: 0 where it leaves it. Long steps
// only look at the coarse depth; most rays end in the sky and need no more.
float4 mirrored(float3 world, float3 ray, float noise) {
    float t = 0.03 * length(world) * (0.5 + noise) + 0.3, last = 0;
    for (int i = 0; i < 16; i++) {
        float3 at = to_screen(world + ray * t);
        if (at.z < frame.planet.w * 2 || any(at.xy < 0) || any(at.xy > 1)) return 0;
        if (at.z > coarse_distance(at.xy) && at.z > ground_distance(at.xy)) {
            float a = last, b = t;
            for (int k = 0; k < 6; k++) {
                float m = 0.5 * (a + b);
                float3 s = to_screen(world + ray * m);
                if (s.z > ground_distance(s.xy)) { b = m; at = s; } else a = m;
            }
            // Behind something near by: go on.
            if (at.z - ground_distance(at.xy) < 0.02 * at.z + 1) {
                float2 edge = min(at.xy, 1 - at.xy);
                return float4(behind.SampleLevel(linear_clamp, at.xy, 0).rgb, saturate(min(edge.x, edge.y) * 12) * exp(-t / 25000));
            }
        }
        last = t;
        t *= 1.7;
        if (t > 12000) break;
    }
    return 0;
}

// Light that the waves gather on the bottom; 1 on average.
float gathered(float2 p, float depth, float footprint) {
    float t = water.east.w, lod = log2(max(footprint * 512 / 8, 1)) + depth * 0.22;
    float a = foam_map.SampleLevel(tiling, p / 8 + float2(0.031, 0.017) * t, lod).b;
    float b = foam_map.SampleLevel(tiling, p.yx * (43.0 / 256) - float2(0.023, 0.029) * t, lod).b;
    return min(a, b) * 4 * 1.45;
}

struct Surface {
    float2 slope;
    float2 variance; // of the slopes that are too small to see
    float  foam;
};

void add_waves(inout Surface s, int i, float2 at, float2 dx, float2 dy, float strength) {
    float size = water.offset[i].z;
    float3 uv = float3((water.offset[i].xy + at) / size, i);
    float4 v = slopes.SampleGrad(tiling, uv, dx / size, dy / size);
    s.slope += v.xy * strength;
    s.variance += max(v.zw - v.xy * v.xy, 0) * strength * strength;
    s.foam += waves.SampleGrad(tiling, uv, dx / size, dy / size).w * strength;
}

float ggx(float nh, float nl, float nv, float a2) {
    float d = a2 / (PI * pow(nh * nh * (a2 - 1) + 1, 2));
    return d * 0.5 / max(1e-4, nl * sqrt(nv * nv * (1 - a2) + a2) + nv * sqrt(nl * nl * (1 - a2) + a2));
}

[shader("fragment")]
float4 fragment_main(Varyings i) : SV_Target {
    float depth = i.flat.z;
    if (depth <= 0) discard;
    float3 up = normalize(i.up), view = -normalize(i.world), sun = frame.sun_dir.xyz;
    float3 east = water.east.xyz, north = water.north.xyz;
    float2 p = i.flat.xy, dx = ddx(p), dy = ddy(p);
    float  footprint = max(length(dx), length(dy));
    float  open = i.flow.w; // 1 at sea
    float2 run = float2(i.flow.x, -i.flow.y); // east and north
    float  speed = length(run), rough = i.flow.z;
    float3 face = normalize(cross(ddx(i.world), ddy(i.world)));
    if (dot(face, up) < 0) face = -face;
    // Where it falls, the sheets of fall_vertex() take over.
    if (speed > 0.03 && i.steep > 1.1) discard;
    float  noise = pixel_noise(i.position.xy, frame.size.z);

    Surface s = {float2(0), float2(0), 0};
    float2 pattern = water.pattern.xy + p;
    // Gusts roughen some places and leave others smooth.
    float  gust = foam_map.SampleGrad(tiling, pattern / 256 + water.east.w * float2(-0.002, 0.004), dx / 256, dy / 256).a;
    gust = smoothstep(0.25, 0.75, gust);
    float2 foam = 0;
    [branch] if (speed > 0.03) {
        // Rivers carry the small waves along. Two copies start over in turns,
        // each while the other one is seen.
        float churn = 0.30 + 1.6 * rough;
        run *= 7;
        float t = water.east.w / 2.5;
        float amount = saturate(rough * 0.72 + smoothstep(0.7, 0.1, depth) * saturate(speed * 1.2 - 0.25) * 0.45);
        for (int k = 0; k < 2; k++) {
            float phase = frac(t + 0.5 * k), weight = 1 - abs(2 * phase - 1);
            float2 back = run * ((phase - 0.5) * 2.5) - floor(t + 0.5 * k) * float2(3.71, 5.17);
            Surface a = {float2(0), float2(0), 0};
            add_waves(a, 1, p - back, dx, dy, 0.6 * churn);
            add_waves(a, 2, p - back, dx, dy, churn);
            s.slope += a.slope * weight;
            s.variance += a.variance * weight;
            // White water is drawn out along the current.
            if (amount > 0.02) {
                float2 q = pattern - back;
                foam += weight * (foam_cover(q, amount, dx, dy) + foam_cover(q + run * 0.10, amount, dx, dy) + foam_cover(q + run * 0.2, amount, dx, dy)) / 3;
            }
        }
    } else {
        float calm = saturate(depth / 2.5) * 0.7 + 0.3;
        for (int k = 0; k < WAVE_CASCADES; k++) add_waves(s, k, p, dx, dy, open * calm * (k == 2 ? lerp(0.7, 2.0, gust) : k == 1 ? lerp(0.8, 1.2, gust) : 1));
        // Breakers run up the shore and leave a net of foam behind.
        float uneven = foam_map.SampleGrad(tiling, pattern / 64, dx / 64, dy / 64).a;
        float band = frac((depth * 0.55 + water.east.w * 0.11) + uneven * 1.6);
        float shore = smoothstep(2.6, 0.2, depth) * (0.18 + 0.82 * pow(band, 3)) * saturate(open * 1.5 - 0.2);
        float amount = saturate(saturate(s.foam) * 0.85 + shore);
        if (amount > 0.01) foam = foam_cover(pattern, amount, dx, dy);
    }

    float3 n = normalize(up - east * s.slope.x - north * s.slope.y);
    // Rapids slope down themselves.
    if (speed > 0.03) n = normalize(face + n - up);
    float nv = dot(n, view);
    if (nv < 0.02) { n = normalize(n + view * (0.02 - nv)); nv = 0.02; }
    float  spread = s.variance.x + s.variance.y;
    float  sigma = sqrt(0.5 * spread);
    float  fresnel = 0.02 + 0.98 * pow(1 - nv, 5 * exp(-2.69 * sigma)) / (1 + 22.7 * pow(sigma, 1.5));

    Light light = light_at(i.world, up, i.position.xy);
    float lit = saturate(dot(up, sun));
    light.sun *= step(0, dot(up, sun));

    // What lies below, bent by the surface.
    float2 here = i.position.xy / float2(frame.size.xy);
    float  mine = dot(i.world, frame.ray_z.xyz);
    float  straight = max(ground_distance(here) / mine - 1, 0) * length(i.world) * max(dot(view, up), 0.03);
    float3 bent = refract(-view, n, 1 / 1.333);
    float2 there = to_screen(i.world + bent * (min(straight, 25) / max(-dot(bent, up), 0.25))).xy;
    float  back = ground_distance(there);
    if (back < mine || any(there != saturate(there))) { there = here; back = max(ground_distance(here), mine); }
    float3 bottom = view_ray(frame, there) * min(back, mine + 500);
    float  through = length(bottom - i.world), below = max(dot(i.world - bottom, up), 0);

    // Red goes first, so shallow water over sand turns turquoise and deep water
    // blue. Rivers and lakes carry more silt.
    float3 absorb  = lerp(float3(0.34, 0.13, 0.15), float3(0.32, 0.060, 0.027), open);
    float3 scatter = lerp(float3(0.0040, 0.0115, 0.0125), float3(0.0014, 0.0100, 0.0185), open);
    float3 pass    = exp(-absorb * (through + below / max(lit, 0.35)));
    float3 color   = behind.SampleLevel(linear_clamp, there, 0).rgb * pass;
    if (lit > 0 && below < 14 && below > 0.02 && footprint < 1.5) {
        float2 q = float2(dot(bottom, east), dot(bottom, north)) + water.pattern.xy;
        q += float2(dot(sun, east), dot(sun, north)) * below * 0.6;
        float share = dot(light.sun, 1.0) * lit / max(dot(light.sun * lit + light.sky, 1.0), 1e-4);
        float net = gathered(q, below, footprint) - 1;
        color *= 1 + net * share * saturate(below * 2.5) * exp(-below * 0.16) * saturate(1.5 - footprint);
    }
    // Light the water itself sends back. Thin crests glow against the sun.
    float  glow = pow(saturate(dot(-view, normalize(sun - up * dot(sun, up) + up * 0.15))), 4) * saturate(i.flat.w * 0.9 + 0.15) * open;
    float3 inside = lerp(0.8, 1.2, gust) * (light.sun * (lit + 1.6 * glow) + light.sky) * scatter * (1 - exp(-absorb * through * 1.5));
    // Bubbles below foam and rapids make it milky.
    inside += (light.sun * lit + light.sky) * float3(0.030, 0.060, 0.058) * saturate(rough * 1.3 + foam.x * 0.5) * saturate(below);
    color = (color + inside) * (1 - fresnel);

    // The sky, and the land in front of it.
    float3 r = reflect(-view, n);
    float  lift = dot(r, up);
    r = normalize(r + up * (max(0, 0.02 - lift) + max(0, -lift) + sigma * 0.5));
    float3 mirror = sky_light(r);
    [branch] if (fresnel > 0.05 && foam.x < 0.9) {
        float4 hit = mirrored(i.world, r, noise);
        mirror = lerp(mirror, hit.rgb, hit.w * smoothstep(0.05, 0.08, fresnel));
    }
    color += mirror * fresnel;

    // The sun: a smooth streak, broken up into single sparks near by.
    float3 h = normalize(view + sun);
    float  nl = saturate(dot(n, sun));
    float  shine = nl * ggx(saturate(dot(n, h)), nl, nv, clamp(spread, 6e-5, 0.25)) * (0.02 + 0.98 * pow(1 - saturate(dot(view, h)), 5));
    {
        float  size = 0.04 * exp2(ceil(log2(max(footprint * 1.6 / 0.04, 1))));
        uint   dice = scramble(uint2(int2(floor(pattern / size))));
        float  turn = frac(float(dice & 0xffffu) / 65535 + water.east.w * (0.35 + float(dice >> 24) / 255));
        shine *= lerp(1, smoothstep(0.90, 0.97, turn) * smoothstep(1, 0.97, turn) * 28, 0.55 * saturate(1.3 - footprint * 0.6));
    }
    color += light.sun * shine;

    // Foam is as bright as snow and has a relief of its own.
    float  cover = saturate(foam.x) * saturate(depth * 5);
    float3 white = (light.sun * (0.35 * lit + 0.65 * nl) + light.sky) * (lerp(0.34, 0.86, sqrt(saturate(foam.y))) / PI);
    color = lerp(color, white, cover * 0.94);

    // No hard line where the water ends.
    return float4(lerp(behind.SampleLevel(linear_clamp, here, 0).rgb, color, saturate(depth * 9)), 1);
}

// ---------------------------------------------------------------- waterfalls

static const int   FALL_ACROSS = 20;
static const int   FALL_DOWN   = 40;
static const int   FALL_SHEETS = 3;
static const int   MIST_PUFFS  = 28;
static const float GRAVITY     = 9.81;
static const float RUN_UP      = 10;  // m of river before the edge that the sheets cover

static const int2 CORNERS[6] = {int2(0, 0), int2(1, 0), int2(0, 1), int2(1, 0), int2(1, 1), int2(0, 1)};

struct Fall_Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;
    float4 place    : TEXCOORD1; // x: metres across, y: seconds since the edge, z: share of the way down, w: -1 to 1 across
    nointerpolation float3 up   : TEXCOORD2;
    nointerpolation float2 kind : TEXCOORD3; // sheet, something that differs between falls
};

// Water that leaves the edge flies freely: every sheet is thrown a little
// farther than the one behind it.
[shader("vertex")]
Fall_Varyings fall_vertex(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Fall f = falls[instance / FALL_SHEETS];
    int  sheet = int(instance % FALL_SHEETS);
    int2 cell = int2(int(vertex / 6) % FALL_ACROSS, int(vertex / 6) / FALL_ACROSS) + CORNERS[vertex % 6];
    float u = float(cell.x) / float(FALL_ACROSS) * 2 - 1, v = float(cell.y) / float(FALL_DOWN);
    float3 up = f.up.xyz, way = f.way.xyz, side = cross(up, way);
    float  across = u * f.edge.w * 0.5;
    float  uneven = foam_map.SampleLevel(tiling, float2(across / 23 + sheet * 0.31, f.up.w), 2).a - 0.5;
    float  throw_ = 2.6 + 1.0 * sheet + 3.5 * uneven;
    float  ahead = RUN_UP / 4, total = sqrt(2 * (f.way.w + 1) / GRAVITY);
    float  t = lerp(-ahead, total, v), air = max(t, 0);
    float  along = t < 0 ? t * 4 : throw_ * air;
    float3 world = f.edge.xyz + way * (along + 0.6) + side * across * (0.96 + 0.05 * air)
                 + up * (0.12 + 0.10 * sheet - 0.5 * GRAVITY * air * air);
    Fall_Varyings o;
    o.position = mul(frame.view_proj, float4(world, 1));
    o.world = world;
    o.place = float4(across, t, saturate(air / total), u);
    o.up = up;
    o.kind = float2(sheet, f.up.w);
    return o;
}

[shader("fragment")]
float4 fall_fragment(Fall_Varyings i) : SV_Target {
    // The pattern falls with the water, so it stretches as the water speeds up.
    float  t = i.place.y - water.east.w, x = i.place.x + i.kind.y * 7, sheet = i.kind.x, v = i.place.z;
    float2 a = float2(x / 9 + sheet * 0.37, t * 0.21), b = float2(x / 3.1 + sheet * 0.71, t * 0.47);
    float  strands = foam_map.Sample(tiling, a).g * 0.55 + foam_map.Sample(tiling, b).g * 0.45;
    float  drops = foam_map.Sample(tiling, float2(x / 2.3, t * 1.3 + sheet * 0.3)).r;
    // Solid at the edge, torn into strands and drops farther down.
    float  hole = lerp(0.16, 0.44, smoothstep(0, 0.7, v)) + 0.09 * sheet + 0.5 * pow(abs(i.place.w), 6);
    float  body = strands + (drops - 0.5) * 0.35 * v;
    float  alpha = smoothstep(hole - 0.10, hole + 0.22, body) * lerp(0.75, 0.95, v);
    alpha *= smoothstep(-RUN_UP / 4, -1.0, i.place.y) * (1 - smoothstep(0.9, 1, v) * 0.6) * (1 - smoothstep(0.9, 1, abs(i.place.w)));
    if (alpha < 0.004) discard;

    Light  light = light_at(i.world, i.up, i.position.xy);
    float3 face = normalize(cross(ddx(i.world), ddy(i.world)));
    if (dot(face, i.world) > 0) face = -face;
    // Drops scatter light through the sheet, so its back is bright as well.
    float  sun = 0.45 + 0.35 * saturate(dot(face, frame.sun_dir.xyz)) + 0.2 * saturate(dot(face, -frame.sun_dir.xyz));
    float  relief = lerp(0.50, 1, saturate((body - hole) * 1.6 + 0.15));
    float3 color = (light.sun * sun * relief + light.sky * lerp(0.7, 1, relief)) * (0.82 / PI);
    // Still clear and green where it bends over the edge.
    color *= lerp(float3(0.42, 0.62, 0.62), float3(1), saturate(v * 6 + body - 0.35));
    return float4(color, alpha);
}

struct Mist_Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;
    float2 uv       : TEXCOORD1;
    nointerpolation float3 up    : TEXCOORD2;
    nointerpolation float4 shape : TEXCOORD3; // place in the picture, strength, size
};

// Spray that rises where the water lands.
[shader("vertex")]
Mist_Varyings mist_vertex(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Fall  f = falls[instance / MIST_PUFFS];
    uint  dice = scramble(uint2(instance % MIST_PUFFS, uint(f.up.w * 1024)));
    float4 r = float4(dice & 255u, (dice >> 8) & 255u, (dice >> 16) & 255u, dice >> 24) / 255.0;
    float life = frac(water.east.w / lerp(5.0, 8.0, r.x) + r.y);
    float high = f.way.w, size = lerp(2.0, 5.0 + 0.20 * high, sqrt(life)) * lerp(0.7, 1.2, r.w);
    float3 up = f.up.xyz, way = f.way.xyz, side = cross(up, way);
    float3 center = f.edge.xyz - up * (high - 0.3)
        + way * (2.6 * sqrt(2 * high / GRAVITY) + (r.w - 0.4) * 5 + life * 7)
        + side * ((r.z - 0.5) * f.edge.w * (1 + 0.4 * life))
        + up * (size * 0.35 + life * (2 + 0.16 * high));
    float2 corner = float2(CORNERS[vertex % 6]) * 2 - 1;
    Mist_Varyings o;
    o.world = center + (normalize(frame.ray_x.xyz) * corner.x + normalize(frame.ray_y.xyz) * corner.y) * size;
    o.position = mul(frame.view_proj, float4(o.world, 1));
    o.uv = corner;
    o.up = up;
    o.shape = float4(r.xy * 7 + r.zw, smoothstep(0, 0.15, life) * pow(1 - life, 1.5) * 0.5, size);
    return o;
}

[shader("fragment")]
float4 mist_fragment(Mist_Varyings i) : SV_Target {
    float  round = saturate(1 - dot(i.uv, i.uv));
    float2 q = i.uv * 0.16 + i.shape.xy;
    float  cloud = foam_map.Sample(tiling, q).a + 0.35 * (foam_map.Sample(tiling, q * 2.7 + 0.3).g - 0.5);
    float  alpha = i.shape.z * round * smoothstep(0.25, 0.75, cloud * (0.55 + 0.65 * round));
    // Fades where it meets the ground and in front of the eye.
    float  mine = dot(i.world, frame.ray_z.xyz);
    alpha *= saturate((ground_distance(i.position.xy / float2(frame.size.xy)) - mine) / (i.shape.w * 0.6)) * saturate(mine / (i.shape.w * 1.2) - 0.15);
    if (alpha < 0.003) discard;
    Light light = light_at(i.world, i.up, i.position.xy);
    float forward = pow(saturate(dot(normalize(i.world), frame.sun_dir.xyz)), 6);
    return float4((light.sun * (0.5 + 1.5 * forward) + light.sky) * (0.8 / PI), alpha);
}
