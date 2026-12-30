// Everything that the code of materials calls; the list is CALLS in engine/material/nodes.odin. things.slang declares
// what is bound: `numbers`, `world`, and `pictures` with `tiling` or what pages.slang needs.
#ifndef OXYGEN_MATERIAL_LIBRARY
#define OXYGEN_MATERIAL_LIBRARY
#include "material_noise.slang"

// What is known about a point of a body. Directions are in the world, places in metres.
// How something changes to the next pixels. Next to an edge under a decal that says nothing, and counts as nothing.
#if DECAL
#define STEP_X(v) (m.steady.x * ddx(v))
#define STEP_Y(v) (m.steady.y * ddy(v))
#else
#define STEP_X(v) ddx(v)
#define STEP_Y(v) ddy(v)
#endif

struct Material_In {
    float3 place;        // in the world, starting again every 512 m
    float3 rest;         // in the body, before anything bends it, in metres of the world
    float3 rest_normal;
    float3 normal;
    float3 up, view, sun;
    float3 tangent;
    float3 dx, dy;       // to the next pixels; 0 while points are moved
    float3 turn[3];      // rows of the turn from the body to the world
    float2 uv, screen;
    float4 own;
    float3 color, wind;
    float  distance, height, random, time;
    float  gust;         // how strong the wind blows here against its mean; 1 in materials that do not bend
    float  noise;        // another for each pixel and frame
    float  sharper;      // pictures are read finer by this factor
    uint   first;        // register of the material
    float2 steady;       // 0 for a decal where the next pixel belongs to something else, or 1
};

struct Material_Out {
    float3 base_color;
    float  metallic, roughness, specular;
    float3 normal;       // a gradient, as everything called bump
    float  occlusion;
    float3 emissive;
    float  clear_coat, clear_coat_roughness, anisotropy, anisotropy_angle;
    float3 sheen_color;
    float  sheen_roughness;
    float3 subsurface_color;
    float  thickness;
};

// Must match ATTRIBUTES in engine/material/ir.odin.
Material_Out usual_surface() {
    Material_Out o;
    o.base_color = 0.5; o.metallic = 0; o.roughness = 0.5; o.specular = 0.5; o.normal = 0; o.occlusion = 1; o.emissive = 0;
    o.clear_coat = 0; o.clear_coat_roughness = 0.05; o.anisotropy = 0; o.anisotropy_angle = 0;
    o.sheen_color = 0; o.sheen_roughness = 0.4; o.subsurface_color = 0; o.thickness = 1;
    return o;
}

// ---------------------------------------------------------------- numbers

float  not_zero(float b)  { return abs(b) < 1e-20 ? (b < 0 ? -1e-20 : 1e-20) : b; }
float  safe_div(float a, float b)   { return a / not_zero(b); }
float2 safe_div(float2 a, float2 b) { return a / float2(not_zero(b.x), not_zero(b.y)); }
float3 safe_div(float3 a, float3 b) { return a / float3(not_zero(b.x), not_zero(b.y), not_zero(b.z)); }
float4 safe_div(float4 a, float4 b) { return a / float4(not_zero(b.x), not_zero(b.y), not_zero(b.z), not_zero(b.w)); }
float  safe_mod(float a, float b)   { return b == 0 ? 0 : a - b * floor(a / b); }
float2 safe_mod(float2 a, float2 b) { return float2(safe_mod(a.x, b.x), safe_mod(a.y, b.y)); }
float3 safe_mod(float3 a, float3 b) { return float3(safe_mod(a.x, b.x), safe_mod(a.y, b.y), safe_mod(a.z, b.z)); }
float4 safe_mod(float4 a, float4 b) { return float4(safe_mod(a.xy, b.xy), safe_mod(a.zw, b.zw)); }
float  soft_step(float a, float b, float x)     { float t = saturate(safe_div(x - a, b - a)); return t * t * (3 - 2 * t); }
float2 soft_step(float2 a, float2 b, float2 x)  { float2 t = saturate(safe_div(x - a, b - a)); return t * t * (3 - 2 * t); }
float3 soft_step(float3 a, float3 b, float3 x)  { float3 t = saturate(safe_div(x - a, b - a)); return t * t * (3 - 2 * t); }
float4 soft_step(float4 a, float4 b, float4 x)  { float4 t = saturate(safe_div(x - a, b - a)); return t * t * (3 - 2 * t); }
float2 safe_normalize(float2 a) { return a * rsqrt(max(dot(a, a), 1e-30)); }
float3 safe_normalize(float3 a) { return a * rsqrt(max(dot(a, a), 1e-30)); }
float4 safe_normalize(float4 a) { return a * rsqrt(max(dot(a, a), 1e-30)); }

