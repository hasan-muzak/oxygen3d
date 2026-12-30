// Shows a finished picture of any size on a display of any other size. Each pass filters one direction, in light and not in display
// values, over as many texels as one pixel of the display covers; so nothing between two pixels is skipped, however large the
// picture is.
#include "common.slang"

struct Preview {
    float4 place;  // xy: first pixel of the picture on the target, zw: how many pixels it covers
    float4 info;   // x: 1 for the second pass, which goes up and down and gives display values
};

ConstantBuffer<Preview> p;
Texture2D<float4>       picture;

[shader("vertex")]
Screen vertex_main(uint id : SV_VertexID) { return screen_triangle(id); }

float3 to_light(float3 v) { return select(v <= 0.04045, v / 12.92, pow((v + 0.055) / 1.055, 2.4)); }
float3 to_display(float3 v) { return select(v <= 0.0031308, v * 12.92, 1.055 * pow(max(v, 1e-6), 1 / 2.4) - 0.055); }

// Catmull-Rom: leaves a picture alone when nothing has to be scaled.
float cubic(float x) {
    x = abs(x);
    return x < 1 ? (1.5 * x - 2.5) * x * x + 1 : x < 2 ? ((-0.5 * x + 2.5) * x - 4) * x + 2 : 0;
}

[shader("fragment")]
float4 fragment_main(Screen i) : SV_Target {
    int2 pixel = int2(i.position.xy - p.place.xy);
    if (any(i.position.xy < p.place.xy) || any(pixel >= int2(p.place.zw))) return float4(0, 0, 0, 1);
    uint w, h;
    picture.GetDimensions(w, h);
    bool  down = p.info.x > 0;
    int   texels = int(down ? h : w);
    float wide = float(texels) / (down ? p.place.w : p.place.z);  // texels for one pixel
    float reach = max(wide, 1), at = (float(down ? pixel.y : pixel.x) + 0.5) * wide - 0.5;
    float3 sum = 0;
    float  weights = 0;
    for (int k = int(ceil(at - 2 * reach)); k <= int(floor(at + 2 * reach)); k++) {
        int    q = clamp(k, 0, texels - 1);
        float  weight = cubic((float(k) - at) / reach);
        float3 c = picture.Load(int3(down ? int2(pixel.x, q) : int2(q, pixel.y), 0)).rgb;
        sum += (down ? c : to_light(c)) * weight;
        weights += weight;
    }
    float3 c = sum / weights;
    return float4(down ? to_display(saturate(c)) : c, 1);
}
