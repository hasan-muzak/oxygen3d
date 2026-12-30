// How much of the sun every pixel sees. Shadows widen with the distance to what casts
// them, as the sun's size demands. Things farther than a set distance, such as mountains, are looked for in a
// coarse map with a wide filter, everything else in the finest map that can hold the penumbra.
#include "lighting_common.slang"
#include "shadow_common.slang"
#if WEATHER
#include "clouds_common.slang"
#include "fog_common.slang"
#endif

ConstantBuffer<Frame>   frame;
ConstantBuffer<Shadows> shadows;
#if WEATHER
ConstantBuffer<Weather> weather;
#endif
Texture2D<float>        depth;
Texture2D<float4>       surface;   // normals of the G-buffer
Texture2DArray<float>   maps;
RWTexture2D<float>      output;
#if WEATHER
Texture3D<float2>       depths;
Texture2DArray<float4>  weather_map;
#endif
SamplerState            linear_clamp;
#if WEATHER
SamplerState            tiling;
#endif

float3 world_at(int2 p) {
    float z = depth.Load(int3(p, 0));
    float2 uv = (float2(p) + 0.5) / float2(frame.size.xy);
    return view_ray(frame, uv) * (frame.view.y / max(z, 1e-12));
}

// The plane the pixel lies on, from its neighbours on the nearer side. Normals of the
// material would let bumps shift the shadow.
float3 flat_normal(int2 p, float3 here) {
    int2 last = int2(frame.size.xy) - 1;
    float3 r = world_at(min(p + int2(1, 0), last)) - here, l = here - world_at(max(p - int2(1, 0), 0));
    float3 d = world_at(min(p + int2(0, 1), last)) - here, u = here - world_at(max(p - int2(0, 1), 0));
    // At the border one neighbour is the pixel itself, which says nothing about the plane.
    float3 x = p.x < last.x && (p.x == 0 || dot(r, r) < dot(l, l)) ? r : l, y = p.y < last.y && (p.y == 0 || dot(d, d) < dot(u, u)) ? d : u;
    float3 n = normalize(cross(y, x));
    return dot(n, here) > 0 ? -n : n;
}

float2 disk(int i, int count, float turn) {
    float a = float(i) * 2.399963229728653 + turn * 2 * PI;
    return sqrt((float(i) + 0.5) / float(count)) * float2(cos(a), sin(a));
}

struct Receiver {
    float3 place;   // in the map
    float2 slope;   // change of z per unit of x and y along the surface
    float  margin;  // z that counts as touching
};

Receiver receive(Cascade c, float3 world, float3 normal, bool leaf, float radius) {
    float nl = dot(normal, frame.sun.xyz), texel = c.info.x;
    float side = sqrt(saturate(1 - nl * nl));
    Receiver r;
    // Step off the surface by about a texel, more where light grazes it.
    float3 p = world + normal * (nl >= 0 ? 1 : -1) * texel * (leaf ? 0.8 : 0.6 + 1.6 * side);
    r.place = cascade_place(c, p);
    r.slope = 0;
    if (!leaf) {
        // Along the plane, dz = -(n.x dx + n.y dy) / n.z in the axes of the map.
        float2 n = float2(dot(c.x.xyz, normal), dot(c.y.xyz, normal)) / dot(c.x.xyz, c.x.xyz);
        r.slope = clamp(-n / max(nl, 0.12) / c.info.y, -8.0 * texel * float(shadows.count.z) / c.info.y, 8.0 * texel * float(shadows.count.z) / c.info.y);
    }
    r.margin = (leaf ? texel + radius * 0.35 : texel * 0.6) / c.info.y + 3e-7;
    return r;
}

