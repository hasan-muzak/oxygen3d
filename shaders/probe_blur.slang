// One layer of a probe: its surroundings as a surface of that roughness mirrors them, seen straight on.
#include "lighting_common.slang"

struct Blur {
    float4 info;  // x: layer of the roughness, y: samples, z: slot
};

ConstantBuffer<Blur>     blur;
Texture2D<float4>        around;
RWTexture2DArray<float4> light;
SamplerState             linear_clamp;

[shader("compute")]
[numthreads(8, 8, 1)]
void blur_probe(uint3 id : SV_DispatchThreadID) {
    uint w, h, n;
    light.GetDimensions(w, h, n);
    if (id.x >= w || id.y >= h) return;
    int  layer = int(blur.info.x), count = layer == 0 ? 1 : int(blur.info.y);
    uint slice = uint(blur.info.z) * uint(MIRROR_LAYERS) + uint(layer);
    float3 d = mirror_direction(float2(id.xy), float(w));
    float  roughness = float(layer) / float(MIRROR_LAYERS - 1), a = roughness * roughness;
    float3 t = normalize(cross(abs(d.z) < 0.9 ? float3(0, 0, 1) : float3(1, 0, 0), d)), b = cross(d, t);
    float4 sum = 0;
    float  weight = 0;
    for (int i = 0; i < count; i++) {
        float u = (float(i) + 0.5) / count, phi = float(i) * 2.399963229728653;
        float c = layer == 0 ? 1 : sqrt((1 - u) / (1 + (a * a - 1) * u)), s = sqrt(max(1 - c * c, 0));
        float3 m = t * (s * cos(phi)) + b * (s * sin(phi)) + d * c, l = 2 * dot(d, m) * m - d;
        float nl = dot(d, l);
        if (nl <= 0) continue;
        // Each sample stands for a part of the sphere and reads a level with texels of about that size.
        float level = 0;
        if (layer > 0) {
            float q = (c * a * a - c) * c + 1, share = a * a / (PI * q * q) / 4;
            level = clamp(0.5 * log2(float(w * h) / (4 * PI * share * count)) + 0.5, 0, 4);
        }
        sum += around.SampleLevel(linear_clamp, mirror_uv(l, float(w)), level) * nl;
        weight += nl;
    }
    light[uint3(id.xy, slice)] = sum / max(weight, 1e-6);
}