float3 reflected(float3 a, float3 n) { return reflect(a, safe_normalize(n)); }
float3 refracted(float3 a, float3 n, float ratio) { return refract(safe_normalize(a), safe_normalize(n), ratio); }
float3 to_world(Material_In m, float3 a) { return float3(dot(m.turn[0], a), dot(m.turn[1], a), dot(m.turn[2], a)); }
float3 to_body(Material_In m, float3 a) { return m.turn[0] * a.x + m.turn[1] * a.y + m.turn[2] * a.z; }

float3 turn_about(float3 a, float3 axis, float turns) {
    float3 n = safe_normalize(axis);
    float  s = sin(turns * 2 * PI), c = cos(turns * 2 * PI);
    return a * c + cross(n, a) * s + n * dot(n, a) * (1 - c);
}

// ---------------------------------------------------------------- bumps
//
// A bump is the gradient of the height over the surface, in the world: the normal is that of the mesh minus the bump
// (Mikkelsen 2010 and 2020). Bumps from any number of pictures and projections add up and mix as they are.

float3 along_surface(Material_In m, float3 g) { return g - m.normal * dot(m.normal, g); }
float3 bumped_normal(Material_In m, float3 bump) { return safe_normalize(m.normal - bump); }

// The ways u and v run over the surface, from how they change to the next pixels.
void surface_axes(Material_In m, float2 ux, float2 uy, out float3 x, out float3 y) {
    float3 a = cross(m.dy, m.normal), b = cross(m.normal, m.dx);
    float  way = dot(a, m.dx) < 0 ? -1 : 1;
    x = a * ux.x + b * uy.x;
    y = a * ux.y + b * uy.y;
    x *= way * rsqrt(max(dot(x, x), 1e-30));
    y *= way * rsqrt(max(dot(y, y), 1e-30));
}

// Gradient from a normal map as OpenGL wants it; v runs down the picture and its y up.
float2 slope_of(float2 xy) {
    float2 n = xy * 2 - 1;
    return -n / sqrt(max(1 - dot(n, n), 0.02)) * float2(1, -1);
}

float3 bump_of_height(Material_In m, float h, float hx, float hy, float strength) {
    float3 a = cross(m.dy, m.normal), b = cross(m.normal, m.dx);
    float  d = dot(m.dx, a);
    float3 g = (hx * a + hy * b) * strength * safe_div(1, d);
    return g / max(1, length(g) * 0.2);  // no steeper than 5
}

float3 bump_of_normal(Material_In m, float3 n, float strength) {
    float3 x = m.tangent, y = cross(m.normal, x);
    return -(x * n.x + y * n.y) / max(n.z, 0.1) * strength;
}

// ---------------------------------------------------------------- places in pictures

// Up to three places to read, how much each counts, and the ways u and v run there.
struct Look {
    float2 uv[3];
    float4 change[3];  // xy: to the next pixel, zw: to the next row
    float3 x[3], y[3];
    float3 weight;
};

Look no_look() {
    Look o;
    for (int i = 0; i < 3; i++) { o.uv[i] = 0; o.change[i] = 0; o.x[i] = 0; o.y[i] = 0; }
    o.weight = float3(1, 0, 0);
    return o;
}

Look look_flat(Material_In m, float2 uv, float2 ux, float2 uy) {
    Look o = no_look();
    o.uv[0] = uv;
    o.change[0] = float4(ux, uy) * m.sharper;
    surface_axes(m, ux, uy, o.x[0], o.y[0]);
    return o;
}

// Moves and turns the first place of a look; what its pixels are apart turns along.
void place_tap(inout Look o, int to, float2 uv, float4 change, float3 x, float3 y, float2 center, float2 shift, float2 turn, float size) {
    float2 q = uv - center;
    o.uv[to] = float2(turn.x * q.x - turn.y * q.y, turn.y * q.x + turn.x * q.y) * size + center + shift;
    o.change[to] = float4(turn.x * change.x - turn.y * change.y, turn.y * change.x + turn.x * change.y,
                          turn.x * change.z - turn.y * change.w, turn.y * change.z + turn.x * change.w) * size;
    o.x[to] = turn.x * x - turn.y * y;
    o.y[to] = turn.y * x + turn.x * y;
}

