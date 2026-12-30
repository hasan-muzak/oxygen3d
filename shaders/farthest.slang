// Farthest depth of every 2 x 2 pixels, again and again: what is behind that is hidden there. Far is 0 in a reversed depth, so it is
// the smallest value, and the sky hides nothing.
ConstantBuffer<uint4> size;  // xy: of the level below
Texture2D<float>      below;
SamplerState          linear_clamp;
RWTexture2D<float>    level;

[shader("compute")]
[numthreads(8, 8, 1)]
void shrink(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    level.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    int2 last = int2(size.xy) - 1, p = int2(id.xy) * 2;
    // A row that is left over where the size is odd belongs to the last texel.
    int2 n = 2 + int2((size.x & 1) == 1 && id.x == w - 1 ? 1 : 0, (size.y & 1) == 1 && id.y == h - 1 ? 1 : 0);
    if (n.x + n.y == 4 && all(size.xy >= 2)) {
        float4 four = below.Gather(linear_clamp, (float2(p) + 1) / float2(size.xy));
        level[id.xy] = min(min(four.x, four.y), min(four.z, four.w));
        return;
    }
    float z = 1e9;
    for (int y = 0; y < n.y; y++) for (int x = 0; x < n.x; x++) z = min(z, below.Load(int3(min(p + int2(x, y), last), 0)));
    level[id.xy] = z;
}
