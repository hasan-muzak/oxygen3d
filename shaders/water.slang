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
Texture2D<float4>         rapids;    // waves of fast water, see make_rapids
Texture2D<float4>         fall_map;  // falling water, see make_fall_map
Texture2D<float4>         current;   // see current.slang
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
    float  pool     : TEXCOORD4;  // 1 right below a waterfall, 0.5 beside its edge, else 0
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
    float  quad = 2 * q.angles.z * q.angles.w / float(QUADS) * (1 + s.morph);
    float3 world = q.center.xyz + s.offset * q.angles.w + s.up * level;
    // The map is too coarse for the edge of a waterfall: the upper water keeps
    // its height up to there, the pool begins right behind.
    float  pool = 0;
    if (depth > -60 && quad < 30) for (int f = int(water.pattern.z) - 1; f >= 0; f--) {
        // The nearest are the last ones.
        if (length(falls[f].edge.xyz) > length(world) + 120) break;
        float3 from = world - falls[f].edge.xyz;
        float  out_ = dot(from, falls[f].way.xyz), across = dot(from, cross(falls[f].up.xyz, falls[f].way.xyz));
        if (abs(out_) > 14 || abs(across) > falls[f].edge.w || abs(dot(from, falls[f].up.xyz)) > falls[f].way.w + 5) continue;
        float edge = level - dot(from, falls[f].up.xyz);
        bool  beside = out_ < 0 && abs(across) > falls[f].edge.w * 0.58;
        float to = beside ? level : out_ < 0 ? max(level, edge) : min(level, edge - falls[f].way.w);
        world += s.up * (to - level);
        level = to;
        depth = level - ground;
        pool = beside ? 0.5 : out_ < 0 ? 0 : 1;
    }

    Varyings o;
    o.flat.xy = float2(dot(world, water.east.xyz), dot(world, water.north.xyz));
    o.flow = float4(flow.xy * (255.0 / 127.5) - 1, flow.zw);
    // Waves that the triangles can hold; the mips have lost the shorter ones.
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
    if (depth > 0 && quad < 8 && o.flow.z > 0.12)
        move.z += standing_height(depth, o.flow.z, length(o.flow.xy) * RUN)
            * standing_waves(rapids, tiling, water.pattern.xy + o.flat.xy, float2(o.flow.x, -o.flow.y), water.east.w, log2(max(quad * 8, 1))).x;
    world += water.east.xyz * move.x + water.north.xyz * move.y + s.up * move.z;
    o.flat.zw = float2(depth, move.z);
    o.world = world;
    o.up = s.up;
    o.pool = pool;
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
float2 foam_shape(float v, float amount, float footprint) {
    float soft = 0.10 + 0.4 * saturate(footprint * 0.8);
    v = lerp(v, 0.5, saturate(footprint * 0.4 - 0.1));
    return float2(smoothstep(1 - amount - soft, 1 - amount + soft, v) * smoothstep(0, 0.12, amount), saturate((v - 1 + amount) * 1.6));
}

float foam_value(float2 p, float2 dx, float2 dy) {
    return foam_map.SampleGrad(tiling, p / 16, dx / 16, dy / 16).r * 0.62 + foam_map.SampleGrad(tiling, p.yx / 4, dx.yx / 4, dy.yx / 4).r * 0.38;
}

