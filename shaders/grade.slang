// Grading and tone mapping. Both turn one colour into another, so they are computed once for a small table
// whenever a number changes, and cost one lookup per pixel whatever is set. Colours come in linear, with Rec. 709
// primaries, exposed so that middle grey is 0.18, and leave encoded for the display.
#include "common.slang"
#include "display.slang"

// Must match Grade_Constants in engine/render/develop.odin.
struct Grade {
    float4 white;    // rgb: white balance, w: Tone
    float4 basic;    // x: factor of the exposure, y: contrast, z: saturation, w: vibrance
    float4 lift, gamma, gain;
    float4 shadows, middle, lights;  // w of shadows: how far bright colours fade to white
    float4 mix_red, mix_green, mix_blue;
    float4 film;     // x: contrast, y: shoulder, zw: solved so that grey and white land where they should
    float4 look;     // x: share of the table from a file, y: its texels along a side
};

ConstantBuffer<Grade>    g;
StructuredBuffer<float4> look;   // display colours, red fastest
RWTexture3D<float4>      table;

float3 encode_srgb(float3 c) {
    c = saturate(c);
    return select(c <= 0.0031308, c * 12.92, 1.055 * pow(max(c, 1e-9), 1 / 2.4) - 0.055);
}

// AgX, after Troy Sobotka; polynomial fit by Benjamin Wrensch. Bright colours turn pale
// instead of shifting in hue, which matters most around the sun. Its curve is already encoded.
float3 agx(float3 c) {
    c = float3(dot(c, float3(0.842479062253094, 0.0784335999999992, 0.0792237451477643)),
               dot(c, float3(0.0423282422610123, 0.878468636469772, 0.0791661274605434)),
               dot(c, float3(0.0423756549057051, 0.0784336, 0.879142973793104)));
    c = saturate((log2(max(c, 1e-10)) + 12.47393) / (4.026069 + 12.47393));
    float3 c2 = c * c, c4 = c2 * c2;
    c = 15.5 * c4 * c2 - 40.14 * c4 * c + 31.96 * c4 - 6.868 * c2 * c + 0.4298 * c2 + 0.1191 * c - 0.00232;
    // The base curve is as flat as a film negative; this is the print.
    c = pow(max(c, 0), 1.4);
    c = lerp(dot(c, LUMA), c, 1.25);
    c = float3(dot(c, float3( 1.19687900512017,   -0.0980208811401368, -0.0990297440797205)),
               dot(c, float3(-0.0528968517574562,  1.15190312990417,   -0.0989611768448433)),
               dot(c, float3(-0.0529716355144438, -0.0980434501171241,  1.15107367264116)));
    return saturate(c);
}

// The ACES 1 reference rendering and sRGB output as one curve between two matrices; fit by Stephen Hill.
float3 aces(float3 c) {
    c = float3(dot(c, float3(0.59719, 0.35458, 0.04823)), dot(c, float3(0.07600, 0.90834, 0.01566)), dot(c, float3(0.02840, 0.13383, 0.83777)));
    c = (c * (c + 0.0245786) - 0.000090537) / (c * (0.983729 * c + 0.4329510) + 0.238081);
    return float3(dot(c, float3(1.60475, -0.53108, -0.07367)), dot(c, float3(-0.10208, 1.10813, -0.00605)), dot(c, float3(-0.00327, -0.07276, 1.07602)));
}

// Khronos PBR Neutral, from its specification.
float3 neutral(float3 c) {
    const float START = 0.8 - 0.04;
    float low = min(c.r, min(c.g, c.b)), toe = low < 0.08 ? low - 6.25 * low * low : 0.04;
    c -= toe;
    float peak = max(c.r, max(c.g, c.b));
    if (peak < START) return c;
    float d = 1 - START, now = 1 - d * d / (peak + d - START);
    c *= now / peak;
    return lerp(c, float3(now), 1 - 1 / (0.15 * (peak - now) + 1));
}

