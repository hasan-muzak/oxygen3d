// Only for tests/material_models_test.odin: adds up what each way to reflect light sends back when the same light comes
// from everywhere. A white surface may give back all of it, and never more.
#define MODELS 1
#include "common.slang"
#include "lighting_common.slang"

struct Case {
    uint  model;
    float roughness, slope;  // slope: cosine between the normal and the eye
    float white;             // colour of the body
    float4 extra;
};

StructuredBuffer<Case>    cases;
RWStructuredBuffer<float> sums;

[shader("compute")]
[numthreads(1, 1, 1)]
void add_up(uint3 id : SV_DispatchThreadID) {
    Case   c = cases[id.x];
    float3 normal = float3(0, 0, 1), v = float3(sqrt(1 - c.slope * c.slope), 0, c.slope);
    Surface s = {};
    s.albedo = c.white;
    s.normal = normal;
    s.roughness = c.roughness;
    s.occlusion = 1;
    s.kind = SOLID;
    s.model = c.model;
    s.specular = 0.5;
    s.extra = c.extra;
    if (c.model == COAT_MODEL) s.extra.zw = octahedron(normal);
    const uint DOWN = 256, AROUND = 512;
    float sum = 0;
    // The whole ball, since light also gets through from behind.
    for (uint i = 0; i < DOWN * 2; i++) for (uint j = 0; j < AROUND; j++) {
        float z = 1 - (float(i) + 0.5) / float(DOWN), a = (float(j) + 0.5) / float(AROUND) * 2 * PI, r = sqrt(max(1 - z * z, 0));
        sum += reflect_light_special(s, v, float3(r * cos(a), r * sin(a), z), 0).x;
    }
    sums[id.x] = sum * 2 * PI / float(DOWN * AROUND);
}
