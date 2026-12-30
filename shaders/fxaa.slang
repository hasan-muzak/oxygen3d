// Smooths the stairs along edges of the finished picture. After the idea of FXAA by Timothy Lottes: find the edge a
// pixel lies on, look for both of its ends, and shift the pixel by as much as the line would cover.
#include "common.slang"

Texture2D<float4> picture;
SamplerState      linear_clamp;

[shader("vertex")]
Screen vertex_main(uint id : SV_VertexID) { return screen_triangle(id); }

float light(float2 uv) { return dot(picture.SampleLevel(linear_clamp, uv, 0).rgb, float3(0.299, 0.587, 0.114)); }

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target {
    uint w, h;
    picture.GetDimensions(w, h);
    float2 t = 1 / float2(w, h), uv = i.uv;
    float m = light(uv), n = light(uv - float2(0, t.y)), s = light(uv + float2(0, t.y)), l = light(uv - float2(t.x, 0)), r = light(uv + float2(t.x, 0));
    float high = max(m, max(max(n, s), max(l, r))), low = min(m, min(min(n, s), min(l, r))), range = high - low;
    if (range < max(0.04, high * 0.125)) return picture.SampleLevel(linear_clamp, uv, 0);
    float nl = light(uv - t), nr = light(uv + t * float2(1, -1)), sl = light(uv + t * float2(-1, 1)), sr = light(uv + t);
    float across = abs(nl + nr - 2 * n) + 2 * abs(l + r - 2 * m) + abs(sl + sr - 2 * s);  // change along x
    float down = abs(nl + sl - 2 * l) + 2 * abs(n + s - 2 * m) + abs(nr + sr - 2 * r);
    bool  level = down >= across;
    float a = level ? n : l, b = level ? s : r;
    float2 side = level ? float2(0, t.y) : float2(t.x, 0), along = level ? float2(t.x, 0) : float2(0, t.y);
    float to_a = abs(a - m), to_b = abs(b - m), steep = max(to_a, to_b) * 0.25;
    if (to_a >= to_b) side = -side;
    float middle = 0.5 * (m + (to_a >= to_b ? a : b));
    // Walk along the edge both ways until the brightness leaves that of its middle.
    static const float STEPS[8] = {1, 1.5, 2, 2, 2, 4, 4, 8};
    float2 edge = uv + side * 0.5;
    float  reach[2], end[2];
    for (int way = 0; way < 2; way++) {
        float d = 0, e = 0;
        for (int k = 0; k < 8; k++) {
            d += STEPS[k];
            e = light(edge + along * d * (way == 0 ? -1 : 1)) - middle;
            if (abs(e) >= steep) break;
        }
        reach[way] = d;
        end[way] = e;
    }
    int   closer = reach[0] < reach[1] ? 0 : 1;
    float shift = (end[closer] < 0) != (m - middle < 0) ? 0.5 - reach[closer] / (reach[0] + reach[1]) : 0;
    // Single pixels are no edge, but stand out as well.
    float mean = (2 * (n + s + l + r) + nl + nr + sl + sr) / 12, dot_ = smoothstep(0, 1, saturate(abs(mean - m) / range));
    return picture.SampleLevel(linear_clamp, uv + side * max(shift, dot_ * dot_ * 0.75), 0);
}
