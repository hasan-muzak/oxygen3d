// Lights every pixel once: sun, sky, and the air in front. Where nothing stands, the sky, the sun's
// disc, or the bare planet. Writes luminance times the exposure.
#include "aerial.slang"
#include "lighting_common.slang"
#if WEATHER
#include "clouds_common.slang"
#include "ground_weather.slang"
#include "fog_common.slang"
#endif
#if INDIRECT
#include "indirect_common.slang"
#endif
#if DEBUG
#include "shadow_common.slang"
#endif
#include "reflections_common.slang"

ConstantBuffer<Frame>      frame;
#if !UNLIT
ConstantBuffer<Atmosphere> air;
StructuredBuffer<Exposure> exposure;
StructuredBuffer<float4>   harmonics;
#if WEATHER
ConstantBuffer<Weather>    weather;
#endif
#if INDIRECT
ConstantBuffer<Relief>     relief;
#endif
#if LOCAL
ConstantBuffer<Reflections> reflections;
#endif
#if DEBUG
ConstantBuffer<Shadows>    shadows;
StructuredBuffer<uint>     histogram;
#endif
#endif
Texture2D<float>        depth;
Texture2D<float4>       colors;
Texture2D<float4>       normals;
RWTexture2D<float4>     output;
#if !UNLIT
Texture2D<float>        sun_visible;
Texture2D<float4>       transmittance;
Texture2D<float4>       multiple;
Texture2D<float4>       irradiance;
Texture2D<float4>       sky_view;
Texture2DArray<float4>  mirror;
Texture3D<float4>       air_light;
Texture3D<float4>       air_through;
#if WEATHER
Texture2D<float4>       clouds;
Texture2D<float2>       cloud_places;
Texture2DArray<float4>  weather_map;
Texture3D<float>        detail;
Texture3D<float4>       fog;
Texture2D<float4>       last_picture;
Texture2D<float2>       motion;  // see motion.slang
Texture2D<float>        doubt;
#endif
#if OCCLUSION || WEATHER
Texture2D<float>        pyramid;  // see occlusion.slang
#endif
#if OCCLUSION
Texture2D<float4>       near_open;
#endif
#if INDIRECT
Texture2DArray<float>   relief_heights;
Texture3D<float4>       probes[3];
Texture2DArray<float4>  relief_light;
#endif
#if LOCAL
Texture2DArray<float4>  planar;
Texture2DArray<float>   planar_far;
Texture2DArray<float4>  local_probes;
#endif
#if MODELS
Texture2D<float4>       extras;  // see Special in material_models.slang
Texture2D<float4>       glows;
#endif
#if DEBUG
Texture2DArray<float>   shadow_maps;
#endif
#endif
SamplerState            linear_clamp;
#if INDIRECT || WEATHER || LOCAL
SamplerState            tiling;
#endif

#if !UNLIT
static const float BRIGHTEST = 2000;  // times the exposure; more would drown the temporal filter

// Luminance of the sun's disc. It is darker at the rim, where one looks into higher
// and cooler gas; the numbers are for the wavelengths of red, green and blue.
float3 sun_disc(float3 d) {
    float away = length(d - frame.sun.xyz) / frame.sun.w;
    float soft = frame.view.w / frame.sun.w;
    float shown = saturate((1 - away) / max(soft, 1e-4) + 0.5);
    if (shown <= 0) return 0;
    const float3 RIM = float3(0.40, 0.50, 0.65);
    float c = sqrt(saturate(1 - away * away));
    return frame.sun_color.rgb * frame.sun_color.w * shown * (1 - RIM * (1 - c)) / (1 - RIM / 3);
}

float azimuth_cosine(float3 d, float mu, float mu_s) {
    float nu = dot(d, frame.sun.xyz);
    return clamp((nu - mu * mu_s) / max(sqrt((1 - mu * mu) * (1 - mu_s * mu_s)), 1e-6), -1, 1);
}

// Everything behind the last solid thing. Stars, a moon and clouds belong here.
float3 sky_radiance(float3 d) {
    float mu = dot(d, frame.up.xyz), mu_s = dot(frame.sun.xyz, frame.up.xyz), h = max(frame.view.x, 0);
    Air_Ray ray = {h, mu, mu_s, dot(d, frame.sun.xyz)};
    if (frame.air.y > 0) {
        Air a = whole_ray(air, transmittance, multiple, irradiance, linear_clamp, ray, 1e12, int(frame.air.z), 0.5, true);
        return a.light * frame.sun_color.rgb + a.through * sun_disc(d);
    }
    float3 light = squared(sky_view.SampleLevel(linear_clamp, sky_uv(air, h, mu, azimuth_cosine(d, mu, mu_s), table_size(sky_view)), 0).rgb) * sky_shape(air, ray.nu);
    if (mu < horizon_mu(air, h)) {
        // The planet without terrain. What the air lets through follows from the way back up.
        float t = distance_to_ground(air, h, mu), up = clamp(-((air.shape.x + h) * mu + t) / air.shape.x, 0, 1);
        float3 through = saturate(transmittance_to_top(air, transmittance, linear_clamp, 0, up)
                                / max(transmittance_to_top(air, transmittance, linear_clamp, h, -mu), 1e-9));
        float ms = clamp(((air.shape.x + h) * mu_s + t * ray.nu) / air.shape.x, -1, 1);
        return (light + through * ground_light(air, transmittance, irradiance, linear_clamp, ms)) * frame.sun_color.rgb;
    }
    return light * frame.sun_color.rgb + transmittance_to_top(air, transmittance, linear_clamp, h, mu) * sun_disc(d);
}

