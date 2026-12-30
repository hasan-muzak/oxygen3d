// Smooths the stairs along edges of the finished picture by finding out which line they stand for. After SMAA 1x by
// Jimenez, Echevarria, Sousa and Gutierrez 2012; see docs/licences/smaa.txt. Three steps: where edges are, how much of
// each pixel lies on the other side of the line, and the mixing. engine/render/smaa.odin makes the two tables.
#include "common.slang"

struct Look {
    float4 size;   // xy: of the picture, zw: 1 / that
    float4 find;   // x: contrast that counts as an edge, y: how much lower that is along edges of the depth, or 0, z: how round corners become
    int4   steps;  // x: of the search along an edge, two pixels each, y: along a diagonal, or 0
};

ConstantBuffer<Look> k;
Texture2D<float4>    picture;
#if EDGES
Texture2D<float>     depth;
#else
Texture2D<float4>    edges;    // r: at the left side of the pixel, g: at its top
#endif
#if WEIGHTS
Texture2D<float4>    areas;
Texture2D<float4>    ends;
#endif
#if MIX
Texture2D<float4>    weights;
#endif
SamplerState         linear_clamp;

[shader("vertex")]
Screen vertex_main(uint id : SV_VertexID) { return screen_triangle(id); }

#if EDGES
float3 color(int2 p) { return picture.Load(int3(clamp(p, 0, int2(k.size.xy) - 1), 0)).rgb; }

float unlike(float3 a, float3 b) {
    float3 d = abs(a - b);
    return max(d.r, max(d.g, d.b));
}

float nearness(int2 p) {
    uint w, h;
    depth.GetDimensions(w, h);
    return depth.Load(int3(clamp(int2((float2(p) + 0.5) * k.size.zw * float2(w, h)), 0, int2(w, h) - 1), 0));
}

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target {
    int2   p = int2(i.position.xy);
    float2 least = k.find.x;
    if (k.find.y > 0) {
        // Where one thing ends in front of another, less contrast is enough; inside of one, more is needed.
        float z = nearness(p);
        float2 n = float2(nearness(p - int2(1, 0)), nearness(p - int2(0, 1)));
        least *= 2 * (1 - k.find.y * select(abs(n - z) > 0.05 * max(max(n, float2(z)), 1e-9), float2(1), float2(0)));
    }
    float3 c = color(p), l = color(p - int2(1, 0)), t = color(p - int2(0, 1));
    float2 d = float2(unlike(c, l), unlike(c, t));
    float2 found = step(least, d);
    if (found.x + found.y == 0) discard;
    // Beside a much stronger edge, a weak one is not seen.
    float2 most = max(d, float2(unlike(c, color(p + int2(1, 0))), unlike(c, color(p + int2(0, 1)))));
    most = max(most, float2(unlike(l, color(p - int2(2, 0))), unlike(t, color(p - int2(0, 2)))));
    found *= step(max(most.x, most.y), 2 * d);
    return float4(found, 0, 0);
}
#endif

#if WEIGHTS
float2 edge(int2 p) { return edges.Load(int3(p, 0)).rg; }

// The same with the reads between pixels that tell several edges at once; `p` is in pixels.
float2 between(float2 p) { return edges.SampleLevel(linear_clamp, p * k.size.zw, 0).rg; }

// How many pixels more the edge goes on after the last double step. The four edges around the place that was read
// follow from the two numbers, each of which is a sum of different shares of 32.
float rest(float2 e, bool forward) {
    return ends.Load(int3(int2(round(e * 32)) + int2(forward ? 33 : 0, 0), 0)).r * 2;
}

// Follows a horizontal edge from the pixel around `c` to the left (-1) or right (1). Returns the x of its end.
float follow_x(float2 c, float way) {
    float2 at = c + float2(way < 0 ? -0.25 : 1.25, -0.125), e = float2(0, 1);
    float  end = at.x + way * 2 * float(k.steps.x);
    while ((end - at.x) * way > 0 && e.y > 0.8281 && e.x == 0) {
        e = between(at);
        at.x += way * 2;
    }
    return at.x - way * (3.25 - rest(e, way > 0));
}

float follow_y(float2 c, float way) {
    float2 at = c + float2(-0.125, way < 0 ? -0.25 : 1.25), e = float2(1, 0);
    float  end = at.y + way * 2 * float(k.steps.x);
    while ((end - at.y) * way > 0 && e.x > 0.8281 && e.y == 0) {
        e = between(at);
        at.y += way * 2;
    }
    return at.y - way * (3.25 - rest(e.yx, way > 0));
}

// The share of the pixel, and of the one across the edge, on the wrong side of the line. `d`: pixels to both ends,
// `e1` and `e2`: which edges leave there, as read a quarter of a pixel to the side.
float2 area(float2 d, float e1, float e2) {
    float2 at = 16 * round(4 * float2(e1, e2)) + sqrt(d);
    return areas.SampleLevel(linear_clamp, (at + 0.5) / float2(160, 80), 0).rg;
}

