// Turns the coarse field of the CPU into the map that all of the weather reads, with
// variation finer than its cells: groups of clouds, edges of showers, banks of fog.
#include "weather_common.slang"

static const int FIELD = 64;

struct Cell { float4 layers[4]; };

ConstantBuffer<Weather>  weather;
StructuredBuffer<Cell>   cells;
Texture3D<float>         shape;
RWTexture2DArray<float4> map;
SamplerState             tiling;

float4 field(float2 at, int layer) {
    float2 p = clamp(at * FIELD - 0.5, 0, FIELD - 1.001), f = frac(p);
    int2 c = int2(p);
    f = f * f * (3 - 2 * f); // the cells must not show as creases
    int i = c.y * FIELD + c.x;
    return lerp(lerp(cells[i].layers[layer], cells[i + 1].layers[layer], f.x),
                lerp(cells[i + FIELD].layers[layer], cells[i + FIELD + 1].layers[layer], f.x), f.y);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void fill(uint3 id : SV_DispatchThreadID) {
    uint size, h, n;
    map.GetDimensions(size, h, n);
    float2 uv = (float2(id.xy) + 0.5) / float(size);
    float2 at = (uv * 2 - 1) * weather.up.w - float2(weather.east.w, weather.north.w);
    float3 q = weather.large.xyz + over_plane(weather, at, 0) * weather.large.w;
    // From far away, a texel is wider than the groups.
    float texel = 2 * weather.up.w / float(size) * weather.large.w * 128;
    float level = max(log2(texel), 0), shown = saturate(4 - level);
    float a = shape.SampleLevel(tiling, q, level) - 0.5;
    float b = shape.SampleLevel(tiling, q * 2.63 + 0.37 + a * 0.05, level + 1.4) - 0.5;
    float groups = (a * 0.65 + b * 0.35) * shown;

    float4 sky = field(uv, SKY), ground = field(uv, GROUND);
    // Neither a clear nor a closed sky has groups.
    float open = 4 * sky.x * (1 - sky.x);
    sky.x = saturate(sky.x + groups * 0.9 * open);
    sky.z = saturate(sky.z + (b * 0.8 + a * 0.4) * shown * 4 * sky.z * (1 - sky.z));
    // Rain falls from where the clouds are thick. Storms are cells with clear edges.
    float cell = lerp(1, smoothstep(-0.25, 0.2, groups), ground.w);
    sky.w *= max(1 + groups * 1.2, 0) * cell;
    sky.y = saturate(sky.y * lerp(1, lerp(0.55, 1, cell), ground.w) + groups * 0.12);
    ground.x = saturate(ground.x + b * shown * 2 * ground.x * (1 - ground.x));
    map[uint3(id.xy, SKY)] = sky;
    map[uint3(id.xy, GROUND)] = ground;
    map[uint3(id.xy, SNOW)] = field(uv, SNOW);
    map[uint3(id.xy, AIR)] = field(uv, AIR);
}
