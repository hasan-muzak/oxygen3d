// For tests: how much of the light that falls on a surface leaves it again.
#include "lighting_common.slang"

struct Case {
    uint  kind;
    float size;  // angular radius of the light
};

ConstantBuffer<Case> test;
RWTexture2D<float4>  output;  // x: angle of the view, y: roughness

[shader("compute")]
[numthreads(8, 8, 1)]
void furnace(uint3 id : SV_DispatchThreadID) {
    float2 size;
    output.GetDimensions(size.x, size.y);
    if (any(float2(id.xy) >= size)) return;
    Surface s = {float3(1), float3(0, 0, 1), (float(id.y) + 0.5) / size.y, 1, test.kind};
    float c = (float(id.x) + 0.5) / size.x;
    // Both halves are alike, so one is enough.
    float3 v = float3(sqrt(1 - c * c), 0, c), sum = 0;
    // Finer towards the mirror direction, where a smooth surface reflects.
    const int N = 384, M = 768;
    float3 r = float3(-v.x, 0, v.z), x = float3(r.z, 0, -r.x), y = float3(0, 1, 0);
    for (int i = 0; i < N; i++) {
        float a0 = PI * pow(float(i) / N, 3), a1 = PI * pow(float(i + 1) / N, 3), a = (a0 + a1) * 0.5;
        for (int j = 0; j < M / 2; j++) {
            float p = 2 * PI * (float(j) + 0.5) / M;
            float3 l = r * cos(a) + (x * cos(p) + y * sin(p)) * sin(a);
            sum += reflect_light(s, v, l, test.size) * sin(a) * (a1 - a0) * 4 * PI / M;
        }
    }
    output[id.xy] = float4(sum, 1);
}
