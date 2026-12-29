// Fills the volumes that hold how much cloud lies towards the sun and above, a few columns per frame.
#include "clouds_common.slang"

struct Columns {
    int4 place;  // xy: first column, z: level, w: distance between columns that are renewed
};

ConstantBuffer<Frame>     frame;
ConstantBuffer<Weather>   weather;
ConstantBuffer<Columns>   columns;
Texture2DArray<float4>    map;
Texture3D<float>          shape;
RWTexture3D<float2>       depths;
SamplerState              linear_clamp;
SamplerState              tiling;

// Optical depth from p along d, over a stretch, with steps that grow.
float cloud_between(float3 p, float3 d, float reach, int steps, float first_level) {
    float sum = 0, begin = 0;
    for (int i = 0; i < steps; i++) {
        float end = float(i + 1) / float(steps);
        end = reach * end * end;
        float3 q = p + d * (0.5 * (begin + end));
        float h = height_of(weather, frame, q);
        if (h > weather.layer.x && h < weather.layer.y) {
            Cloud_Maps m = cloud_maps(weather, map, linear_clamp, q);
            float level = max(first_level, log2(max((end - begin) * weather.shape.w * 128 * 0.5, 1)));
            float b = cloud_body(weather, shape, tiling, m, q, h, level);
            sum += cloud_mean(m, b) * cloud_weight(m, h, weather) * (end - begin);
        }
        begin = end;
        if (sum * weather.layer.w > 60) break;
    }
    return sum * weather.layer.w;
}

[shader("compute")]
[numthreads(4, 4, 8)]
void fill(uint3 id : SV_DispatchThreadID) {
    uint width, height, all;
    depths.GetDimensions(width, height, all);
    int slices = int(weather.steps.w), level = columns.place.z;
    int2 texel = int2(id.xy) * columns.place.w + columns.place.xy;
    if (int(id.z) >= slices || any(texel >= int(width))) return;

    // The copy of this texel that is nearest to the camera.
    float4 l = weather.levels[level];
    float2 away = (float2(texel) + 0.5) / float(width) - l.xy;
    float2 at = (away - round(away)) * l.w;
    float  y = float(id.z) / float(slices - 1);
    float  h = lerp(weather.layer.x, weather.layer.y, y);
    float3 p = over_plane(weather, at, h);

    float R = weather.center.w, r = R + h;
    float3 up = normalize(p + frame.up.xyz * (R + frame.view.x));
    float  mu = dot(up, frame.sun.xyz);
    float  room = weather.layer.y - h, cell = log2(max(l.w / float(width) * weather.shape.w * 128 * 0.5, 1));
    float  out_ = -r * mu + sqrt(max(r * r * mu * mu + room * (2 * R + weather.layer.y + h), 0));
    float2 depth = 0;
    if (mu > -0.12) depth.x = cloud_between(p, frame.sun.xyz, min(out_, 30000), 12, cell);
    depth.y = cloud_between(p, up, room, 6, cell);
    // Ice clouds dim the sun a little, too.
    float rise = weather.high.x + weather.high.y * 0.5 - h;
    float3 q = p + frame.sun.xyz * (-r * mu + sqrt(max(r * r * mu * mu + rise * (2 * R + 2 * h + rise), 0)));
    float  ice = weather_at(weather, map, linear_clamp, q, SKY).z;
    ice = ice_density(weather, shape, tiling, ice, q, height_of(weather, frame, q)) * weather.high.y * weather.high.z;
    depth.x += ice * 0.67 / max(abs(mu), 0.15);
    depths[uint3(uint2(texel), id.z + uint(level * slices))] = depth;
}