#if WEATHER
float3 add_fog(float3 color, float2 uv, float distance) {
    float4 f = fog_until(weather, fog, linear_clamp, uv, distance);
    return color * f.a + f.rgb * frame.sun_color.rgb;
}

// Puts the clouds in front of what is seen at a distance. `color` already has the air in it.
float3 add_clouds(float3 color, float2 uv, float3 d, float distance, bool solid) {
    // Below the clouds, nothing that is below them as well can be hidden.
    if (solid && frame.view.x < weather.layer.x && height_of(weather, frame, d * distance) < weather.layer.x) return color;
    Cloud c = cloud_at(clouds, cloud_places, uv, solid ? distance / 1000 : NOTHING);
    if (c.through > 0.999 || c.far >= distance) return color;
    Air a;
    if (frame.air.y > 0) {
        Air_Ray r = {max(frame.view.x, 0), dot(d, frame.up.xyz), dot(frame.sun.xyz, frame.up.xyz), dot(d, frame.sun.xyz)};
        a = whole_ray(air, transmittance, multiple, irradiance, linear_clamp, r, c.far, int(frame.air.z) / 2, 0.5, false);
    } else a = air_until(frame, air_light, air_through, linear_clamp, uv, c.far);
    return (a.light * (1 - c.through) + a.through * c.light) * frame.sun_color.rgb + c.through * color;
}
#endif

#if WEATHER
// A ray through the picture. In pixels and reversed depth it is a straight line, so it can skip whole cells of the pyramid
// as long as it stays in front of the nearest thing in them. Returns where it hits, and how far that can be trusted.
float3 walk_picture(float3 from, float3 r, int steps) {
    float4 a = mul(frame.view_proj, float4(from, 1)), b = mul(frame.view_proj, float4(from + r * max(length(from), 1), 1));
    if (a.w <= frame.view.y) return 0;
    // Stop short of the eye.
    if (b.w < frame.view.y * 2) {
        float s = (a.w - frame.view.y * 2) / (a.w - b.w);
        b = lerp(a, b, s * 0.99);
    }
    uint w, h, levels;
    pyramid.GetDimensions(0, w, h, levels);
    levels = min(levels, 7);
    float2 size = float2(frame.size.xy) * 0.5;
    float3 p = float3((a.xy / a.w * float2(0.5, -0.5) + 0.5) * size, a.z / a.w);
    float3 d = float3((b.xy / b.w * float2(0.5, -0.5) + 0.5) * size, b.z / b.w) - p;
    float  long_ = max(abs(d.x), abs(d.y));
    if (long_ < 1e-3) return 0;
    d /= long_;  // one pixel per unit of t
    // Up to the edge of the picture, or to where the depth ends at infinity.
    float2 out_ = select(d.xy > 0, (float2(w, h) - p.xy) / max(d.xy, 1e-6), p.xy / max(-d.xy, 1e-6));
    float  end = min(out_.x, out_.y);
    if (d.z < 0) end = min(end, -p.z / d.z);
    float  t = 1.5;
    int    level = 0;
    float2 side = select(d.xy >= 0, float2(1), float2(0));
    for (int i = 0; i < steps && t < end; i++) {
        float  cell = float(1u << uint(level));
        float3 q = p + d * t;
        float2 c = floor(q.xy / cell);
        float2 to = select(abs(d.xy) > 1e-6, ((c + side) * cell - p.xy) / select(abs(d.xy) > 1e-6, d.xy, float2(1)), float2(1e9));
        float  leave = max(min(to.x, to.y), t) + 0.01;
        float  nearest = pyramid.Load(int3(min(int2(c), max(int2(w, h) >> level, 1) - 1), level));
        float  farthest = min(q.z, p.z + d.z * leave);
        if (farthest > nearest) {  // in front of all of it
            t = leave;
            level = min(level + 1, int(levels) - 1);
        } else if (level > 0) level--;
        else {
            float surface = frame.view.y / max(nearest, 1e-12), start = frame.view.y / max(max(q.z, p.z + d.z * leave), 1e-12);
            // Behind the thing by more than it can be thick: go on behind it.
            if (nearest > 0 && start < surface * 1.02 + 0.15) {
                float at = d.z != 0 ? clamp((nearest - p.z) / d.z, t, leave) : t;
                return float3((p.xy + d.xy * at) / size, 1);
            }
            t = leave;
        }
    }
    return 0;
}