// Follows stairs of one pixel each. x: how far, y: 1 if they ended there. `side` is where the other edge of a step lies.
float2 follow_stairs(int2 p, int2 way, int side, out float2 e) {
    float n = -1, on = 1;
    e = 0;
    while (n < float(k.steps.y - 1) && on > 0.9) {
        p += way;
        n += 1;
        e = float2(edge(p + int2(side, 0)).r, edge(p).g);
        on = dot(e, float2(0.5));
    }
    return float2(n, on);
}

float2 diagonal_area(float2 d, float2 e) {
    return areas.SampleLevel(linear_clamp, (float2(80, 0) + 20 * e + d + 0.5) / float2(160, 80), 0).rg;
}

float2 diagonals(int2 p, float2 e) {
    float2 sum = 0, end;
    float2 a = 0;
    if (e.r > 0) {
        a = follow_stairs(p, int2(-1, 1), 0, end);
        a.x += end.y > 0.9 ? 1 : 0;
    }
    float2 b = follow_stairs(p, int2(1, -1), 0, end);
    if (a.x + b.x > 2) {
        int2   l = p + int2(-int(a.x), int(a.x)), r = p + int2(int(b.x), -int(b.x));
        float2 cross_ = float2(2 * edge(l - int2(1, 0)).g + edge(l).r, 2 * edge(r + int2(1, 0)).g + edge(r + int2(1, -1)).r);
        sum += diagonal_area(float2(a.x, b.x), cross_ * float2(a.y < 0.9 ? 1 : 0, b.y < 0.9 ? 1 : 0));
    }
    a = follow_stairs(p, int2(-1, -1), 1, end);
    b = 0;
    if (edge(p + int2(1, 0)).r > 0) {
        b = follow_stairs(p, int2(1, 1), 1, end);
        b.x += end.y > 0.9 ? 1 : 0;
    }
    if (a.x + b.x > 2) {
        int2   l = p - int(a.x), r = p + int(b.x);
        float2 cross_ = float2(2 * edge(l - int2(1, 0)).g + edge(l - int2(0, 1)).r, 2 * edge(r + int2(1, 0)).g + edge(r + int2(1, 0)).r);
        sum += diagonal_area(float2(a.x, b.x), cross_ * float2(a.y < 0.9 ? 1 : 0, b.y < 0.9 ? 1 : 0)).gr;
    }
    return sum;
}

// Corners of things that really have some should stay.
float2 keep_corners(float2 w, float2 d, float4 near, float4 far) {
    float2 closer = step(d.xy, d.yx), r = (1 - k.find.z) * closer / (closer.x + closer.y);
    return w * saturate(1 - float2(dot(r, near.xy), dot(r, far.xy)));
}

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target {
    int2   p = int2(i.position.xy);
    float2 c = float2(p) + 0.5, e = edge(p);
    if (e.x + e.y == 0) discard;
    float4 w = 0;
    if (e.g > 0) {
        if (k.steps.y > 0) w.rg = diagonals(p, e);
        if (w.r + w.g == 0) {
            float  l = follow_x(c, -1), r = follow_x(c, 1);
            float2 d = abs(round(float2(l, r) - c.x));
            w.rg = area(d, between(float2(l, c.y - 0.25)).r, between(float2(r + 1, c.y - 0.25)).r);
            w.rg = keep_corners(w.rg, d, float4(between(float2(l, c.y + 1)).r, between(float2(r + 1, c.y + 1)).r, 0, 0),
                                         float4(between(float2(l, c.y - 2)).r, between(float2(r + 1, c.y - 2)).r, 0, 0));
        } else e.r = 0;  // a diagonal was found, which has both edges
    }
    if (e.r > 0) {
        float  t = follow_y(c, -1), b = follow_y(c, 1);
        float2 d = abs(round(float2(t, b) - c.y));
        w.ba = area(d, between(float2(c.x - 0.25, t)).g, between(float2(c.x - 0.25, b + 1)).g);
        w.ba = keep_corners(w.ba, d, float4(between(float2(c.x + 1, t)).g, between(float2(c.x + 1, b + 1)).g, 0, 0),
                                     float4(between(float2(c.x - 2, t)).g, between(float2(c.x - 2, b + 1)).g, 0, 0));
    }
    return w;
}
#endif

#if MIX
float3 light(int2 p) { return pow(picture.Load(int3(clamp(p, 0, int2(k.size.xy) - 1), 0)).rgb, 2.2); }

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target {
    int2   p = int2(i.position.xy), last = int2(k.size.xy) - 1;
    float2 here = weights.Load(int3(p, 0)).rb;  // across the top, across the left side
    float  right = p.x < last.x ? weights.Load(int3(p + int2(1, 0), 0)).a : 0, below = p.y < last.y ? weights.Load(int3(p + int2(0, 1), 0)).g : 0;
    float4 plain = picture.Load(int3(p, 0));
    if (here.x + here.y + right + below < 1e-5) return plain;
    // Only along the stronger way, and in linear light, as if the display had more pixels.
    bool   level = max(right, here.y) > max(below, here.x);
    float2 a = level ? float2(right, here.y) : float2(below, here.x);
    int2   step_ = level ? int2(1, 0) : int2(0, 1);
    float2 share = a / (a.x + a.y);
    float3 c = light(p);
    c = lerp(c, light(p + step_), a.x) * share.x + lerp(c, light(p - step_), a.y) * share.y;
    return float4(pow(c, 1 / 2.2), plain.a);
}
#endif
