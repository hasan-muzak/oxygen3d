// From exposed colours to those of the display, through the table that grade.slang fills.
#ifndef OXYGEN_DISPLAY
#define OXYGEN_DISPLAY

// The table covers these stops of exposed light. Both ends lie where every tone curve is flat.
static const float TABLE_LOW = -13.5, TABLE_RANGE = 20;

float3 to_table(float3 c) { return saturate((log2(max(c, 1e-10)) - TABLE_LOW) / TABLE_RANGE); }

float3 from_table(float3 x) { return exp2(x * TABLE_RANGE + TABLE_LOW); }

float3 to_display(Texture3D<float4> table, SamplerState linear_clamp, float3 exposed) {
    uint w, h, d;
    table.GetDimensions(w, h, d);
    return table.SampleLevel(linear_clamp, to_table(exposed) * (float(w - 1) / float(w)) + 0.5 / float(w), 0).rgb;
}
#endif
