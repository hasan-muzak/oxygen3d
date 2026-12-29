// The surface of seas, lakes and rivers. Drawn over finished ground: what the
// water lets through stays, the light it reflects and scatters is added.
#include "atmosphere_common.slang"
#include "terrain_vertex.slang"
#include "water_common.slang"
#if SHADOWS
#include "shadow_common.slang"
#endif

ConstantBuffer<Frame>     frame;
StructuredBuffer<Patch>   patches;
ConstantBuffer<Water>     water;
#if SHADOWS
ConstantBuffer<Shadows>   shadows;
#endif
Texture2DArray<float4>    heights;
Texture2DArray<float4>    levels;
Texture2DArray<float4>    flows;
Texture2DArray<float4>    waves;
Texture2DArray<float4>    slopes;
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
    float3 world = q.center.xyz + s.offset * q.angles.w + s.up * level;

    Varyings o;
    o.flat.xy = float2(dot(world, water.east.xyz), dot(world, water.north.xyz));
    o.flow = float4(flow.xy * (255.0 / 127.5) - 1, flow.zw);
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

// Bubbles: distance to the nearest of scattered points. `per_metre` must be a
// power of two, so that the pattern closes after PATTERN metres.
float cells(float2 p, float per_metre) {
    p *= per_metre;
    uint wrap = uint(PATTERN * per_metre) - 1;
    float2 fl = floor(p);
    p -= fl;
    float nearest = 1;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        uint h = scramble(uint2(int2(fl) + int2(x, y)) & wrap);
        float2 d = float2(x, y) + float2(h & 1023u, (h >> 10) & 1023u) / 1023.0 - p;
        nearest = min(nearest, dot(d, d));
    }
    return sqrt(nearest);
}