// What stands in the picture along a mirrored ray. a: how sure that is. For a sun of 1 lux.
float4 mirrored_picture(float3 world, float distance, float3 n, float3 r) {
    float4 sum = 0;
    if (weather.fog.w > 0 && frame.debug.w > 0) {
        float3 hit = walk_picture(world + n * (0.01 + 0.002 * distance), r, int(frame.debug.w));
        if (hit.z > 0) {
            float2 at = hit.xy;
            float  z = depth.Load(int3(int2(at * float2(frame.size.xy)), 0));
            // Whatever moved it there, the last picture shows it where it was.
            int3   there = int3(int2(at * float2(frame.size.xy)), 0);
            float2 uv = at + motion.Load(there);
            if (z > 0 && doubt.Load(there) < 0.9 && all(uv > 0) && all(uv < 1)) {
                float3 c = last_picture.SampleLevel(linear_clamp, uv, 0).rgb;
                if (weather.fog.w > 1) c = expand(c);
                float2 edge = saturate((0.5 - abs(uv - 0.5)) * 12), edge2 = saturate((0.5 - abs(at - 0.5)) * 12);
                // A ray that comes back towards the eye would see the side of things that the picture does not show.
                float  sure = min(edge.x * edge.y, edge2.x * edge2.y) * saturate(1 + 2 * dot(r, world / distance));
                sum = float4(min(c, 100) / max(exposure[0].before, 1e-20) / frame.sun_color.rgb * sure, sure);
            }
        }
    }
    return sum;
}

#if INDIRECT
// The ground in the maps from above.
float4 mirrored_ground(float3 world, float distance, float3 r) {
    Ground_Hit hit = find_ground(relief, relief_heights, linear_clamp, to_relief(relief, world), to_relief(relief, r), max(distance * 0.02, 1), 1.4, 18);
    if (hit.map < 0) return 0;
    float3 c = relief_light.SampleLevel(linear_clamp, float3(relief_uv(relief, hit.map, hit.at), hit.map), 0).rgb;
    return float4(c * c, 1);
}
#endif

// A direction out of the lobe of a rough mirror. The filter over time averages them.
float3 rough_mirror(float3 d, float3 n, float roughness, float2 pixel) {
    if (frame.size.z == 0) return reflect(d, n);  // nothing averages
    float  u = 0.8 * pixel_noise(pixel, frame.size.z), a = 2 * PI * pixel_noise(pixel.yx + 71, frame.size.z);
    float  spread = roughness * roughness * sqrt(u / (1 - u));
    float3 x = normalize(cross(n, abs(n.z) < 0.9 ? float3(0, 0, 1) : float3(1, 0, 0))), y = cross(n, x);
    float3 r = reflect(d, normalize(n + (x * cos(a) + y * sin(a)) * spread));
    return dot(r, n) > 0.01 ? r : reflect(d, n);
}
#endif

#if OCCLUSION
// Occlusion was found at half size; the pixels around count as far as they lie on the same surface.
// xyz: where most of the open part is, w: how much that is.
float4 near_occlusion(float2 pixel, float3 world) {
    uint w, h, n;
    pyramid.GetDimensions(0, w, h, n);
    float  z = depth.Load(int3(int2(pixel), 0));
    float2 q = (pixel + 0.5) * 0.5 - 0.5;
    int2   at = int2(floor(q));
    float2 f = q - float2(at);
    float4 sum = 0;
    float  weight = 0;
    for (int i = 0; i < 4; i++) {
        int2   o = int2(i & 1, i >> 1), p = clamp(at + o, 0, int2(w, h) - 1);
        float2 b = select(o == 1, f, 1 - f);
        float  g = (b.x * b.y + 0.02) / (0.01 + abs(pyramid.Load(int3(p, 0)) / z - 1));
        float4 s = near_open.Load(int3(p, 0));
        sum += float4(from_octahedron(s.xy * 2 - 1), s.z) * g;
        weight += g;
    }
    return float4(normalize(sum.xyz), sum.w / weight);
}
#endif

struct Lit {
    float3 sun;    // illuminance on a plane that faces it, after shadows (lux)
    float3 sky;    // on the surface (lux)
    float3 color;  // luminance that leaves the surface
    float3 bounced; // what the surroundings add to `sky`, or take away (lux)
    float  height;
    float4 source;  // where the reflection comes from: mirror, picture, probes, ground
};