// Keeps one place, chosen as often as it counts.
Look by_chance(Look o, float noise) {
    int i = noise < o.weight.x ? 0 : noise < o.weight.x + o.weight.y ? 1 : 2;
    o.uv[0] = o.uv[i]; o.change[0] = o.change[i]; o.x[0] = o.x[i]; o.y[0] = o.y[i];
    o.weight = float3(1, 0, 0);
    return o;
}

// Hexagons, each with a shift and turn of its own; every point lies in three of them (Heitz and Neyret 2018, in the way of
// Mikkelsen 2022). The places change along edges, but how far pixels are apart does not, so no seam shows in the mips.
Look hexagons(float2 uv, float4 change, float3 x, float3 y, float turn, float sharpness) {
    float2 q = uv * 3.4641016;  // hexagons about a third as wide as the picture
    float2 skewed = float2(q.x + q.y * 0.57735027, q.y * 1.1547005), cell = floor(skewed), f = skewed - cell;
    float  z = 1 - f.x - f.y, s = z < 0 ? 1 : 0, s2 = 2 * s - 1;
    float2 corner[3] = {cell + float2(s, s), cell + float2(s, 1 - s), cell + float2(1 - s, s)};
    Look o;
    for (int i = 0; i < 3; i++) {
        float3 r = random3(int3(int2(corner[i]), 7));
        float  a = (r.z - 0.5) * 2 * PI * turn;
        float2 center = float2(corner[i].x - corner[i].y * 0.5, corner[i].y * 0.8660254) / 3.4641016;
        place_tap(o, i, uv, change, x, y, center, r.xy, float2(cos(a), sin(a)), 1);
    }
    float3 w = pow(saturate(float3(-z * s2, s - f.y * s2, s - f.x * s2)), max(sharpness, 1));
    w /= w.x + w.y + w.z;
    w = select(w < 0.02, float3(0), w);
    o.weight = w / (w.x + w.y + w.z);
    return o;
}

Look look_hex(Material_In m, float2 uv, float2 ux, float2 uy, float turn, float sharpness) {
    float3 x, y;
    surface_axes(m, ux, uy, x, y);
    return hexagons(uv, float4(ux, uy) * m.sharper, x, y, turn, sharpness);
}

Look look_hex_quick(Material_In m, float2 uv, float2 ux, float2 uy, float turn, float sharpness) {
    return by_chance(look_hex(m, uv, ux, uy, turn, sharpness), m.noise);
}

// Pieces of the picture around scattered points. The three nearest count, by how much nearer they are than the fourth, so
// each fades to nothing before another takes its place.
Look look_cells(Material_In m, float2 uv, float2 ux, float2 uy, float turn, float vary, float sharpness) {
    float3 x, y;
    surface_axes(m, ux, uy, x, y);
    float2 q = uv * 2, cell = floor(q);
    float  far[4] = {1e9, 1e9, 1e9, 1e9};
    float2 point_[4] = {float2(0), float2(0), float2(0), float2(0)}, number[4] = {float2(0), float2(0), float2(0), float2(0)};
    for (int i = 0; i < 25; i++) {
        float2 c = cell + float2(i % 5 - 2, i / 5 - 2), p = c + random3(int3(int2(c), 11)).xy, d = p - q;
        float  l = dot(d, d);
        for (int k = 0; k < 4; k++) if (l < far[k]) {
            for (int j = 3; j > k; j--) { far[j] = far[j - 1]; point_[j] = point_[j - 1]; number[j] = number[j - 1]; }
            far[k] = l; point_[k] = p; number[k] = c;
            break;
        }
    }
    Look o;
    float last = sqrt(far[3]);
    for (int t = 0; t < 3; t++) {
        float3 r = random3(int3(int2(number[t]), 13));
        float  a = (r.z - 0.5) * 2 * PI * turn, size = exp2(vary * (random3(int3(int2(number[t]), 17)).x * 2 - 1));
        place_tap(o, t, uv, float4(ux, uy) * m.sharper, x, y, point_[t] * 0.5, r.xy, float2(cos(a), sin(a)), size);
        o.weight[t] = pow(saturate(1 - sqrt(far[t]) / max(last, 1e-6)), max(sharpness * 0.5, 0.5));
    }
    float sum = o.weight.x + o.weight.y + o.weight.z;
    o.weight = sum > 1e-12 ? o.weight / sum : float3(1, 0, 0);
    return o;
}

