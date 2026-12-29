// The current of rivers around the camera: how fast the water runs, eddies
// included, and the foam it carries along. A square that moves with the camera;
// a texel keeps its place on the ground until the square has left it.
#include "planet.slang"
#include "water_common.slang"

// Must match Current_Constants in engine/render/water.odin.
struct Current {
    int4   origin;  // xyz: the camera in fixed point, w: 1 to forget everything
    float4 rest;    // xyz: what the fixed point leaves over (m), w: seconds of this step
    int4   cell;    // xy: the camera's texel, zw: how far that moved since the last step
    float4 inside;  // xy: the camera's place in its texel (m)
};

ConstantBuffer<Water>    water;
ConstantBuffer<Current>  current;
StructuredBuffer<Fall>   falls;
Texture2D<float4>        previous;
Texture2D<float4>        rapids;
RWTexture2D<float4>      next;   // r: foam, g: bubbles below it, ba: metres per second east and north
SamplerState             tiling;

// Sharp enough that threads of foam survive many steps.
float2 carried(float2 texel) {
    float2 middle = floor(texel - 0.5) + 0.5, f = texel - middle;
    float2 w0 = f * (-0.5 + f * (1 - 0.5 * f)), w1 = 1 + f * f * (-2.5 + 1.5 * f);
    float2 w3 = f * f * (-0.5 + 0.5 * f), w2 = 1 - w0 - w1 - w3, w12 = w1 + w2;
    float2 a = (middle - 1) / CURRENT_SIZE, b = (middle + w2 / w12) / CURRENT_SIZE, c = (middle + 2) / CURRENT_SIZE;
    float2 sum = previous.SampleLevel(tiling, b, 0).rg * w12.x * w12.y
        + previous.SampleLevel(tiling, float2(b.x, a.y), 0).rg * w12.x * w0.y + previous.SampleLevel(tiling, float2(b.x, c.y), 0).rg * w12.x * w3.y
        + previous.SampleLevel(tiling, float2(a.x, b.y), 0).rg * w0.x * w12.y + previous.SampleLevel(tiling, float2(c.x, b.y), 0).rg * w3.x * w12.y;
    float share = w12.x * w12.y + w12.x * (w0.y + w3.y) + w12.y * (w0.x + w3.x);
    return saturate(sum / share);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void step(uint3 id : SV_DispatchThreadID) {
    int n = int(CURRENT_SIZE), half_n = n / 2;
    int2 from = ((int2(id.xy) - current.cell.xy + half_n) & (n - 1)) - half_n;
    float2 p = (float2(from) + 0.5) * CURRENT_CELL - current.inside.xy; // east and north of the camera
    float4 flow = flow_at(current.origin.xyz, current.rest.xyz + water.east.xyz * p.x + water.north.xyz * p.y, MAX_OCTAVES);
    float2 run = float2(flow.x, -flow.y) * RUN;
    float  speed = length(run), dt = current.rest.w, t = water.east.w;
    float2 pattern = water.pattern.xy + p;
    float  source = 0, air = 0;
    [branch] if (speed > 0.05) {
        // Eddies: along the lines of equal height of a wave pattern, so they
        // neither gather nor thin out the water.
        float2 a = rapids.SampleLevel(tiling, pattern / 128 + float2(0.0021, -0.0013) * t, 2).yz;
        float2 b = rapids.SampleLevel(tiling, pattern.yx / 64 - float2(0.0032, 0.0027) * t, 2).yz;
        run += (float2(a.y, -a.x) * 0.012 + float2(b.x, -b.y) * 0.008) * min(speed, 5);
        // Waves break where they stand too high.
        float3 wave = standing_waves(rapids, tiling, pattern, run, t, 1);
        float  high = smoothstep(0.15, 0.75, flow.z);
        source = high * 0.65 * smoothstep(1.2, 4, speed) * smoothstep(0, 1.6, wave.x - lerp(2.4, 0.7, high));
        air = source * 0.8;
    }
    // Falling water pushes the pool away from where it lands.
    for (int k = 0; k < int(water.pattern.z); k++) {
        Fall  f = falls[k];
        float3 side = cross(f.up.xyz, f.way.xyz);
        float2 way = float2(dot(f.way.xyz, water.east.xyz), dot(f.way.xyz, water.north.xyz));
        float2 wide = float2(dot(side, water.east.xyz), dot(side, water.north.xyz));
        float2 foot = p - float2(dot(f.edge.xyz, water.east.xyz), dot(f.edge.xyz, water.north.xyz)) - way * fallen(fall_time(f.way.w), THROW).x;
        float  half_wide = f.edge.w * 0.42;
        float2 off = foot - wide * clamp(dot(foot, wide), -half_wide, half_wide);
        float  far = length(off), reach = 3.5 + 0.09 * f.way.w;
        if (far > 60 || dot(foot, way) < -12) continue;
        // It comes in gusts.
        float  gust = 0.55 + 0.9 * rapids.SampleLevel(tiling, float2(dot(foot, wide) / 40 + f.up.w, t * 0.045), 3).w;
        run += off / max(far, 1) * (2.5 + 0.06 * f.way.w) * exp(-far / 14) * gust;
        source = max(source, saturate(1.6 * exp(-far * far / (reach * reach))) * gust);
        air = max(air, exp(-far / (reach * 1.6)));
    }

    float2 texel = float2(id.xy) + 0.5;
    int2   before = from + current.cell.zw;
    float2 old;
    if (current.origin.w != 0 || any(before < -half_n) || any(before >= half_n)) old = float2(smoothstep(0.2, 0.9, flow.z) * 0.35, flow.z * 0.4);
    else old = carried(texel - run * dt / CURRENT_CELL);
    // Bubbles burst; the ones below the surface last longer.
    old *= exp(-dt / float2(3.0, 6.0));
    old += (1 - old) * saturate(float2(source * 5, air * 2) * dt);
    next[id.xy] = float4(old, run);
}