Lit light_surface(Surface s, float3 world, float distance, float visible, float2 pixel) {
    float3 d = world / distance, l = frame.sun.xyz;
    float mu = dot(d, frame.up.xyz), mu_s = dot(l, frame.up.xyz), h = frame.view.x;
    float R = air.shape.x, at = max(height_at(air, h, mu, distance), 0);
    // The sun stands lower or higher over the horizon of far-away places.
    float there = clamp(((R + h) * mu_s + distance * dot(d, l)) / (R + at), -1, 1);
    Lit o;
    o.bounced = 0;
    o.source = 0;
    o.height = at;
    o.sun = frame.sun_color.rgb * transmittance_to_sun(air, transmittance, linear_clamp, at, there) * visible;

    float3 up = normalize(frame.up.xyz * (R + h) + world);
    float3 plane, back, seen;
#if MODELS
    float3 r = reflect(d, mirror_normal(s, -d)), over = 0;  // over: what varnish mirrors
#else
    float3 r = reflect(d, s.normal);
#endif
    float3 open = s.normal;  // open: where most of the light from all around comes from
    float  mirror_open = 1;
#if OCCLUSION
    float4 near = near_occlusion(pixel, world);
    if (s.kind != LEAF) open = near.xyz;
    mirror_open = seen_by_mirror(near.w, s.roughness, near.xyz, r);
    // What is painted into the material is the same thing at a smaller size: the darker one counts, not both.
    s.occlusion = min(s.occlusion, near.w);
#endif
    if (frame.air.y > 0) {
        // From space every place has its own sky; only its strength is known.
        float3 e = read_sun_table(air, irradiance, linear_clamp, at, there);
        plane = e * (0.5 + 0.5 * dot(s.normal, up)); back = e * (0.5 - 0.5 * dot(s.normal, up)); seen = e / PI;
    } else {
        // The harmonics are those at the camera; places higher up or nearer to the night differ in strength.
        float3 here = read_sun_table(air, irradiance, linear_clamp, h, mu_s), away = read_sun_table(air, irradiance, linear_clamp, at, there);
        float3 scale = clamp(away / max(here, 1e-12), 0.25, 4);
        plane = sky_on_plane(harmonics, open) * scale;
        back = sky_on_plane(harmonics, -s.normal) * scale;
        seen = sky_in_mirror(mirror, linear_clamp, r, s.roughness) * scale;
        float3 open_sky = seen;
#if MODELS
        float3 way_over = s.normal;
        if (s.model == COAT_MODEL) {
            way_over = reflect(d, from_octahedron(s.extra.zw));
            over = sky_in_mirror(mirror, linear_clamp, way_over, s.extra.y) * scale;
        }
#endif
#if INDIRECT
        Bounced around = bounced_at(relief, relief_heights, probes, linear_clamp, tiling, world, s.normal);
        float3 more = bounced_on_plane(relief, around, open);
        o.bounced = more * frame.sun_color.rgb * s.occlusion;
        plane = max(plane + more, 0);
        if (s.kind == LEAF) back = max(back + bounced_on_plane(relief, around, -s.normal), 0);
        // What a rough surface mirrors is blurred so much that the probes can tell.
        float smooth = smoothstep(0.38, 0.2, s.roughness);
        if (smooth < 1) seen = max(seen + bounced_on_plane(relief, around, r) / PI * (1 - smooth), 0);
#if MODELS
        if (s.model == COAT_MODEL && dot(way_over, up) < 0.1) over = max(over + bounced_on_plane(relief, around, way_over) / PI * smoothstep(0.1, -0.1, dot(way_over, up)), 0);
#endif
#endif
#if LOCAL && MODELS
        if (s.model == COAT_MODEL) {
            Found g = {float3(0), 0, 1};
            look_probes(reflections, local_probes, linear_clamp, world, way_over, s.extra.y, 1, g);
            over = g.light + over * (g.sky + max(g.left, 0));
        }
#endif
        seen *= mirror_open;
#if WEATHER || LOCAL
        // Flat mirrors know best, then the picture, then the probes, then the maps of the ground; what is left shows the sky.
        // Rays only make sense for smooth surfaces, so the rest of a rough one is for the probes and the sky.
        Found f = {float3(0), 0, 1};
        float sharp = s.kind != LEAF ? smoothstep(0.38, 0.2, s.roughness) : 0;
#if LOCAL
        if (sharp > 0) look_planar(reflections, planar, planar_far, tiling, world, distance, s.normal, r, s.roughness, frame.view.w, sharp, f);
        o.source.x = 1 - f.left;
        sharp -= 1 - f.left;
#endif
#if WEATHER
        float3 way = sharp > 0.001 ? rough_mirror(d, s.normal, s.roughness, pixel) : r;
        if (sharp > 0.001) {
            float4 m = mirrored_picture(world, distance, s.normal, way);
            f.light += m.rgb * sharp;
            o.source.y = m.a * sharp;
            f.left -= o.source.y;
            sharp -= o.source.y;
        }
#endif
#if LOCAL
        float before = f.left;
        look_probes(reflections, local_probes, linear_clamp, world, r, s.roughness, mirror_open, f);
        o.source.z = before - f.left;
        sharp *= f.left / max(before, 1e-4);
#endif
#if WEATHER && INDIRECT
        if (sharp > 0.001) {
            float4 m = mirrored_ground(world, distance, way);
            f.light += m.rgb * sharp;
            o.source.w = m.a * sharp;
            f.left -= o.source.w;
        }
#endif
        seen = f.light + open_sky * f.sky + seen * max(f.left, 0);
#endif
    }
#if WEATHER
    if (weather.flash.w > 0) {
        float3 to = normalize(weather.flash.xyz - world);
        plane += flash_at(weather, world) * (0.25 + 0.75 * saturate(dot(s.normal, to)));
    }
#endif
    o.sky = plane * frame.sun_color.rgb * s.occlusion;
#if MODELS
    o.color = reflect_light_special(s, -d, l, frame.sun.w) * o.sun
            + reflect_sky_special(s, -d, plane, back, seen, over) * frame.sun_color.rgb + s.glow;
#else
    o.color = reflect_light(s, -d, l, frame.sun.w) * o.sun
            + reflect_sky(s, -d, plane, back, seen) * frame.sun_color.rgb;
#endif
    return o;
}
#endif