// Mean distance to what stands between the pixel and the sun, among things between `near`
// and `far` metres away. x: distance, y: share of the samples that are blocked.
float2 find_blockers(int layer, float3 world, float3 normal, bool leaf, float radius, float near, float far, int count, float turn) {
    Cascade c = shadows.cascades[layer];
    Receiver r = receive(c, world, normal, leaf, radius);
    float width = radius / (c.info.x * float(shadows.count.z));
    float sum = 0, found = 0;
    for (int i = 0; i < count; i++) {
        float2 o = disk(i, count, turn) * width;
        float z = r.place.z + dot(r.slope, o) + r.margin;
        float4 gap = (maps.Gather(linear_clamp, float3(r.place.xy + o, layer)) - z) * c.info.y;
        float4 hit = select(gap > near && gap < far, float4(1), float4(0));
        sum += dot(max(gap, 0), hit);
        found += dot(hit, float4(1));
    }
    return float2(found > 0 ? sum / found : 0, found / (4 * float(count)));
}

float filter_shadow(int layer, float3 world, float3 normal, bool leaf, float radius, float far, int count, float turn) {
    Cascade c = shadows.cascades[layer];
    Receiver r = receive(c, world, normal, leaf, radius);
    float size = float(shadows.count.z);
    float width = max(radius, c.info.x * 0.75) / (c.info.x * size);
    float lit = 0;
    for (int i = 0; i < count; i++) {
        float2 o = disk(i, count, turn) * width, uv = r.place.xy + o;
        float z = r.place.z + dot(r.slope, o) + r.margin;
        float4 gap = (maps.Gather(linear_clamp, float3(uv, layer)) - z) * c.info.y;
        float4 open = select(gap > 0 && gap < far, float4(0), float4(1));
        float2 f = frac(uv * size - 0.5);
        lit += lerp(lerp(open.w, open.z, f.x), lerp(open.x, open.y, f.x), f.y);
    }
    return lit / float(count);
}

// Short shadows from the depth of the picture, for what is too thin or too near for the maps.
float contact_shadow(int2 p, float3 world, float3 normal, float noise) {
    int steps = int(shadows.contact.x);
    if (steps <= 0) return 1;
    float distance = length(world);
    // Farther away, a pixel is no finer than a texel of the maps.
    const float LIMIT = 60;
    float share = saturate(3 - 3 * distance / LIMIT);
    if (share <= 0) return 1;
    float reach = shadows.contact.y * max(distance, 1);
    // Clear of the surface by more pixels where it is seen, or lit, at a low angle.
    float low = min(abs(dot(normal, world)) / distance, abs(dot(normal, frame.sun.xyz)));
    float3 start = world + normal * distance * frame.view.w * (1.5 + 1.5 * (1 - low)), step = frame.sun.xyz * (reach / float(steps));
    float3 x = frame.ray_x.xyz / dot(frame.ray_x.xyz, frame.ray_x.xyz), y = frame.ray_y.xyz / dot(frame.ray_y.xyz, frame.ray_y.xyz);
    float3 forward = normalize(cross(frame.ray_x.xyz, frame.ray_y.xyz));
    forward *= sign(dot(forward, frame.ray_z.xyz));
    for (int i = 0; i < steps; i++) {
        float3 q = start + step * (float(i) + noise);
        float deep = dot(q, forward);
        if (deep <= frame.view.y) break;
        float2 ndc = float2(dot(q, x), dot(q, y)) / deep + frame.jitter.xy;
        if (any(abs(ndc) >= 1)) break;
        int2 at = int2(float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5) * float2(frame.size.xy));
        float behind = deep - frame.view.y / max(depth.Load(int3(at, 0)), 1e-12);
        // Whatever is much nearer than the ray passes in front of it and casts nothing.
        if (behind > deep * frame.view.w * 2 / max(low, 0.1) && behind < reach * 0.35) return lerp(1, smoothstep(0.6, 1, float(i) / float(steps)), share);
    }
    return 1;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void find_sun(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= frame.size.xy)) return;
    int2 p = int2(id.xy);
    if (depth.Load(int3(p, 0)) <= 0) { output[id.xy] = 1; return; }
    float clear = 1;
#if WEATHER
    float3 place = world_at(p);
    clear = cloud_sunlight(weather, frame, depths, tiling, place);
    if (weather.fog.x > 0) clear *= fog_sunlight(fog_of(weather_at(weather, weather_map, linear_clamp, place, GROUND), weather_at(weather, weather_map, linear_clamp, place, SKY)),
                                                 0, dot(frame.up.xyz, frame.sun.xyz));
    if (clear < 0.002) { output[id.xy] = 0; return; }