// After Lottes 2016. The strongest channel follows the curve, the others keep their share of it but turn pale at the top.
float3 filmic(float3 c) {
    float peak = max(max(c.r, max(c.g, c.b)), 1e-8), x = pow(peak, g.film.x);
    float to = saturate(x / (pow(x, g.film.y) * g.film.z + g.film.w));
    float3 share = pow(c / peak, 1 / 1.1);
    return to * pow(lerp(share, float3(1), pow(to, 4)), 1.1);
}

float3 tone(float3 c, uint kind) {
    // Every curve gets the light it needs to show middle grey at sRGB 0.5.
    switch (kind) {
    case 0: return agx(c * 2.0);
    case 1: return encode_srgb(aces(c * 2.05));
    case 2: return encode_srgb(neutral(c * 1.40));
    case 3: return encode_srgb(filmic(c));
    }
    return encode_srgb(c);
}

float3 look_at(float3 c) {
    int   n = int(g.look.y);
    float3 p = saturate(c) * float(n - 1);
    int3  i = min(int3(p), n - 2);
    float3 f = p - float3(i), sum = 0;
    for (int k = 0; k < 8; k++) {
        int3 o = int3(k & 1, (k >> 1) & 1, k >> 2), q = i + o;
        float3 w = select(o == 1, f, 1 - f);
        sum += look[(q.z * n + q.y) * n + q.x].rgb * (w.x * w.y * w.z);
    }
    return sum;
}

float3 graded(float3 c) {
    c *= g.white.rgb * g.basic.x;
    c = max(float3(dot(c, g.mix_red.rgb), dot(c, g.mix_green.rgb), dot(c, g.mix_blue.rgb)), 0);
    // Contrast turns around middle grey, in stops, where it looks even.
    c = 0.18 * pow(c / 0.18, g.basic.y);
    float stops = log2(max(dot(c, LUMA), 1e-10) / 0.18);
    float dark = smoothstep(0.5, -4, stops), bright = smoothstep(-0.5, 4, stops);
    c *= g.shadows.rgb * dark + g.lights.rgb * bright + g.middle.rgb * (1 - dark - bright);
    // Lift, gamma and gain work on the exposed colour; lift moves black by that share of middle grey.
    c = 0.18 * pow(max(c * g.gain.rgb / 0.18 + g.lift.rgb, 0), 1 / g.gamma.rgb);
    float l = dot(c, LUMA), most = max(c.r, max(c.g, c.b)), least = min(c.r, min(c.g, c.b));
    float colorful = most > 0 ? (most - least) / most : 0;
    c = max(lerp(float3(l), c, max(g.basic.z * (1 + g.basic.w * (1 - colorful)), 0)), 0);
    return lerp(c, float3(dot(c, LUMA)), g.shadows.w * smoothstep(1, 6, stops));
}

[shader("compute")]
[numthreads(4, 4, 4)]
void bake(uint3 id : SV_DispatchThreadID) {
    uint n, h, d;
    table.GetDimensions(n, h, d);
    if (any(id >= n)) return;
    float3 c = saturate(tone(graded(from_table(float3(id) / float(n - 1))), uint(g.white.w)));
    if (g.look.x > 0) c = lerp(c, look_at(c), g.look.x);
    table[id] = float4(c, 1);
}

// For tests: the same without the table, for 64 colours.
RWStructuredBuffer<float4> colors;

[shader("compute")]
[numthreads(64, 1, 1)]
void exact(uint3 id : SV_DispatchThreadID) {
    colors[id.x] = float4(saturate(tone(graded(colors[id.x].rgb), uint(g.white.w))), 1);
}

// The same colours through the finished table.
Texture3D<float4> made;
SamplerState      linear_clamp;

[shader("compute")]
[numthreads(64, 1, 1)]
void looked_up(uint3 id : SV_DispatchThreadID) {
    colors[id.x] = float4(to_display(made, linear_clamp, colors[id.x].rgb), 1);
}