Look look_cells_quick(Material_In m, float2 uv, float2 ux, float2 uy, float turn, float vary, float sharpness) {
    return by_chance(look_cells(m, uv, ux, uy, turn, vary, sharpness), m.noise);
}

// The picture on one side of a box. `n` tells front from back, so that nothing is mirrored.
void box_side(Material_In m, inout Look o, int to, int side, float3 p, float3 px, float3 py, float3 n, bool in_body) {
    int3   axes = side == 2 ? int3(0, 1, 2) : side == 0 ? int3(1, 2, 0) : int3(2, 0, 1);
    float  way = n[side] < 0 ? -1 : 1;
    float3 x = 0, y = 0;
    x[axes.x] = way;
    y[axes.y] = -1;  // pictures start at the top
    o.uv[to] = float2(p[axes.x] * way, -p[axes.y]);
    o.change[to] = float4(px[axes.x] * way, -px[axes.y], py[axes.x] * way, -py[axes.y]) * m.sharper;
    o.x[to] = in_body ? to_world(m, x) : x;
    o.y[to] = in_body ? to_world(m, y) : y;
}

float3 box_weights(float3 n, float sharpness) {
    float3 w = pow(max(abs(n), 1e-4), max(sharpness, 1));
    w /= w.x + w.y + w.z;
    w = select(w < 0.03, float3(0), w);  // what cannot be seen need not be read
    return w / (w.x + w.y + w.z);
}

Look look_box(Material_In m, float3 p, float3 px, float3 py, float3 n, float sharpness, float in_body) {
    Look o;
    for (int i = 0; i < 3; i++) box_side(m, o, i, i, p, px, py, n, in_body > 0);
    o.weight = box_weights(n, sharpness);
    return o;
}

int side_by_chance(float3 w, float noise) { return noise < w.x ? 0 : noise < w.x + w.y ? 1 : 2; }

Look look_box_quick(Material_In m, float3 p, float3 px, float3 py, float3 n, float sharpness, float in_body) {
    Look o = no_look();
    box_side(m, o, 0, side_by_chance(box_weights(n, sharpness), m.noise), p, px, py, n, in_body > 0);
    return o;
}

Look look_box_hex(Material_In m, float3 p, float3 px, float3 py, float3 n, float sharpness, float in_body) {
    Look o = look_box_quick(m, p, px, py, n, sharpness, in_body);
    return hexagons(o.uv[0], o.change[0], o.x[0], o.y[0], 1, 7);
}

Look look_box_hex_quick(Material_In m, float3 p, float3 px, float3 py, float3 n, float sharpness, float in_body) {
    return by_chance(look_box_hex(m, p, px, py, n, sharpness, in_body), frac(m.noise * 7.13 + 0.37));
}

Look look_grow(Material_In m, Look o, float from) {
    float far = clamp(log2(max(m.distance, 0.01) / max(from, 0.01)) * 0.5 + m.noise - 0.5, 0, 4);
    float size = exp2(-2 * floor(far + 0.5));
    for (int i = 0; i < 3; i++) { o.uv[i] *= size; o.change[i] *= size; }
    return o;
}

Look look_coarser(Look o, float mips) {
    float size = exp2(clamp(mips, -4, 12));
    for (int i = 0; i < 3; i++) o.change[i] *= size;
    return o;
}

// The two axes across which the planet's surface runs flattest here, so that a whole region has the same ones.
float2 world_uv(Material_In m, float size) {
    float3 a = abs(m.up);
    float2 p = a.z >= a.x && a.z >= a.y ? m.place.xy : a.x >= a.y ? m.place.yz : m.place.zx;
    return p / max(size, 0.01);
}

// ---------------------------------------------------------------- reading
//
// Layers hold the square root of colours. A folder of pictures takes two: colour with height, and slope with roughness
// and occlusion. All of them are read at the same places, so a stone has its own bumps wherever it was moved to.

