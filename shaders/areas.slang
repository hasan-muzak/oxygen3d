// How bright each area of the picture is, for local exposure. A bilateral grid (Chen 2007): a small volume whose third axis
// is brightness, so that dark ground and the bright sky beside it do not mix, and no halo appears between them.
#include "common.slang"

struct Areas {
    float4 info;  // x: 1 when the picture is compressed
};

ConstantBuffer<Areas>  areas;
Texture2D<float4>      picture;
Texture3D<float2>      source;
RWTexture3D<float2>    output;  // x: sum of the brightness (stops from grey), y: weight
SamplerState           linear_clamp;

[shader("compute")]
[numthreads(8, 8, 1)]
void gather(uint3 id : SV_DispatchThreadID) {
    uint w, h, d;
    output.GetDimensions(w, h, d);
    if (id.x >= w || id.y >= h) return;
    float2 bins[32];
    for (uint k = 0; k < 32; k++) bins[k] = 0;
    for (int i = 0; i < 64; i++) {
        float2 uv = (float2(id.xy) + (float2(i & 7, i >> 3) + 0.5) / 8) / float2(w, h);
        float3 c = picture.SampleLevel(linear_clamp, uv, 0).rgb;
        if (areas.info.x > 0) c = expand(c);
        float l = log2(max(dot(c, LUMA), 1e-6) / 0.18), at = saturate((l + 12) / 20) * float(d - 1);
        uint  k = min(uint(at), d - 2);
        float f = at - float(k);
        bins[k] += float2(l, 1) * (1 - f);
        bins[k + 1] += float2(l, 1) * f;
    }
    for (uint z = 0; z < d; z++) output[uint3(id.xy, z)] = bins[z] / 64;
}

// Three texels wide in every direction; done twice.
[shader("compute")]
[numthreads(4, 4, 4)]
void spread(uint3 id : SV_DispatchThreadID) {
    uint w, h, d;
    output.GetDimensions(w, h, d);
    if (any(id >= uint3(w, h, d))) return;
    float2 sum = 0;
    for (int z = -1; z <= 1; z++) for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        int3 q = clamp(int3(id) + int3(x, y, z), 0, int3(w, h, d) - 1);
        sum += source.Load(int4(q, 0)) * exp2(-float(abs(x) + abs(y) + abs(z)));
    }
    output[id] = sum / 8;
}