float2 foam_cover(float2 p, float amount, float2 dx, float2 dy) {
    return foam_shape(foam_value(p, dx, dy), amount, max(length(dx), length(dy)));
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
    if (i.pool > 0.001 && i.pool < 0.999 && dot(face, up) < 0.85) discard;
    float  noise = pixel_noise(i.position.xy, frame.size.z);

    Surface s = {float2(0), float2(0), 0};
    float2 pattern = water.pattern.xy + p;
    // Gusts roughen some places and leave others smooth.
    float  gust = foam_map.SampleGrad(tiling, pattern / 256 + water.east.w * float2(-0.002, 0.004), dx / 256, dy / 256).a;
    gust = smoothstep(0.25, 0.75, gust);
    float2 foam = 0;
    float  relief = 0; // height of the foam itself (m)
    float  air = 0; // bubbles in the water
    [branch] if (speed > 0.03) {
        // How it runs near by comes from current.slang, farther off from the map.
        float  near = smoothstep(124, 96, max(abs(p.x), abs(p.y)));
        float2 moved = pattern - run * RUN * water.pattern.w;
        float4 now = current.SampleGrad(tiling, moved / PATTERN, dx / PATTERN, dy / PATTERN);
        now = lerp(float4(smoothstep(0.2, 0.9, rough) * 0.45, rough * 0.4, run * RUN), now, near);
        run = now.zw;
        air = now.y;

        // Waves that stand still.
        float high = standing_height(depth, rough, length(i.flow.xy) * RUN), lod = log2(max(footprint * 8, 1));
        if (high > 0.01) s.slope += high * standing_waves(rapids, tiling, pattern, run, water.east.w, lod).yz * smoothstep(3, 0.5, footprint);

        // Ripples and foam that the water carries along. Two copies start over
        // in turns, each while the other one is seen, and not everywhere at once.
        const float LASTS = 1.6;
        float t = water.east.w / LASTS + foam_map.SampleGrad(tiling, pattern / 96, dx / 96, dy / 96).a * 1.5;
        float chop = 0.035 + 0.13 * smoothstep(0.1, 0.7, rough) + 0.10 * saturate(air * 1.4);
        float value = 0, power = 0;
        for (int k = 0; k < 2; k++) {
            float  phase = frac(t + 0.5 * k), weight = 1 - abs(2 * phase - 1);
            float2 back = run * ((phase - 0.5) * LASTS) - floor(t + 0.5 * k) * float2(3.71, 5.17);
            float2 q = pattern - back;
            s.slope += weight * chop * (rapids.SampleGrad(tiling, q / 19, dx / 19, dy / 19).yz / 19
                + 0.35 * rapids.SampleGrad(tiling, q.yx / 7, dx.yx / 7, dy.yx / 7).zy / 7);
            float  size = water.offset[2].z, strength = 0.25 + 0.9 * rough;
            float4 ripple = slopes.SampleGrad(tiling, float3((water.offset[2].xy + p - back) / size, 2), dx / size, dy / size);
            s.slope += ripple.xy * strength * weight;
            s.variance += max(ripple.zw - ripple.xy * ripple.xy, 0) * strength * strength * weight;
            value += weight * (foam_value(q, dx, dy) - 0.5);
            power += weight * weight;
        }
        s.variance += chop * chop * lerp(0.12, 0.5, saturate(footprint - 0.3));
        // A mix of two copies is duller than one.
        value = 0.5 + value / sqrt(power);
        float bank = smoothstep(0.55, 0.05, depth) * saturate(length(run) * 0.3) * (0.2 + 0.4 * rough);
        // Even thick foam keeps holes.
        float amount = saturate(now.x + bank * (1 - now.x));
        amount = amount * (1.12 - 0.34 * amount);
        foam = foam_shape(value, amount, footprint);
        relief = value * 0.16 * foam.x * smoothstep(1.0, 0.2, footprint);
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
    inside += (light.sun * lit + light.sky) * float3(0.022, 0.046, 0.045) * saturate(air * 1.5 + foam.x * 0.3) * saturate(below);
    color = (color + inside) * (1 - fresnel);

    // The sky, and the land in front of it.
    float3 r = reflect(-view, n);
    float  lift = dot(r, up);
    r = normalize(r + up * (max(0, 0.02 - lift) + max(0, -lift) + sigma * 0.5));
    float3 mirror = sky_light(r);
    // Banks hide the low sky from a river, on the picture or not.
    if (speed > 0.03) mirror = lerp(dot(mirror, 0.33) * float3(0.42, 0.40, 0.34), mirror, smoothstep(0.1, 0.8, lift));
    // Rough water shows no clear picture, so only its flat angles are worth it.
    float  worth = lerp(0.05, 0.14, smoothstep(0.1, 0.5, rough));
    [branch] if (fresnel > worth && foam.x < 0.8) {
        float4 hit = mirrored(i.world, r, noise);
        mirror = lerp(mirror, hit.rgb, hit.w * smoothstep(worth, worth * 1.6, fresnel));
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
    if (speed > 0.03) {
        float3 a = ddx(i.world), b = ddy(i.world), sx = cross(b, n), sy = cross(n, a);
        float  area = dot(a, sx);
        float3 bumpy = normalize(abs(area) * n - sign(area) * (ddx(relief) * sx + ddy(relief) * sy));
        nl = saturate(dot(bumpy, sun));
    }
    float  cover = saturate(foam.x) * saturate(depth * 5);
    float3 white = (light.sun * (0.35 * lit + 0.65 * nl) + light.sky) * (lerp(0.34, 0.86, sqrt(saturate(foam.y))) / PI);
    color = lerp(color, white, cover * 0.94);

    // No hard line where the water ends.
    return float4(lerp(behind.SampleLevel(linear_clamp, here, 0).rgb, color, saturate(depth * 9)), 1);
}

// ---------------------------------------------------------------- waterfalls

static const int   FALL_ACROSS = 24;
static const int   FALL_DOWN   = 40;
static const int   FALL_SHEETS = 2;
static const float RUN_UP      = 4;  // m of river before the edge that the sheets cover
static const int   CLUMPS      = 90;  // torn off the sheets, falling
static const int   SPLASHES    = 80;  // thrown up where they land
static const int   PUFFS       = 46;  // of mist
static const int   SPRAY       = CLUMPS + SPLASHES + PUFFS;

static const int2 CORNERS[6] = {int2(0, 0), int2(1, 0), int2(0, 1), int2(1, 0), int2(1, 1), int2(0, 1)};

struct Fall_Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;
    float4 place    : TEXCOORD1; // x: metres across, y: seconds since the edge, z: share of the way down, w: -1 to 1 across
    nointerpolation float3 up   : TEXCOORD2;
    nointerpolation float3 side : TEXCOORD3;
    nointerpolation float4 kind : TEXCOORD4; // sheet, something that differs between falls, width, seconds to the pool
};

// Rock parts the water into chutes that keep their place. From -0.5 to 0.5.
float chute(float across, float seed, float down) {
    return foam_map.SampleLevel(tiling, float2(across / 41 + seed * 0.37, seed + down * 0.05), 1).a * 0.6
         + foam_map.SampleLevel(tiling, float2(across / 15 + seed * 0.71, seed + down * 0.10), 1).a * 0.4 - 0.5;
}

// The bed ends in teeth, not in a ruler's line.
float edge_shift(float across, float seed) {
    return (foam_map.SampleLevel(tiling, float2(across / 30 + seed, seed * 0.3), 1).a - 0.5) * 5;
}

[shader("vertex")]
Fall_Varyings fall_vertex(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Fall f = falls[instance / FALL_SHEETS];
    int  sheet = int(instance % FALL_SHEETS);
    int2 cell = int2(int(vertex / 6) % FALL_ACROSS, int(vertex / 6) / FALL_ACROSS) + CORNERS[vertex % 6];
    float u = float(cell.x) / float(FALL_ACROSS) * 2 - 1, v = float(cell.y) / float(FALL_DOWN);
    float3 up = f.up.xyz, way = f.way.xyz, side = cross(up, way);
    float  across = u * f.edge.w * 0.62, seed = f.up.w;
    float  total = fall_time(f.way.w + 0.5), ahead = RUN_UP / THROW;
    float  t = lerp(-ahead, total, pow(v, 0.8)), air = max(t, 0);
    float  part = chute(across, seed, 0);
    float2 at = fallen(air, THROW * (0.65 + 0.45 * sheet) + 5 * part);
    // The surface bulges where more water comes down.
    float  bulge = (fall_map.SampleLevel(tiling, float2(across / 13 + sheet * 0.37, (t - water.east.w) / 2.6), 4).r - 0.5) * min(air, 1.5) * 1.3;
    float3 world = f.edge.xyz + way * (at.x + bulge + min(t, 0) * THROW + 0.5 + edge_shift(across, seed))
                 + side * across * (0.95 + 0.04 * air)
                 + up * (0.06 + 0.05 * sheet - at.y);
    Fall_Varyings o;
    o.position = mul(frame.view_proj, float4(world, 1));
    o.world = world;
    o.place = float4(across, t, saturate(air / total), u);
    o.up = up;
    o.side = side;
    o.kind = float4(sheet, seed, f.edge.w, total);
    return o;
}

// How much water comes down at a place of a sheet. The pattern falls with the
// water, so it stretches as the water speeds up.
float falling(float2 at, float sheet) {
    float2 a = float2(at.x / 13 + sheet * 0.37, at.y / 2.6), b = float2(at.x / 5.3 + sheet * 0.71, at.y / 1.7 + 0.4);
    return fall_map.Sample(tiling, a).r * 0.62 + fall_map.Sample(tiling, b).r * 0.38;
}

[shader("fragment")]
float4 fall_fragment(Fall_Varyings i) : SV_Target {
    float  t = i.place.y, x = i.place.x, sheet = i.kind.x, v = i.place.z, seed = i.kind.y;
    // Strands sway on their way down.
    x += (foam_map.Sample(tiling, float2(x / 37 + seed, (t - water.east.w) / 9)).a - 0.5) * 2.2 * smoothstep(0, 1.5, t);
    float2 at = float2(x + seed * 7, t - water.east.w);
    float  thick = falling(at, sheet);
    float  grain = fall_map.Sample(tiling, float2(at.x / 3.1, at.y / 0.9 + sheet * 0.3)).g;
    // Solid at the edge, torn farther down, and thin where the rock parts it.
    float  part = chute(i.place.x, seed, v);
    float  ragged = foam_map.Sample(tiling, float2(seed + sheet * 0.3 + sign(i.place.w) * 0.23, (t - water.east.w * 0.4) * 0.16)).a;
    float  torn = smoothstep(0.02, 0.75, v);
    float  need = lerp(-0.30, 0.38 + 0.12 * sheet, torn) - part * lerp(0.5, 2.6, torn)
                + 1.5 * smoothstep(lerp(0.90, 0.48 + 0.42 * ragged, torn), 1.02, abs(i.place.w));
    float  body = thick + (grain - 0.5) * lerp(0.15, 0.55, torn) - need;
    float  alpha = smoothstep(0, 0.42, body) * lerp(0.95, 0.88, torn);
    alpha *= smoothstep(-RUN_UP / THROW, 0.1, t) * smoothstep(1, 0.93, v);
    // No line where it touches rock.
    float  mine = dot(i.world, frame.ray_z.xyz);
    alpha *= saturate((ground_distance(i.position.xy / float2(frame.size.xy)) - mine) * 0.8 + 0.1);
    if (alpha < 0.004) discard;

    Light  light = light_at(i.world, i.up, i.position.xy);
    float3 sun = frame.sun_dir.xyz;
    float3 face = normalize(cross(ddx(i.world), ddy(i.world)));
    if (dot(face, i.world) > 0) face = -face;
    // Clumps have a round side, and those towards the light shade the others.
    float  right = falling(at + float2(0.45, 0), sheet), left = falling(at - float2(0.45, 0), sheet), over = falling(at - float2(0, 0.10), sheet);
    float3 round = normalize(face + i.side * (left - right) * 1.5 + i.up * (thick - over) * 1.1);
    float  toward = dot(sun, i.side) > 0 ? right : left;
    float  shade = exp(-2.6 * max(0, max(toward, over) - thick + 0.05));
    float  hollow = lerp(0.42, 1, smoothstep(0.15, 0.75, thick + (grain - 0.5) * 0.4)) * lerp(0.72, 1, sheet / float(FALL_SHEETS - 1));
    // Drops scatter light through the sheet, so its back is bright as well.
    float  lit = 0.30 + 0.62 * saturate(dot(round, sun) * 0.75 + 0.25) + 0.25 * saturate(-dot(face, sun));
    float3 color = (light.sun * lit * shade * lerp(0.6, 1, hollow) + light.sky * (0.65 + 0.35 * dot(round, i.up)) * hollow) * (0.86 / PI);
    // Still clear and green where it bends over the edge, and where it is thin.
    float  white = saturate(smoothstep(0.0, 0.16, v) * 0.75 + smoothstep(0.45, 0.9, thick) * smoothstep(-0.5, 0.6, t));
    color *= lerp(float3(0.07, 0.19, 0.20), lerp(float3(0.74, 0.86, 0.90), float3(1), saturate(body * 1.6)), white);
    return float4(color, alpha);
}

struct Spray_Varyings {
    float4 position : SV_Position;
    float3 world    : TEXCOORD0;
    float3 uv       : TEXCOORD1; // z: height above the pool (m)
    nointerpolation float3 up    : TEXCOORD2;
    nointerpolation float4 shape : TEXCOORD3; // place in the picture, strength, size
    nointerpolation float  kind  : TEXCOORD4; // 0 mist to 1 drops
    nointerpolation float3 sun   : TEXCOORD5;
    nointerpolation float3 sky   : TEXCOORD6;
};

// Clumps that fall in front of the sheets, drops that jump up from the pool and
// the mist that drifts away from it.
[shader("vertex")]
Spray_Varyings spray_vertex(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    Fall  f = falls[instance / SPRAY];
    int   i = int(instance % SPRAY);
    float seed = f.up.w, high = f.way.w, total = fall_time(high);
    uint  dice = scramble(uint2(uint(i), uint(seed * 1024)));
    float4 r = float4(dice & 255u, (dice >> 8) & 255u, (dice >> 16) & 255u, dice >> 24) / 255.0;
    float3 up = f.up.xyz, way = f.way.xyz, side = cross(up, way);
    float2 land = fallen(total, THROW);
    float  across = (r.z - 0.5) * f.edge.w * 0.9, part = chute(across, seed, 0.5);
    float  round_, life, size, strength, kind, above;
    float3 at, along = up;
    float  stretch = 1;
    if (i < CLUMPS) {
        round_ = water.east.w / total + r.y * 7;
        life = frac(round_);
        float  t = life * total;
        float2 way_down = fallen(t, THROW * (0.9 + 0.6 * r.x) + 5 * part);
        at = f.edge.xyz + way * (way_down.x + 0.6 + edge_shift(across, seed)) + side * across * (1 + 0.05 * t) - up * way_down.y;
        size = lerp(0.35, 1.0 + 1.3 * r.w, life);
        stretch = 1 + 1.6 * tanh(GRAVITY * t / FASTEST);
        strength = 0.40 * smoothstep(0.5, 0.36, abs(r.z - 0.5)) * smoothstep(0.03, 0.3, life) * smoothstep(1, 0.92, life) * smoothstep(-0.22, 0.05, part);
        kind = 0.8;
    } else if (i < CLUMPS + SPLASHES) {
        float lasts = 0.9 + 0.8 * r.x;
        round_ = water.east.w / lasts + r.y * 7;
        life = frac(round_);
        float t = life * lasts, jump = 0.5 * GRAVITY * lasts * (0.8 + 0.3 * r.w);
        at = f.edge.xyz + way * (land.x + 0.5 + edge_shift(across, seed) + 2.6 * part + (r.w * 5 - 1.2) * t) + side * (across + (r.x - 0.5) * 5 * t)
           + up * (jump * t - 0.5 * GRAVITY * t * t - high);
        size = lerp(0.5, 2.0 + 1.0 * r.y, life);
        strength = 0.75 * smoothstep(0, 0.12, life) * pow(1 - life, 0.8);
        kind = 1;
    } else {
        round_ = water.east.w / lerp(6.0, 11.0, r.x) + r.y * 7;
        life = frac(round_);
        size = lerp(2.0, 6.0 + 0.22 * high, sqrt(life)) * lerp(0.7, 1.25, r.w);
        at = f.edge.xyz - up * high + way * (land.x + 1.5 + (r.w - 0.3) * 5 + life * (6 + 0.25 * high))
           + side * (across * (1 + 0.5 * life) + (r.x - 0.5) * 8 * life) + up * (size * 0.30 + life * (1.5 + 0.20 * high));
        strength = 0.42 * smoothstep(0, 0.18, life) * pow(1 - life, 1.4);
        kind = 0;
    }
    float2 corner = float2(CORNERS[vertex % 6]) * 2 - 1;
    float3 right = normalize(frame.ray_x.xyz), upward = normalize(frame.ray_y.xyz);
    if (stretch > 1) { upward = up; right = normalize(cross(at, up)); }
    Spray_Varyings o;
    o.world = at + (right * corner.x + upward * corner.y * stretch) * size;
    o.position = mul(frame.view_proj, float4(o.world, 1));
    o.uv = float3(corner, dot(o.world - f.edge.xyz, up) + high);
    o.up = up;
    // Another piece of the picture every time.
    o.shape = float4(r.xy * 7 + r.zw + floor(round_) * float2(0.37, 0.61), strength, size);
    o.kind = kind;
    Light light = light_at(at, up, float2(instance * 7, 3));
    o.sun = light.sun;
    o.sky = light.sky;
    return o;
}

[shader("fragment")]
float4 spray_fragment(Spray_Varyings i) : SV_Target {
    float  round = saturate(1 - dot(i.uv.xy, i.uv.xy)), drops = i.kind;
    float2 q = i.uv.xy * lerp(0.13, 0.10, drops) + i.shape.xy;
    float  cloud = foam_map.Sample(tiling, q).a * 0.7 + foam_map.Sample(tiling, q * 2.3 + 0.3).g * 0.3;
    float  fine = foam_map.Sample(tiling, i.uv.xy * 0.33 + i.shape.yx).g;
    float  misty = smoothstep(0.20, 0.80, cloud * (0.45 + 0.8 * round)) * round;
    float  sharp = smoothstep(0.38, 0.85, (cloud * 0.6 + fine * 0.55) * (0.35 + 0.9 * round)) * smoothstep(0, 0.25, round);
    float  alpha = i.shape.z * lerp(misty, sharp, drops);
    // Fades where it meets the ground and the pool, and in front of the eye.
    float  mine = dot(i.world, frame.ray_z.xyz), size = i.shape.w;
    alpha *= saturate((ground_distance(i.position.xy / float2(frame.size.xy)) - mine) / (size * lerp(0.7, 0.3, drops)))
           * saturate(mine / (size * 1.5) - 0.2) * smoothstep(-0.2, size * lerp(0.8, 0.3, drops), i.uv.z);
    if (alpha < 0.003) discard;
    float forward = pow(saturate(dot(normalize(i.world), frame.sun_dir.xyz)), 6);
    float shape = lerp(1, 0.62 + 0.5 * cloud + 0.25 * i.uv.y, 0.4 + 0.6 * drops);
    return float4((i.sun * (0.55 + 1.5 * forward) * shape + i.sky * lerp(1, shape, 0.5)) * (0.84 / PI), alpha);
}