// `slope` for the second part of a folder.
#if WHOLE_PICTURES
float4 read_tap(Look l, int i, float layer, bool slope = false) {
    return pictures.SampleGrad(tiling, float3(l.uv[i], slope ? layer + 1 : layer), l.change[i].xy, l.change[i].zw);
}
float4 read_mean(float layer) { return pictures.SampleLevel(tiling, float3(0.5, 0.5, layer), 16); }
float2 picture_state(Look l, float layer) { return float2(0, 1); }  // all of it is always there
float  read_height(float layer, float2 uv, float2 gx, float2 gy, bool first) {
    return pictures.SampleGrad(tiling, float3(uv, layer), gx, gy).a;
}
#else
float4 read_tap(Look l, int i, float layer, bool slope = false) {
    Page_Spot s = find_page(uint(layer), l.uv[i], l.change[i].xy, l.change[i].zw, page_asks);
    if (slope) return read_detail_page(s);
    return read_color_page(s);
}
float4 read_mean(float layer) { return page_mean(uint(layer), 0); }
float2 picture_state(Look l, float layer) {
    float2 o = 0;
    for (int i = 0; i < 3; i++) if (l.weight[i] > 0) {
        Page_Spot s = find_page(uint(layer), l.uv[i], l.change[i].xy, l.change[i].zw, page_asks);
        o += float2(s.late, s.there ? 1 : 0) * l.weight[i];
    }
    return o;
}
float  read_height(float layer, float2 uv, float2 gx, float2 gy, bool first) {
    return read_color_page(find_page(uint(layer), uv, gx, gy, page_asks && first)).a;
}
#endif

Look look_sharpen(Look o, float layer, float contrast) {
    float3 high = -1;
    for (int i = 0; i < 3; i++) if (o.weight[i] > 0) high[i] = o.weight[i] + contrast * read_tap(o, i, layer).a;
    float  top = max(high.x, max(high.y, high.z)) - max(contrast * 0.3, 0.02);
    // The last factor lets each go to nothing where it stops counting.
    float3 w = max(high - top, 0) * saturate(o.weight * 20);
    o.weight = w / max(w.x + w.y + w.z, 1e-6);
    return o;
}

float4 read_picture(Look l, float layer) {
    float4 sum = 0;
    for (int i = 0; i < 3; i++) if (l.weight[i] > 0) sum += read_tap(l, i, layer) * l.weight[i];
    return sum;
}

// rgb: linear colour, a: height.
float4 read_colors(Look l, float layer, float keep_contrast) {
    float4 c = read_picture(l, layer);
    if (keep_contrast > 0) {
        // A mean of several varies less than each of them; what is missing is known (Heitz and Neyret 2018).
        float4 mean = read_mean(layer);
        c = saturate(mean + (c - mean) * lerp(1, rsqrt(max(dot(l.weight, l.weight), 0.33)), saturate(keep_contrast)));
    }
    return float4(c.rgb * c.rgb, c.a);
}

struct Detail {
    float3 bump;
    float  roughness, occlusion;
};

Detail read_details(Material_In m, Look l, float layer, float strength) {
    Detail o = {float3(0), 0, 0};
    for (int i = 0; i < 3; i++) if (l.weight[i] > 0) {
        float4 t = read_tap(l, i, layer, true);
        float2 s = slope_of(t.xy) * strength;
        o.bump += (l.x[i] * s.x + l.y[i] * s.y) * l.weight[i];
        o.roughness += t.z * l.weight[i];
        o.occlusion += t.w * l.weight[i];
    }
    o.bump = along_surface(m, o.bump);
    return o;
}

float3 read_bump(Material_In m, Look l, float layer, float strength) {
    float3 bump = 0;
    for (int i = 0; i < 3; i++) if (l.weight[i] > 0) {
        float2 s = slope_of(read_tap(l, i, layer).xy) * strength;
        bump += (l.x[i] * s.x + l.y[i] * s.y) * l.weight[i];
    }
    return along_surface(m, bump);
}

// Walks along the ray through the heights of a picture until it is below them, then finds the spot between the last two
// steps. `depth` is a share of the width of the picture.
float2 parallax(Material_In m, float2 uv, float2 ux, float2 uy, float layer, float depth, float steps, float fade) {
    float strength = depth * saturate(2 - 2 * m.distance / max(fade, 0.01));
    if (strength <= 0) return uv;
    float3 x, y;
    surface_axes(m, ux, uy, x, y);
    float  c = saturate(dot(m.view, m.normal));
    // At flat angles the way through the picture would become endless.
    float2 way = -float2(dot(m.view, x), dot(m.view, y)) / max(c, 0.2) * strength;
    int    count = clamp(int(lerp(steps, steps * 0.35, c)), 4, 64);
    float2 gx = ux * m.sharper, gy = uy * m.sharper;
    float  part = 1 / float(count), above = 0, t = 0;
    for (int i = 0; i <= count; i++) {
        t = float(i) * part;
        float gap = (1 - t) - read_height(layer, uv + way * t, gx, gy, i == 0);
        if (gap <= 0) {
            if (i > 0) t -= part * gap / min(gap - above, -1e-5);
            break;
        }
        above = gap;
    }
    return uv + way * clamp(t, 0, 1);
}