#if DEBUG
// Must match Debug_View in engine/render/lighting.odin.
static const uint SHOW_SUN = 1, SHOW_SKY = 2, SHOW_TRANSMITTANCE = 3, SHOW_AIR = 7, SHOW_CASCADES = 8, SHOW_MAP = 9,
                  SHOW_EXPOSURE = 10, SHOW_TABLES = 11, SHOW_ALBEDO = 12, SHOW_NORMAL = 13, SHOW_ROUGHNESS = 14, SHOW_OCCLUSION = 15, SHOW_VISIBLE = 16, SHOW_BOUNCED = 17,
                  SHOW_WEATHER = 18, SHOW_CLOUDS = 19, SHOW_FOG = 20, SHOW_PROBES = 21, SHOW_RELIEF = 22, SHOW_SOURCES = 29, SHOW_LOCAL = 30,
                  SHOW_LEVELS = 31, SHOW_CHUNKS = 32,  // the things have that colour already, see things.slang
                  SHOW_METAL = 34, SHOW_MODEL = 35, SHOW_EXTRA = 36, SHOW_GLOW = 37, SHOW_WRONG = 38, SHOW_GROUND = 39, SHOW_GROUND_LAST = 44, SHOW_PICTURES_LAST = 48;

// Black, blue, green, yellow, red, white.
float3 heat(float x) {
    x = saturate(x) * 5;
    return saturate(float3(x - 2, x < 4 ? min(x - 1, 4 - x) : x - 4, x < 2 ? x : x < 4 ? 3 - x : x - 4));
}

// Shows a display colour in spite of exposure and tone mapping that follow; `post` leaves it alone.
float3 picture(float3 c) { return c; }

bool inside(float2 p, float2 at, float2 size, out float2 uv) {
    uv = (p - at) / size;
    return all(uv >= 0) && all(uv < 1);
}

