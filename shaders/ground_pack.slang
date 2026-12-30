// Compresses pages of the ground after they were drawn: colours to BC1, bumps, and roughness with occlusion, to BC5. The ends
// of each block come from the smallest and the largest values in it, which is quick and good enough for ground.

struct Pack_Numbers {
    uint4 size;  // x: blocks along a page, y: words of a page, z: words of its colours, w: words of its bumps
};
ConstantBuffer<Pack_Numbers> k;
RWStructuredBuffer<uint>     blocks;
Texture2D<float4>            colors;
Texture2D<float4>            details;

uint pack_565(float3 c) {
    uint3 q = uint3(round(saturate(c) * float3(31, 63, 31)));
    return q.x << 11 | q.y << 5 | q.z;
}

float3 unpack_565(uint c) { return float3(c >> 11, (c >> 5) & 63u, c & 31u) / float3(31, 63, 31); }

uint2 pack_color(float3 c[16]) {
    float3 low = 1, high = 0, mean = 0;
    for (int i = 0; i < 16; i++) {
        low = min(low, c[i]);
        high = max(high, c[i]);
        mean += c[i] / 16;
    }
    // Which diagonal of the box around the colours they follow.
    float2 along = 0;
    for (int j = 0; j < 16; j++) along += (c[j].rb - mean.rb) * (c[j].g - mean.g);
    if (along.x < 0) { float t = low.r; low.r = high.r; high.r = t; }
    if (along.y < 0) { float t = low.b; low.b = high.b; high.b = t; }
    float3 inset = (high - low) / 16;
    uint a = pack_565(high - inset), b = pack_565(low + inset);
    if (a < b) { uint t = a; a = b; b = t; }
    if (a == b) return uint2(a | b << 16, 0);
    float3 from = unpack_565(a), way = unpack_565(b) - from;
    way /= dot(way, way);
    uint bits = 0;
    const uint ORDER[4] = {0, 2, 3, 1};
    for (int p = 0; p < 16; p++) bits |= ORDER[uint(round(saturate(dot(c[p] - from, way)) * 3))] << (p * 2);
    return uint2(a | b << 16, bits);
}

uint2 pack_number(float v[16]) {
    float low = 1, high = 0;
    for (int i = 0; i < 16; i++) {
        low = min(low, v[i]);
        high = max(high, v[i]);
    }
    uint a = uint(round(high * 255)), b = uint(round(low * 255));
    uint2 o = uint2(a | b << 8, 0);
    if (a == b) return o;
    float from = float(a) / 255, wide = float(a - b) / 255;
    for (uint p = 0; p < 16; p++) {
        uint step = uint(round(saturate((from - v[p]) / wide) * 7)), n = step == 0 ? 0 : step == 7 ? 1 : step + 1;
        uint at = 16 + p * 3;
        if (at < 32) {
            o.x |= n << at;
            if (at > 29) o.y |= n >> (32 - at);
        } else o.y |= n << (at - 32);
    }
    return o;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void pack(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    colors.GetDimensions(w, h);
    if (id.x * 4 >= w || id.y >= k.size.x) return;
    float3 c[16];
    float  x[16], y[16], z[16], t[16];
    for (int i = 0; i < 16; i++) {
        int3   p = int3(int2(id.xy) * 4 + int2(i & 3, i >> 2), 0);
        float4 d = details.Load(p);
        c[i] = colors.Load(p).rgb;
        x[i] = d.x; y[i] = d.y; z[i] = d.z; t[i] = d.w;
    }
    uint page = id.x / k.size.x, block = id.y * k.size.x + id.x % k.size.x, at = page * k.size.y;
    uint2 a = pack_color(c), b = pack_number(x), e = pack_number(y), f = pack_number(z), g = pack_number(t);
    uint  first = at + block * 2, second = at + k.size.z + block * 4, third = at + k.size.z + k.size.w + block * 4;
    blocks[first] = a.x; blocks[first + 1] = a.y;
    blocks[second] = b.x; blocks[second + 1] = b.y; blocks[second + 2] = e.x; blocks[second + 3] = e.y;
    blocks[third] = f.x; blocks[third + 1] = f.y; blocks[third + 2] = g.x; blocks[third + 3] = g.y;
}