float2 turn_uv(float2 uv, float turns, float2 pivot) {
    float  s = sin(turns * 2 * PI), c = cos(turns * 2 * PI);
    float2 q = uv - pivot;
    return float2(c * q.x - s * q.y, s * q.x + c * q.y) + pivot;
}

float2 mirror_uv_tiles(float2 uv) { return 1 - abs(frac(uv * 0.5) * 2 - 1); }

float2 atlas_uv(float2 uv, float2 fields, float number) {
    float2 n = max(floor(fields + 0.5), 1);
    float  i = floor(number + 0.5);
    // Stay off the edges, or the next field bleeds in.
    return (clamp(frac(uv), 0.01, 0.99) + float2(safe_mod(i, n.x), safe_mod(floor(i / n.x), n.y))) / n;
}

// ---------------------------------------------------------------- masks

float facing(Material_In m, float power, float least, float3 bump) {
    float c = saturate(dot(bumped_normal(m, bump), m.view));
    return least + (1 - least) * pow(max(1 - c, 0), max(power, 0.01));
}

// Share of the second of two surfaces with heights. 0 and 1 stay what they are whatever the heights say.
float height_share(float share, float a, float b, float contrast) {
    float c = max(contrast, 0.01);
    return saturate(0.5 + 0.5 * (saturate(b) - saturate(a) + (saturate(share) * 2 - 1) * (1 + c)) / c);
}

float curvature(Material_In m, float strength) {
    float3 nx = STEP_X(m.normal), ny = STEP_Y(m.normal);
    return clamp((safe_div(dot(nx, m.dx), dot(m.dx, m.dx)) + safe_div(dot(ny, m.dy), dot(m.dy, m.dy))) * 0.5 * strength, -1, 1);
}

// Gusts that run over the land; the base stands still, the top leans with the wind.
float3 wind_bend(Material_In m, float amount, float stiffness, float flutter) {
    float  speed = length(m.wind), y = max(m.rest.y, 0);
    if (speed < 0.01) return 0;
    float  gust = m.gust;
    float  lean = min(speed * speed, 400) * gust * 0.002 * pow(y, max(stiffness, 0.5));
    float  a = 2 * PI * (1.3 * m.time + m.random + dot(m.rest, float3(0.9, 0.7, 1.1)));
    float3 shake = float3(sin(a), cos(a * 2 + 1), sin(a + 2)) * 0.012 * min(speed * gust * 0.2, 2) * y * flutter;
    return (m.wind / speed * min(lean, y) + shake) * amount;
}

// ---------------------------------------------------------------- patterns

// x: inside a brick, y: a number for each, zw: place in it.
float4 bricks(float2 uv, float2 ux, float2 uy, float2 count, float gap, float shift, float soft) {
    float2 q = uv * count;
    float  row = floor(q.y);
    q.x += safe_mod(row, 2.0) * shift;
    float2 cell = floor(q), f = q - cell;
    // The gap is as wide across as up; edges are never sharper than a pixel.
    float2 wide = gap * float2(count.x / max(count.y, 1e-6), 1), pixel = (abs(ux) + abs(uy)) * count;
    float2 edge = min(f, 1 - f) - wide * 0.5, s = max(soft * float2(count.x / max(count.y, 1e-6), 1), pixel) + 1e-5;
    float2 in_ = saturate(edge / s + 0.5);
    return float4(in_.x * in_.y, random3(int3(int2(cell), 3)).x, f);
}

float3 flakes(Material_In m, float3 p, float3 px, float3 py, float size, float strength) {
    float3 q = p / max(size, 1e-5);
    float  pixel = max(length(px), length(py)) / max(size, 1e-5);
    float  shown = saturate(2 - pixel);  // many in one pixel are only roughness
    if (shown <= 0) return 0;
    float3 r = random3(int3(floor(q))) * 2 - 1;
    return along_surface(m, r) * strength * shown;
}
#endif
