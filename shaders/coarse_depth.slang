// The nearest depth in every square of 8 x 8 pixels, for rays that search the picture.
Texture2D<float>    depth;
RWTexture2D<float>  coarse;

[shader("compute")]
[numthreads(8, 8, 1)]
void shrink(uint3 id : SV_DispatchThreadID) {
    uint2 size;
    depth.GetDimensions(size.x, size.y);
    float nearest = 0; // reversed: larger is nearer
    for (uint y = 0; y < 8; y += 2) for (uint x = 0; x < 8; x += 2) {
        uint2 at = min(id.xy * 8 + uint2(x + ((y >> 1) & 1), y), size - 1);
        nearest = max(nearest, depth.Load(int3(at, 0)));
    }
    coarse[id.xy] = nearest;
}
