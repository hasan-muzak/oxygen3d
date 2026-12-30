// What moves while the shutter is open is smeared along its way. After McGuire et al. 2012 and Guertin et al. 2014: tiles
// hold the fastest movement around, so that things also blur over what stands still beside them.
#include "common.slang"

struct Blur {
    float4 share;  // x: of the camera's movement, y: of things that move by themselves, z: longest way (pixels), w: near plane
    float4 info;   // x: 1 when the picture is compressed, y: width of a tile (pixels), z: samples, w: 1 when `moved` is there
    uint4  step;   // x: number of the frame
};

ConstantBuffer<Blur> k;
Texture2D<float4>    picture;
Texture2D<float>     depth;
Texture2D<float2>    motion;  // see motion.slang
Texture2D<float2>    moved;
Texture2D<float2>    tiles;
RWTexture2D<float4>  output;
RWTexture2D<float2>  tiles_out;
SamplerState         linear_clamp;

// Half the way that is seen, in pixels of the output.
float2 way(int2 p, float2 size) {
    float2 all_ = motion.Load(int3(p, 0)), own = k.info.w > 0 ? moved.Load(int3(p, 0)) : float2(0);
    float2 v = ((all_ - own) * k.share.x + own * k.share.y) * size * 0.5;
    float  l = length(v);
    return l > k.share.z ? v * (k.share.z / l) : v;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void fastest(uint3 id : SV_DispatchThreadID) {
    uint w, h, mw, mh, ow, oh;
    tiles_out.GetDimensions(w, h);
    motion.GetDimensions(mw, mh);
    picture.GetDimensions(ow, oh);
    if (id.x >= w || id.y >= h) return;
    float2 scale = float2(mw, mh) / float2(ow, oh) * k.info.y;
    int2   from = int2(float2(id.xy) * scale), to = min(int2(ceil(float2(id.xy + 1) * scale)), int2(mw, mh));
    float2 most = 0;
    for (int y = from.y; y < to.y; y++) for (int x = from.x; x < to.x; x++) {
        float2 v = way(int2(x, y), float2(ow, oh));
        if (dot(v, v) > dot(most, most)) most = v;
    }
    tiles_out[id.xy] = most;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void smear(uint3 id : SV_DispatchThreadID) {
    uint w, h, tw, th, mw, mh;
    output.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    tiles.GetDimensions(tw, th);
    motion.GetDimensions(mw, mh);
    float2 size = float2(w, h), at = float2(id.xy) + 0.5;
    float4 here = picture.Load(int3(int2(id.xy), 0));
    // Tiles are read a little to the side, at random, which hides their borders.
    float  noise = pixel_noise(float2(id.xy), k.step.x), noise2 = pixel_noise(float2(id.yx) + 37, k.step.x);
    int2   tile = int2((at + (float2(noise, noise2) - 0.5) * k.info.y * 0.5) / k.info.y);
    float2 most = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        float2 v = tiles.Load(int3(clamp(tile + int2(x, y), 0, int2(tw, th) - 1), 0));
        if (dot(v, v) > dot(most, most)) most = v;
    }
    float longest = length(most);
    if (longest < 0.5) { output[id.xy] = here; return; }

    int2   p = int2(at / size * float2(mw, mh));
    float2 own = way(p, size);
    float  far = k.share.w / max(depth.Load(int3(p, 0)), 1e-9), fast = max(length(own), 0.5);
    int    n = int(k.info.z);
    float  weight = float(n) / (40 * fast) ;
    float3 sum = (k.info.x > 0 ? expand(here.rgb) : here.rgb) * weight;
    for (int i = 0; i < n; i++) {
        // Every second sample follows the pixel itself, which keeps turning things apart.
        float2 along = (i & 1) == 1 && fast > 0.5 ? own : most;
        float  t = lerp(-1.0, 1.0, (float(i) + noise) / float(n));
        float2 q = clamp(at + along * t, float2(0.5), size - 0.5);
        int2   m = min(int2(q / size * float2(mw, mh)), int2(mw, mh) - 1);
        float  d = k.share.w / max(depth.Load(int3(m, 0)), 1e-9), v = max(length(way(m, size)), 0.5), r = length(q - at);
        float  slack = 0.05 * min(d, far);
        float  before = saturate(1 - (d - far) / slack), behind = saturate(1 - (far - d) / slack);
        // Either the sample moves over this pixel, or this pixel moves and lets the sample through, or both do the same.
        float  a = before * saturate(1 - r / v) + behind * saturate(1 - r / fast)
                 + (1 - smoothstep(0.95 * v, 1.05 * v, r)) * (1 - smoothstep(0.95 * fast, 1.05 * fast, r)) * 2;
        float3 c = picture.SampleLevel(linear_clamp, q / size, 0).rgb;
        sum += (k.info.x > 0 ? expand(c) : c) * a;
        weight += a;
    }
    sum /= weight;
    output[id.xy] = float4(k.info.x > 0 ? compress(sum) : sum, 1);
}
