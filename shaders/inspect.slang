// Shows textures between the passes, for debug views.
#include "lighting_common.slang"

struct Inspect {
    uint4 what;  // x: see below, y: level of the pyramid
};

ConstantBuffer<Frame>   frame;
ConstantBuffer<Inspect> k;
Texture2D<float4>       source;
Texture2D<float4>       other;
Texture2D<float>        depth;
RWTexture2D<float4>     output;
Texture2DArray<float4>  pages;  // only for 7

[shader("compute")]
[numthreads(8, 8, 1)]
void inspect(uint3 id : SV_DispatchThreadID) {
    uint w, h, sw, sh;
    output.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    source.GetDimensions(sw, sh);
    float2 uv = (float2(id.xy) + 0.5) / float2(w, h);
    int3   p = int3(int2(uv * float2(sw, sh)), 0);
    float4 s = source.Load(p);
    float3 c = s.rgb;
    switch (k.what.x) {
    case 0: {  // motion: hue is the direction, brightness the length; 5 percent of the width is full
        float l = length(s.xy), a = atan2(s.y, s.x);
        c = saturate(l * 20) * (0.5 + 0.5 * cos(a + float3(0, 2.094, 4.189)));
        break;
    }
    case 1: c = float3(s.x); break;                          // one number
    case 6: c = float3(1 - s.x); break;                      // how far something can be trusted, from the doubt
    case 2: c = float3(uv.x < 0.5 ? saturate(other.Load(p).z * 1.6) : s.z); break;  // left before the filter, right after it
    case 3: c = depth.Load(int3(int2(uv * float2(frame.size.xy)), 0)) > 0 ? from_octahedron(s.xy * 2 - 1) * 0.5 + 0.5 : float3(0); break;
    case 4: {  // distance, one colour cycle per power of two
        uint levels;
        source.GetDimensions(k.what.y, sw, sh, levels);
        float z = source.Load(int3(int2(uv * float2(sw, sh)), int(k.what.y))).x;
        c = z > 0 ? 0.5 + 0.5 * cos(log2(frame.view.y / z) * 2 * PI + float3(0, 2.094, 4.189)) : float3(0);
        break;
    }
    case 7: {  // one layer of a pool of pages, as a square, with a line around each. Colours lie there as their square root
        float2 at = (float2(id.xy) + 0.5 - 0.5 * float2(float(w) - float(h), 0)) / float(h);
        uint   layers, levels;
        pages.GetDimensions(0, sw, sh, layers, levels);
        if (any(at < 0) || any(at >= 1) || k.what.y >= layers) { c = 0.02; break; }
        uint2 texel = uint2(at * float2(sw, sh));
        c = any(texel % k.what.z < uint(ceil(float(sw) / float(h)))) ? float3(0) : pages.Load(int4(int2(texel), int(k.what.y), 0)).rgb;
        break;
    }
    case 5: c = s.a < 0 ? float3(-s.a / 16, 0, 0) : float3(0, s.a / 16, s.a / 16); break;  // blur: red in front, blue-green behind
    }
    // The last step encodes debug pictures with 1 / 2.2.
    output[id.xy] = float4(pow(saturate(c), 2.2), 1);
}