float3 debug_color(uint2 id, float3 usual, Surface s, Lit lit, float3 world, float distance, bool solid) {
    uint show = frame.debug.x;
    if (show >= SHOW_GROUND && show <= SHOW_GROUND_LAST) return solid && s.kind == SOLID ? s.albedo : float3(0.02); // terrain.slang has painted it
    if (show >= SHOW_PICTURES && show <= SHOW_PICTURES_LAST) return solid ? s.albedo : float3(0.02);
    float e = exposure[0].now;
    float2 p = float2(id), size = float2(frame.size.xy), uv = (p + 0.5) / size, q;
    switch (show) {
    case SHOW_SUN:   return solid ? lit.sun / PI * saturate(dot(s.normal, frame.sun.xyz)) * e : float3(0);
    case SHOW_SKY:   return solid ? lit.sky / PI * e : float3(0);
    case SHOW_AIR: {
        if (!solid) return usual;
        Air a = air_until(frame, air_light, air_through, linear_clamp, uv, distance);
        return uv.x < 0.5 ? a.light * frame.sun_color.rgb * e : a.through;
    }
    case SHOW_TRANSMITTANCE:
        if (solid) return air_until(frame, air_light, air_through, linear_clamp, uv, distance).through;
        return transmittance_to_top(air, transmittance, linear_clamp, max(frame.view.x, 0), dot(normalize(view_ray(frame, uv)), frame.up.xyz));
    case SHOW_CASCADES: {
        if (!solid) return usual;
        const float3 TINTS[8] = {float3(1, .25, .2), float3(1, .7, .2), float3(.6, 1, .2), float3(.2, 1, .6), float3(.2, .7, 1), float3(.35, .3, 1), float3(.9, .3, 1), float3(1, 1, 1)};
        int c = choose_cascade(shadows, world, 0.5);
        if (c < 0) return usual;
        // A grid of 64 texels shows how sharp the map is there.
        float3 at = cascade_place(shadows.cascades[c], world);
        float2 grid = frac(at.xy * float(shadows.count.z) / 64);
        return usual * TINTS[c] * (any(grid < 0.03) ? 0.6 : 1);
    }
    case SHOW_MAP: {
        float side = size.y;
        if (!inside(p, float2((size.x - side) * 0.5, 0), float2(side), q)) return usual * 0.2;
        int c = min(int(frame.debug.y), shadows.count.x - 1);
        float z = shadow_maps.SampleLevel(linear_clamp, float3(q, c), 0);
        return z == 0 ? float3(0.1, 0, 0.1) : float3(frac(z * shadows.cascades[c].info.y / (40 * shadows.cascades[c].info.x * 16)));
    }
    case SHOW_EXPOSURE: {
        // Luminance in stops; below, how the picture is spread over them.
        float3 l = usual / e;
        float stops = log2(max(dot(l, float3(0.2126, 0.7152, 0.0722)), 1e-9));
        if (inside(p, size * float2(0.05, 0.75), size * float2(0.9, 0.2), q)) {
            uint most = 1;
            for (uint i = 0; i < 128; i++) most = max(most, histogram[i]);
            float bar = float(histogram[uint(q.x * 128)]) / float(most);
            float middle = (log2(max(exposure[0].metered, 1e-9)) + 14) / 32;
            if (abs(q.x - middle) < 0.002) return float3(1, 0.2, 0.2);
            return 1 - q.y < bar ? float3(0.9) : float3(0.05);
        }
        return heat((stops + 14) / 32);
    }
    case SHOW_TABLES: {
        float w = size.x;
        if (inside(p, size * float2(0.03, 0.04), w * float2(0.44, 0.11), q)) return transmittance.SampleLevel(linear_clamp, q, 0).rgb;
        if (inside(p, size * float2(0.53, 0.04), w * float2(0.11, 0.11), q)) return squared(multiple.SampleLevel(linear_clamp, q, 0).rgb) * 20;
        if (inside(p, size * float2(0.67, 0.04), w * float2(0.11, 0.11), q)) return squared(irradiance.SampleLevel(linear_clamp, q, 0).rgb) * 4;
        if (inside(p, size * float2(0.03, 0.27), w * float2(0.44, 0.25), q)) return squared(sky_view.SampleLevel(linear_clamp, q, 0).rgb) * frame.sun_color.rgb * e;
        if (inside(p, size * float2(0.53, 0.27), w * float2(0.44, 0.25), q)) {
            uint a, b, n;
            air_light.GetDimensions(a, b, n);
            float2 t = q * float2(8, 4); // slices side by side
            float slice = floor(t.y) * 8 + floor(t.x);
            return squared(air_light.SampleLevel(linear_clamp, float3(frac(t), (slice / 32 * float(n) + 0.5) / float(n)), 0).rgb) * frame.sun_color.rgb * e;
        }
        for (int i = 0; i < MIRROR_LAYERS; i++) {
            if (inside(p, size * float2(0.03 + 0.155 * i, 0.75), size.y * float2(0.22), q))
                return squared(mirror.SampleLevel(linear_clamp, float3(q, i), 0).rgb) * frame.sun_color.rgb * e;
        }
        return usual * 0.1;
    }
    case SHOW_LEVELS:
    case SHOW_CHUNKS:
    case SHOW_ALBEDO:    return solid ? s.albedo : float3(0);
    case SHOW_NORMAL:    return solid ? s.normal * 0.5 + 0.5 : float3(0);
    case SHOW_ROUGHNESS: return solid ? float3(s.roughness) : float3(0);
    case SHOW_OCCLUSION: return solid ? float3(s.occlusion) : float3(0);
    case SHOW_BOUNCED:   return solid ? max(uv.x < 0.5 ? -lit.bounced : lit.bounced, 0) / PI * e : float3(0);
#if WEATHER
    case SHOW_WEATHER: {
        for (int i = 0; i < 6; i++) {
            float side = size.y * 0.46;
            float2 corner = float2(size.x * 0.5 + (float(i % 3) - 1.5) * side * 1.04, float(i / 3) * side * 1.06 + size.y * 0.02);
            if (!inside(p, corner, float2(side), q)) continue;
            float2 map_at = float2(q.x, 1 - q.y), here = float2(weather.east.w, weather.north.w) / (2 * weather.up.w) + 0.5;
            if (length(map_at - here) < 0.008) return float3(1, 0, 1);
            float4 sky = weather_map.SampleLevel(linear_clamp, float3(map_at, SKY), 0), ground = weather_map.SampleLevel(linear_clamp, float3(map_at, GROUND), 0);
            float4 wind = weather_map.SampleLevel(linear_clamp, float3(map_at, AIR), 0);
            switch (i) {
            case 0: return float3(sky.x, sky.x, max(sky.x, 0.3 + 0.7 * sky.z));      // clouds; blue where there is only ice
            case 1: return heat(log2(1 + sky.w) / 6) + float3(ground.w * 0.3, 0, 0); // rain and storm
            case 2: return float3(ground.x) + float3(0.5, 0.3, 0) * ground.y;        // fog and dust
            case 3: return float3(0.4, 0.3, 0.2) * (1 - ground.z) + float3(0.1, 0.3, 0.9) * ground.z;
            case 4: return float3(saturate(weather_map.SampleLevel(linear_clamp, float3(map_at, SNOW), 0).xyz * 4));
            default: return float3(0.5 + wind.xy / 30, saturate(length(wind.xy) / 20));
            }
        }
        return usual * 0.05;
    }
    case SHOW_CLOUDS: return uv.x < 0.5 ? float3(clouds.SampleLevel(linear_clamp, uv, 0).a) : heat(log2(1 + cloud_places.SampleLevel(linear_clamp, uv, 0).x) / 8);
    case SHOW_FOG: {
        float4 f = fog_until(weather, fog, linear_clamp, uv, solid ? distance : 1e30);
        if (weather.fog.x <= 0) f = float4(0, 0, 0, 1);
        return uv.x < 0.5 ? f.rgb * frame.sun_color.rgb * e : float3(f.a);
    }
#endif
#if INDIRECT
    case SHOW_PROBES: {
        // Balls near the surface that is seen, lit like something white at their place.
        if (!solid) return usual;
        int    g = min(int(frame.debug.y), PROBE_GRIDS - 1);
        float  space = relief.grids[g].w, side = relief.info.z, radius = space * 0.09, best = 1e30;
        float3 d = to_relief(relief, world / distance), o = to_relief(relief, world), n = 0, center = 0;
        float2 first = relief.grids[g].xy * side;
        for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
            float2 at = (floor(first + o.xy / space) + float2(x, y) + 0.5 - first) * space;
            int k = relief_map(relief, at, space * 0.1);
            if (k < 0) continue;
            float ground = relief_height(relief, relief_heights, linear_clamp, k, at);
            for (int l = 0; l < PROBE_LAYERS; l++) {
                float3 c = float3(at, ground + space * 0.3 * exp2(2 * float(l)));
                float  b = dot(c, d), h = radius * radius - dot(c, c) + b * b;
                if (h < 0 || b - sqrt(h) > min(best, distance)) continue;
                best = b - sqrt(h); n = (d * best - c) / radius; center = c;
            }
        }
        if (best > 1e29) return usual * 0.5;
        float3 at = relief.east.xyz * center.x + relief.north.xyz * center.y + relief.up.xyz * center.z;
        float3 to = relief.east.xyz * n.x + relief.north.xyz * n.y + relief.up.xyz * n.z;
        float3 sum = sky_on_plane(harmonics, to) + bounced_on_plane(relief, bounced_at(relief, relief_heights, probes, linear_clamp, tiling, at, to), to);
        return max(sum, 0) / PI * frame.sun_color.rgb * e;
    }
    case SHOW_RELIEF: {
        if (!solid) return usual;
        float2 at = to_relief(relief, world).xy;
        int    k = relief_map(relief, at, distance * 0.01);
        return k < 0 ? usual : squared(relief_light.SampleLevel(linear_clamp, float3(relief_uv(relief, k, at), k), 0).rgb) * frame.sun_color.rgb * e;
    }
#endif
    case SHOW_METAL:     return solid ? float3(s.kind == METAL ? 1 : s.kind == LEAF ? 0.4 : 0.05) : float3(0);
#if MODELS
    case SHOW_MODEL:     return solid ? 0.1 + 0.9 * frac(float3(0.2, 0.5, 0.8) + 0.618 * float(s.model)) * (s.model > 0 ? 1.0 : 0.2) : float3(0);
    case SHOW_EXTRA:     return solid ? abs(s.extra.rgb) : float3(0);
    case SHOW_GLOW:      return s.glow * e;
#endif
    // Numbers that are none, or cannot be: red in the surface, yellow in the light.
    case SHOW_WRONG: {
        bool bad = any(isnan(s.normal)) || any(isinf(s.albedo)) || abs(length(s.normal) - 1) > 0.02;
        bool lost = any(isnan(usual)) || any(isinf(usual));
        return bad ? float3(1, 0, 0) : lost ? float3(1, 1, 0) : float3(dot(min(usual, 1), LUMA) * 0.2);
    }
    case SHOW_VISIBLE:   return solid ? float3(sun_visible.Load(int3(int2(id), 0))) : float3(0);
    case SHOW_SOURCES: {
        if (!solid) return float3(0);
        float4 f = lit.source;
        return float3(0.9, 0.15, 0.1) * f.x + float3(0.1, 0.8, 0.2) * f.y + float3(0.15, 0.3, 1) * f.z + float3(0.9, 0.7, 0.1) * f.w
             + 0.15 * saturate(1 - dot(f, float4(1)));
    }
    case SHOW_LOCAL: {
        float3 sum = usual;
#if LOCAL
        // Volumes tint what lies in them. Balls stand where the pictures were taken; the layer says how rough they are.
        float3 d = normalize(view_ray(frame, uv));
        float  best = solid ? distance : 1e30;
        for (int i = 0; i < reflections.count.y; i++) {
            Probe_View v = reflections.probes[i];
            if (solid) sum = lerp(sum, frac(float3(0.2, 0.5, 0.8) + 0.618 * float(i)) * e * 0.05 * frame.sun_color.rgb, 0.35 * probe_share(v, world));
        }
        for (int j = 0; j < reflections.count.y; j++) {
            Probe_View v = reflections.probes[j];
            float radius = clamp(0.08 * min(v.x.w, min(v.y.w, v.z.w)), 0.1, 1);
            float b = dot(v.eye.xyz, d), h = radius * radius - dot(v.eye.xyz, v.eye.xyz) + b * b;
            if (h < 0 || b < sqrt(h) || b - sqrt(h) > best) continue;
            best = b - sqrt(h);
            float3 r = reflect(d, (d * best - v.eye.xyz) / radius);
            float  rough = saturate(float(frame.debug.y) / float(MIRROR_LAYERS - 1));
            float4 c = probe_light(local_probes, linear_clamp, int(v.eye.w), r, rough);
            sum = (c.rgb + (1 - c.a) * sky_in_mirror(mirror, linear_clamp, r, rough)) * frame.sun_color.rgb * e;
        }
#endif
        return sum;
    }
    }
    return usual;
}
#endif

