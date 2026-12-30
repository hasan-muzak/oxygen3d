// How much of its surroundings a point sees, from the depth of the picture. Ground truth ambient occlusion (Jimenez et
// al. 2016) with bent normals: in a few planes through the eye ray, the horizon on both sides gives the open part exactly.
// It only darkens light from all around. Everything larger than its reach is up to the probes.
#include "lighting_common.slang"

struct Near {
    float4 a;  // x: reach (m), y: strength, z: planes, w: steps on each side
    float4 b;  // xy: pixels of the depth below, z: levels of the pyramid, w: largest reach (half-size pixels)
};

// One plane alone may see more than everything; only the mean over all directions is a share. So the raw values
// have room above 1, and are cut off after the filter.
static const float ROOM = 1.6;

ConstantBuffer<Frame> frame;
ConstantBuffer<Near>  k;
Texture2D<float>      depth;     // full size, or the level below
Texture2D<float>      pyramid;   // nearest depth, from half size
Texture2D<float4>     normals;
Texture2D<float4>     raw;
SamplerState          linear_clamp;
RWTexture2D<float>    level;
RWTexture2D<float4>   output;    // xy: bent normal on an octahedron, z: share that is open

// The nearest of the four below, and of the row left over where the size below is odd.
[shader("compute")]
[numthreads(8, 8, 1)]
void shrink(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    level.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    int2  size = int2(k.b.xy), p = int2(id.xy) * 2;
    int2  n = 2 + int2((size.x & 1) == 1 && id.x == w - 1 ? 1 : 0, (size.y & 1) == 1 && id.y == h - 1 ? 1 : 0);
    if (n.x + n.y == 4) {
        float4 four = depth.Gather(linear_clamp, (float2(p) + 1) / float2(size));
        level[id.xy] = max(max(four.x, four.y), max(four.z, four.w));
        return;
    }
    float z = 0;
    for (int y = 0; y < n.y; y++) for (int x = 0; x < n.x; x++) z = max(z, depth.Load(int3(min(p + int2(x, y), size - 1), 0)));
    level[id.xy] = z;
}

float3 place(float2 pixel, float z) { return view_ray(frame, pixel / float2(frame.size.xy)) * (frame.view.y / z); }