// How much of the water foam hides, for an amount from 0 to 1.
float foam_cover(float2 p, float amount, float footprint) {
    float bubbles = 0.55 * cells(p, 0.5) + 0.30 * cells(p + 17.3, 2) + 0.15 * cells(p + 5.1, 8);
    float limit = lerp(0.85, 0.12, amount);
    // Far away only the average is left.
    float blur = saturate(footprint * 1.2 - 0.1);
    return smoothstep(limit - 0.16 - 0.2 * blur, limit + 0.16 + 0.2 * blur, lerp(bubbles, 0.42, blur));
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

struct Output {
    [[vk::location(0), vk::index(0)]] float4 light : SV_Target0;
    [[vk::location(0), vk::index(1)]] float4 pass  : SV_Target1;
};

[shader("fragment")]
Output fragment_main(Varyings i) {
    float depth = i.flat.z;
    if (depth <= 0) discard;
    float3 up = normalize(i.up), view = -normalize(i.world), sun = frame.sun_dir.xyz;
    float3 east = water.east.xyz, north = water.north.xyz;
    float2 p = i.flat.xy, dx = ddx(p), dy = ddy(p);
    float  footprint = max(length(dx), length(dy));
    float  open = i.flow.w; // 1 at sea

    Surface s = {float2(0), float2(0), 0};
    float  calm = saturate(depth / 2.5) * 0.75 + 0.25;
    float2 run = float2(i.flow.x, -i.flow.y); // east and north
    float  speed = length(run), rough = i.flow.z;
    float2 pattern = water.pattern.xy + p;
    float  foam;
    [branch] if (speed > 0.03) {
        // Rivers carry the small waves along. Two copies start over in turns,
        // each while the other one is seen.
        float churn = 0.35 + 2.2 * rough;
        run *= 7;
        float t = water.east.w / 2.5;
        float bubbles = 0;
        for (int k = 0; k < 2; k++) {
            float phase = frac(t + 0.5 * k), weight = 1 - abs(2 * phase - 1);
            float2 back = run * ((phase - 0.5) * 2.5) - floor(t + 0.5 * k) * float2(3.71, 5.17);
            Surface a = {float2(0), float2(0), 0};
            add_waves(a, 1, p - back, dx, dy, 0.5 * churn);
            add_waves(a, 2, p - back, dx, dy, churn);
            s.slope += a.slope * weight;
            s.variance += a.variance * weight;
            // White water is drawn out along the current.
            float amount = saturate(rough * 1.15 - 0.12);
            if (amount > 0) {
                float2 q = pattern - back;
                bubbles += weight * (foam_cover(q, amount, footprint) + foam_cover(q + run * 0.12, amount, footprint)) * 0.5;
            }
        }
        foam = bubbles;
    } else {
        for (int k = 0; k < WAVE_CASCADES; k++) add_waves(s, k, p, dx, dy, open * calm);
        foam = saturate(s.foam);
        // Swash: bands that run up the shore.
        float band = 0.5 + 0.5 * sin(depth * 4.5 + water.east.w * 0.9 + 2 * sin(dot(pattern, float2(0.049087, 0.073631))));
        float shore = smoothstep(1.6, 0.1, depth) * (0.35 + 0.65 * band) * saturate(open * 1.4);
        foam = foam_cover(pattern, saturate(foam * 0.8 + shore), footprint) * saturate(foam * 3 + shore * 2);
    }

    float3 n = normalize(up - east * s.slope.x - north * s.slope.y);
    // On waterfalls the surface itself is steep.
    float3 flat = normalize(cross(ddx(i.world), ddy(i.world)));
    if (dot(flat, up) < 0) flat = -flat;
    float fall = smoothstep(0.98, 0.85, dot(flat, up)) * step(0.03, speed);
    n = normalize(lerp(n, normalize(flat + n - up), fall));
    float nv = dot(n, view);
    if (nv < 0.02) { n = normalize(n + view * (0.02 - nv)); nv = 0.02; }

    float  spread = s.variance.x + s.variance.y;
    float  a2 = clamp(spread, 1e-5, 0.25); // GGX roughness^4
    float  sigma = sqrt(0.5 * spread);
    float  fresnel = 0.02 + 0.98 * pow(1 - nv, 5 * exp(-2.69 * sigma)) / (1 + 22.7 * pow(sigma, 1.5));

    float3 sun_light = frame.sun_color.rgb, sky_light = frame.sun_color.rgb * 0.05, mirror = float3(0.02, 0.03, 0.05);
#if ATMOSPHERE
    {
        float bottom = frame.planet.x * 1e-3, top = bottom + frame.planet.y * 1e-3;
        float3 at = up * (bottom + 0.01 + max(0, length(i.world - frame.ground_center.xyz) * 1e-3 - bottom));
        sun_light *= sun_transmittance(transmittance, linear_clamp, at, sun, bottom, top);
        float3 ms = multi_scatter(multi, linear_clamp, at, sun, bottom, top);
        sky_light = frame.sun_color.rgb * ms * PI * 2.6;
        // Rough water mirrors a higher part of the sky.
        float3 r = reflect(-view, n);
        float  lift = dot(r, up);
        r = normalize(r + up * (max(0, 0.03 - lift) + max(0, -lift) + sigma * 0.6));
        float radius = max(bottom + frame.up.w * 1e-3, bottom + 0.002);
        mirror = frame.sun_color.rgb * sky.SampleLevel(linear_clamp, sky_uv(r, frame.up.xyz, sun, radius, bottom), 0).rgb;
    }
#endif
    float lit = saturate(dot(up, sun));
#if SHADOWS
    if (lit > 0) {
        float noise = pixel_noise(i.position.xy, frame.size.z);
        sun_light *= sun_shadow(shadow_map, shadow_range, shadows, i.world, up, sun, noise);
    }
#endif

    // Light on its way to the bottom and back. Rivers and lakes carry more silt.
    float3 absorb = lerp(float3(0.40, 0.17, 0.21), float3(0.36, 0.075, 0.055), open);
    float3 body   = lerp(float3(0.012, 0.034, 0.028), float3(0.003, 0.022, 0.034), open);
    float  slant  = sqrt(1 - (1 - nv * nv) / 1.77);
    float3 pass   = exp(-absorb * depth * (1 / slant + 1.25)) * (1 - fresnel);
    float3 down   = sun_light * lit + sky_light;
    // Thin crests glow against the sun.
    float  glow = saturate(i.flat.w * 0.8 + 0.2) * pow(saturate(dot(-view, normalize(sun - up * dot(sun, up) + up * 0.2))), 3);
    float3 color  = (down * body / PI) * (1 - exp(-absorb * depth * 2)) * (1 - fresnel) * (1 + 2.5 * glow * open);

    float3 h = normalize(view + sun);
    float  nl = saturate(dot(n, sun));
    color += mirror * fresnel;
    color += sun_light * nl * ggx(saturate(dot(n, h)), nl, nv, max(a2, 4e-5)) * (0.02 + 0.98 * pow(1 - saturate(dot(view, h)), 5));

    // Foam is as bright as snow; it thins out at the very edge of the water.
    foam = saturate(foam) * saturate(depth * 6);
    color = lerp(color, (sun_light * saturate(dot(n, sun) * 0.6 + 0.4 * lit) + sky_light) * ((0.55 + 0.25 * foam) / PI), foam);
    pass *= 1 - foam;

    // No hard line where the water ends.
    float edge = saturate(depth * 12);
    Output o;
    o.light = float4(color * edge, 1);
    o.pass = float4(lerp(float3(1), pass, edge), 1);
    return o;
}