[shader("compute")]
[numthreads(8, 8, 1)]
void light(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= frame.size.xy)) return;
    int3 p = int3(int2(id.xy), 0);
    float2 uv = (float2(id.xy) + 0.5) / float2(frame.size.xy);
    float z = depth.Load(p);
#if UNLIT
    output[id.xy] = float4(z > 0 ? unpack_surface(colors.Load(p), normals.Load(p)).albedo : float3(0), 1);
#else
    float3 ray = view_ray(frame, uv), color;
    Surface s = unpack_surface(colors.Load(p), normals.Load(p));
#if MODELS
    unpack_special(s, extras.Load(p), glows.Load(p));
#endif
    Lit lit = {float3(0), float3(0), float3(0), float3(0), 0, float4(0)};
    float3 world = ray * (frame.view.y / max(z, 1e-12));
    float distance = length(world);
    if (z > 0) {
#if WEATHER
        float3 up = normalize(frame.up.xyz * (air.shape.x + frame.view.x) + world);
        float3 painted = s.albedo;
        Ground_Weather covered = weather_surface(s, weather, weather_map, detail, linear_clamp, tiling, world, up, height_of(weather, frame, world), distance * frame.view.w);
#if DEBUG
        // Snow must not cover what terrain.slang and others have painted for a view.
        if (frame.debug.x >= SHOW_GROUND && frame.debug.x <= SHOW_PICTURES_LAST) s.albedo = painted;
#endif
#if MODELS
        // Whatever is under snow or water shines and glows no more.
        s.glow *= 1 - covered.snow;
        if (max(covered.snow, covered.puddle) > 0.5) s.model = STANDARD_MODEL;
#endif
#endif
        lit = light_surface(s, world, distance, sun_visible.Load(p), float2(id.xy));
        color = lit.color;
#if WEATHER
        // From above the clouds, the fog lies behind most of the air.
        if (weather.fog.x > 0 && frame.view.x > weather.layer.x) color = add_fog(color, uv, distance);
#endif
        if (frame.air.y > 0) {
            float3 d = world / distance;
            Air_Ray r = {max(frame.view.x, 0), dot(d, frame.up.xyz), dot(frame.sun.xyz, frame.up.xyz), dot(d, frame.sun.xyz)};
            Air a = whole_ray(air, transmittance, multiple, irradiance, linear_clamp, r, distance, int(frame.air.z), 0.5, false);
            color = color * a.through + a.light * frame.sun_color.rgb;
        } else color = apply_air(frame, air_light, air_through, linear_clamp, uv, distance, color);
    } else {
        color = sky_radiance(normalize(ray));
        if (frame.air.y == 0) color *= air_shade(frame, air_light, linear_clamp, uv, frame.air.x);
    }
#if WEATHER
    color = add_clouds(color, uv, normalize(ray), z > 0 ? distance : 1e30, z > 0);
    if (weather.fog.x > 0 && frame.view.x <= weather.layer.x) color = add_fog(color, uv, z > 0 ? distance : 1e30);
#endif
    color = min(color * exposure[0].now, BRIGHTEST);
#if DEBUG
    color = debug_color(id.xy, color, s, lit, world, distance, z > 0);
#endif
    output[id.xy] = float4(color, 1);
#endif
}
