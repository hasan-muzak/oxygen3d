// Depth of field of a thin lens. At half the size of the picture, what lies before and behind the focus is gathered
// separately: things in front spread over what is sharp, things behind never do.
#include "common.slang"
#include "post_common.slang"

struct Defocus {
    float4 optics;  // x: focal length (m), y: its square / (2 * f-stop * width of the sensor), z: largest radius (half-size pixels), w: near plane (m)
    float4 shape;   // x: blades or 0, y: how round they are, z: 1 / squeeze, w: rings
    float4 info;    // x: 1 when the picture is compressed, y: width of a tile (half-size pixels), z: exaggeration, w: turn of the blades
};

ConstantBuffer<Defocus> k;
StructuredBuffer<Lens>  lens;
Texture2D<float4>       picture;
Texture2D<float>        depth;
Texture2D<float4>       half_;   // rgb: exposed light, a: signed radius in half-size pixels, below 0 in front of the focus
Texture2D<float2>       tiles;   // x: largest radius in front, y: behind
Texture2D<float4>       behind;
Texture2D<float4>       front;
RWTexture2D<float4>     output;
RWTexture2D<float4>     output2;
RWTexture2D<float2>     tiles_out;
SamplerState            linear_clamp;

float3 open_(float3 c) { return k.info.x > 0 ? expand(c) : c; }

// Radius of the disc that a point becomes, in pixels of a picture that is `width` wide.
float radius(float z, float width) {
    float focus = max(lens[0].focus, 2 * k.optics.x);
    float share = k.optics.y / (focus - k.optics.x) * k.info.z;  // of the picture's width, for things at infinity
    return share * width * (1 - focus * z / k.optics.w);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void prepare(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    output.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(w, h), t = 0.25 / float2(w, h);
    float  z = 0;
    uint   dw, dh;
    depth.GetDimensions(dw, dh);
    float3 sum = 0;
    float  weight = 0;
    // The nearest of the four decides, so that thin things in front stay whole. Bright pixels count for less, or they would flicker.
    for (int i = 0; i < 4; i++) {
        float2 q = uv + t * (float2(i & 1, i >> 1) * 2 - 1);
        z = max(z, depth.Load(int3(min(int2(q * float2(dw, dh)), int2(dw, dh) - 1), 0)));
        float3 c = open_(picture.SampleLevel(linear_clamp, q, 0).rgb);
        float  f = 1 / (1 + 0.1 * max(c.r, max(c.g, c.b)));
        sum += c * f;
        weight += f;
    }
    output[id.xy] = float4(sum / weight, clamp(radius(z, float(w)), -k.optics.z, k.optics.z));
}

[shader("compute")]
[numthreads(8, 8, 1)]
void widest(uint3 id : SV_DispatchThreadID) {
    uint w, h, sw, sh;
    tiles_out.GetDimensions(w, h);
    half_.GetDimensions(sw, sh);
    if (id.x >= w || id.y >= h) return;
    int    n = int(k.info.y);
    float2 most = 0;
    for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
        int2 p = min(int2(id.xy) * n + int2(x, y), int2(sw, sh) - 1);
        float r = half_.Load(int3(p, 0)).a;
        most = max(most, float2(-r, r));
    }
    tiles_out[id.xy] = most;
}

float2 around(int2 p) {
    uint w, h;
    tiles.GetDimensions(w, h);
    float2 most = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++)
        most = max(most, tiles.Load(int3(clamp(p + int2(x, y), 0, int2(w, h) - 1), 0)));
    return most;
}

// Radius of the opening at an angle, 1 at its corners.
float opening(float a) {
    if (k.shape.x < 3) return 1;
    float part = 2 * PI / k.shape.x, b = a + k.info.w;
    b -= part * floor(b / part);
    return lerp(cos(part * 0.5) / cos(b - part * 0.5), 1, k.shape.y);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void gather(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    output.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    float4 here = half_.Load(int3(int2(id.xy), 0));
    float2 most = around(int2(id.xy) / int(k.info.y));
    float  reach = max(most.x, most.y);
    if (reach < 0.5) {
        output[id.xy] = float4(here.rgb, 0);
        output2[id.xy] = 0;
        return;
    }
    float2 size = float2(w, h), at = float2(id.xy) + 0.5;
    int    rings = int(k.shape.w), count = 1 + 3 * rings * (rings + 1);
    float  area = reach * reach / float(count);  // of one sample, in units of pi
    float  own = max(here.a, 0);
    // The pixel itself is part of what lies behind, if only a little, so the sum is never empty.
    float4 far = float4(here.rgb, 1) * (here.a > 0 ? 1.0 : 0.001), near = float4(here.rgb, 1) * (here.a < 0 ? min(area / max(here.a * here.a, 0.25), 1) : 0);
    float  turn = pixel_noise(float2(id.xy), 0) * 2 * PI / float(6 * rings);
    for (int ring = 1; ring <= rings; ring++) for (int i = 0; i < 6 * ring; i++) {
        float  a = float(i) / float(6 * ring) * 2 * PI + turn, r = reach * float(ring) / float(rings);
        float2 d = float2(cos(a) * k.shape.z, sin(a)) * opening(a) * r;
        float4 s = half_.SampleLevel(linear_clamp, (at + d) / size, 0);
        // What is farther away than this pixel cannot be blurred over it more than the pixel itself is.
        float  back = s.a > own ? min(s.a, own + 0.5) : s.a;
        far += float4(s.rgb, 1) * saturate(back - r + 1) * (s.a > 0 ? 1 : 0);
        // Light of one point spreads over the area of its disc.
        near += float4(s.rgb, 1) * (s.a < 0 ? saturate(-s.a - r + 1) * min(area / max(s.a * s.a, 0.25), 1) : 0);
    }
    output[id.xy] = float4(far.rgb / far.a, 1);
    // Already multiplied by what it covers, or mixing it with an empty neighbour would darken the border.
    output2[id.xy] = float4(near.rgb / max(near.a, 1e-4), 1) * saturate(near.a);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void combine(uint3 id : SV_DispatchThreadID) {
    uint w, h, dw, dh;
    output.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    float4 sharp = picture.Load(int3(int2(id.xy), 0));
    float2 uv = (float2(id.xy) + 0.5) / float2(w, h), t = 1 / float2(w, h);
    depth.GetDimensions(dw, dh);
    float  r = radius(depth.Load(int3(int2(uv * float2(dw, dh)), 0)), float(w));
    // Four taps of one half-size pixel smooth the pattern of the rings.
    float4 far = 0, near = 0;
    for (int i = 0; i < 4; i++) {
        float2 q = uv + t * (float2(i & 1, i >> 1) * 2 - 1);
        far += behind.SampleLevel(linear_clamp, q, 0) * 0.25;
        near += front.SampleLevel(linear_clamp, q, 0) * 0.25;
    }
    float share = smoothstep(0.7, 2.5, r);
    if (share <= 0 && near.a <= 0.002) { output[id.xy] = sharp; return; }
    float3 c = lerp(open_(sharp.rgb), far.rgb, share);
    // Close to the focus, the disc is smaller than a half-size pixel, which would only soften it.
    near *= max(smoothstep(0.7, 2.5, -r), r > -0.7 ? 1 : 0);
    c = c * (1 - near.a) + near.rgb;
    output[id.xy] = float4(k.info.x > 0 ? compress(c) : c, 1);
}