[shader("compute")]
[numthreads(8, 8, 1)]
void find(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    output.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    // The nearest of the four pixels stands for all of them, as in the pyramid.
    int2  p = int2(id.xy) * 2, last = int2(frame.size.xy) - 1;
    float z = 0;
    for (int i = 0; i < 4; i++) {
        int2  q = min(int2(id.xy) * 2 + int2(i & 1, i >> 1), last);
        float d = depth.Load(int3(q, 0));
        if (d > z) { z = d; p = q; }
    }
    if (z <= 0) { output[id.xy] = float4(0.5, 0.5, 1 / ROOM, 0); return; }
    float3 n = from_octahedron(normals.Load(int3(p, 0)).xy * 2 - 1);
    float2 at = float2(p) + 0.5;
    float3 world = place(at, z), v = -normalize(world);
    float  deep = frame.view.y / z;
    // Far away a pixel is larger than the reach. The probes are farther apart there, too, so it may grow.
    float  reach = clamp(length(world) * 0.012, k.a.x, k.a.x * 6);
    float  pixels = min(reach / (deep * frame.view.w) * 0.5, k.b.w);  // half-size
    world += n * deep * frame.view.w * 0.5;  // off the surface, or it would hide itself
    float  nv = saturate(dot(n, v)), steep = 1.4 * sqrt(1 - nv * nv);  // 1.4: across the diagonal of a cell
    float3 right = normalize(frame.ray_x.xyz), up = normalize(frame.ray_y.xyz), bent = 0;
    int    planes = int(k.a.z), steps = int(k.a.w);
    float  turn = pixel_noise(float2(id.xy), frame.size.z), shift = pixel_noise(float2(id.yx) + 19, frame.size.z), open = 0;
    float2 half_size = float2(w, h), center = at * 0.5;
    for (int s = 0; s < planes; s++) {
        float  a = (float(s) + turn) * PI / float(planes);
        float2 o = float2(cos(a), sin(a));
        float3 d = right * o.x + up * o.y, across = normalize(d - v * dot(d, v)), axis = cross(across, v);
        float3 flat_ = n - axis * dot(n, axis);
        float  l = length(flat_);
        if (l < 1e-4) continue;
        float  tilt = (dot(across, flat_) < 0 ? -1 : 1) * acos(clamp(dot(flat_, v) / l, -1, 1));
        float  side[2];
        for (int e = 0; e < 2; e++) {
            float low = cos(tilt + (e == 0 ? -PI : PI) * 0.5), most = low;
            for (int i = 0; i < steps; i++) {
                float  x = (float(i) + shift) / float(steps), away = max(x * x * pixels, 1.0 + float(i));
                float2 q = center + float2(o.x, -o.y) * (e == 0 ? -away : away);
                if (any(q < 0) || any(q >= half_size)) break;
                int    mip = clamp(int(log2(away) - 2.5), 0, int(k.b.z) - 1);
                int2   cell = int2(q) >> mip;
                float  there = pyramid.Load(int3(cell, mip));
                if (there <= 0) continue;
                float3 to = place((float2(cell) + 0.5) * float(2 << mip), there) - world;
                // A cell holds its nearest corner, not its middle: on a slope that is too high by up to this much.
                to -= n * (frame.view.y / there * frame.view.w * float(1 << mip) * steep);
                float  far = length(to), c = dot(to, v) / max(far, 1e-5);
                // Fades out over the last part of the reach, so nothing pops when it comes closer.
                c = lerp(low, c, saturate((1 - far / reach) * 2.5));
                // Nothing is known about how thick things are. What lies behind the horizon that was found lowers it a little.
                most = c > most ? c : lerp(most, max(c, low), 0.05);
            }
            side[e] = acos(clamp(most, -1, 1));
        }
        float h0 = max(-side[0], tilt - PI * 0.5), h1 = min(side[1], tilt + PI * 0.5), ct = cos(tilt), st = sin(tilt);
        open += l * 0.25 * ((ct + 2 * h0 * st - cos(2 * h0 - tilt)) + (ct + 2 * h1 * st - cos(2 * h1 - tilt)));
        float t0 = (6 * sin(h0 - tilt) - sin(3 * h0 - tilt) + 6 * sin(h1 - tilt) - sin(3 * h1 - tilt) + 16 * st - 3 * (sin(h0 + tilt) + sin(h1 + tilt))) / 12;
        float t1 = (-cos(3 * h0 - tilt) - cos(3 * h1 - tilt) + 8 * ct - 3 * (cos(h0 + tilt) + cos(h1 + tilt))) / 12;
        bent += (across * t0 + v * t1) * l;
    }
    open = clamp(open / float(planes), 0, ROOM);
    float fade = smoothstep(1, 3, pixels);  // too small to see
    open = lerp(1, pow(open, k.a.y), fade);
    bent = dot(bent, bent) > 1e-6 ? normalize(lerp(n, normalize(bent), fade)) : n;
    output[id.xy] = float4(octahedron(bent) * 0.5 + 0.5, open / ROOM, 1);
}

// Averages neighbours on the same surface. The filter over time takes care of the rest.
[shader("compute")]
[numthreads(8, 8, 1)]
void smooth(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    output.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    int2   p = int2(id.xy), last = int2(w, h) - 1;
    float4 here = raw.Load(int3(p, 0));
    float  z = pyramid.Load(int3(p, 0));
    here.z = saturate(here.z * ROOM);
    if (z <= 0) { output[id.xy] = here; return; }
    // Slopes are allowed for: the change to both neighbours is taken where it is smaller.
    float  xa = pyramid.Load(int3(max(p - int2(1, 0), 0), 0)) - z, xb = pyramid.Load(int3(min(p + int2(1, 0), last), 0)) - z;
    float  ya = pyramid.Load(int3(max(p - int2(0, 1), 0), 0)) - z, yb = pyramid.Load(int3(min(p + int2(0, 1), last), 0)) - z;
    // At the border one of them is the pixel itself, and only the other one counts.
    float2 slope = float2(p.x > 0 && (p.x == last.x || abs(xa) < abs(xb)) ? -xa : xb, p.y > 0 && (p.y == last.y || abs(ya) < abs(yb)) ? -ya : yb);
    float3 sum = 0;
    float  open = 0, weight = 0;
    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
        int2   q = clamp(p + int2(x, y), 0, last);
        float  there = pyramid.Load(int3(q, 0)), off = abs(there - (z + dot(slope, float2(x, y)))) / z;
        float  g = exp(-0.22 * float(x * x + y * y)) * saturate(1 - off * 25);
        float4 r = raw.Load(int3(q, 0));
        open += r.z * g;
        sum += from_octahedron(r.xy * 2 - 1) * g;
        weight += g;
    }
    if (weight < 1e-3) { output[id.xy] = here; return; }
    output[id.xy] = float4(octahedron(normalize(sum)) * 0.5 + 0.5, saturate(open / weight * ROOM), 1);
}