#endif
    if (shadows.count.w == 0) { output[id.xy] = clear; return; }

    float4 packed = surface.Load(int3(p, 0));
    bool   leaf = uint(packed.w * 3 + 0.5) == LEAF;
    float3 bumpy = from_octahedron(packed.xy * 2 - 1);
    // Nothing to shade where the surface turns away; leaves let light through.
    if (!leaf && dot(bumpy, frame.sun.xyz) <= 0) { output[id.xy] = 0; return; }

    float3 world = world_at(p);
    float3 normal = leaf ? bumpy : flat_normal(p, world);
    float  noise = pixel_noise(float2(p), frame.size.z), turn = frac(noise * 7.13 + 0.37);
    int    first = choose_cascade(shadows, world, noise);
    float  size = shadows.filter.x, split = shadows.filter.y;
    // Things that move have a map of their own.
    int    things = shadows.count.x;
    if (shadows.count.w > 1 && cascade_edge(shadows.cascades[things], world) < 0.97) {
        // As wide as the shadow of something 60 m up; a wider search would miss small things.
        float  widest = min(20 * shadows.cascades[things].info.x, 60 * size);
        float2 blockers = find_blockers(things, world, normal, leaf, widest, 0, 1e9, int(shadows.filter.z), turn);
        float  radius = blockers.y > 0 ? min(blockers.x * size, widest) : 0;
        clear *= filter_shadow(things, world, normal, leaf, radius, 1e9, int(shadows.filter.w), turn);
        if (clear < 0.002) { output[id.xy] = 0; return; }
    }
    if (first < 0) { output[id.xy] = clear; return; }

    int   last = shadows.count.x - 1, coarse = max(first, shadows.count.y);
    bool  one = first >= coarse; // the finest map here is already a coarse one
    int   search = int(shadows.filter.z), samples = int(shadows.filter.w);
    float lit = 1;

    // Near: up to `split`.
    float limit = one ? 1e9 : split;
    int   seek = one ? first : min(first + 1, coarse);
    if (shadows.cascades[seek].info.z <= 0 || cascade_edge(shadows.cascades[seek], world) > 0.97) seek = first;
    float widest = 20 * shadows.cascades[seek].info.x;
    float2 blockers = find_blockers(seek, world, normal, leaf, min(widest, limit * size), 0, limit, search, turn);
    if (blockers.y > 0) {
        float radius = min(blockers.x * size, widest);
        int   use = first;
        while (use < seek && radius > 14 * shadows.cascades[use].info.x) use++;
        lit = filter_shadow(use, world, normal, leaf, radius, limit, samples, turn);
    } else if (seek != first) {
        // The coarser map may have missed something small.
        lit = filter_shadow(first, world, normal, leaf, 0, limit, max(samples / 4, 1), turn);
    }

    // Far: everything beyond, in a map that can hold its penumbra.
    if (!one && lit > 0 && coarse <= last && shadows.cascades[coarse].info.z > 0) {
        float wide = 12 * shadows.cascades[coarse].info.x;
        float2 far = find_blockers(coarse, world, normal, leaf, wide, split, 1e9, max(search / 2, 2), turn);
        if (far.y > 0) {
            Cascade c = shadows.cascades[coarse];
            float radius = min(far.x * size, wide);
            Receiver r = receive(c, world, normal, leaf, radius);
            float width = max(radius, c.info.x) / (c.info.x * float(shadows.count.z)), open = 0;
            int   count = max(samples / 2, 3);
            for (int i = 0; i < count; i++) {
                float2 o = disk(i, count, turn) * width;
                float z = r.place.z + dot(r.slope, o) + split / c.info.y;
                open += compare_texels(maps, linear_clamp, r.place.xy + o, coarse, z, float(shadows.count.z));
            }
            lit *= open / float(count);
        }
    }
    if (lit > 0) lit *= contact_shadow(p, world, normal, noise);
    output[id.xy] = lit * clear;
}
