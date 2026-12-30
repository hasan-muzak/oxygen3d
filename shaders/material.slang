// Landscape auto material; see engine/render/material.odin.
#ifndef OXYGEN_MATERIAL
#define OXYGEN_MATERIAL

static const int MAX_LAYERS = 8;
static const int MAX_RULES = 16;

struct Rule {
    float4 info;     // x: layer, y: how much the edge breaks up
    float4 ramps[6]; // two inputs each: slope, height, forest, moisture, cold, sand, hollow, flow, shade; last the number of rules
};

struct Layer {
    float4 average;  // rgb: mean colour, w: 1 / size (1/m)
    float4 offset;   // xyz: the camera's place in the texture, w: strength of the normals
    float4 more;     // x: how softly it meets others: over which difference in height, 0 to 1 being the height of its picture; y: number of its sheet
    float4 tint;     // of pictures in pages
};

struct Ground_Rules {
    Rule  rules[MAX_RULES];
    Layer layers[MAX_LAYERS];
};

struct Ground_Layers {
    float4 east, north, up; // the plane the textures lie on
    Layer  layers[MAX_LAYERS];
};

struct Weights {
    float4 low, high; // layers 0 to 3 and 4 to 7
};

// Lays the layers over each other in the order of the rules. Inputs are slope
// (degrees), height (m), the four masks, and hollows, running water and shade.
Weights ground_weights(Ground_Rules g, float2 place, float4 cover, float3 signs, float breakup) {
    float inputs[9] = {place.x, place.y, cover.x, cover.y, cover.z, cover.w, signs.x, signs.y, signs.z};
    float w[MAX_LAYERS] = {0, 0, 0, 0, 0, 0, 0, 0};
    int count = int(g.rules[0].ramps[5].z);
    for (int r = 0; r < count; r++) {
        Rule rule = g.rules[r];
        float weight = 1;
        for (int i = 0; i < 9; i++) {
            float2 ramp = (i & 1) == 0 ? rule.ramps[i / 2].xy : rule.ramps[i / 2].zw;
            if (ramp.x < -1e8) continue;
            weight *= smoothstep(0, 1, (inputs[i] - ramp.x) * ramp.y + breakup * rule.info.y);
        }
        for (int k = 0; k < MAX_LAYERS; k++) w[k] = lerp(w[k], k == int(rule.info.x) ? 1 : 0, weight);
    }
    Weights o;
    o.low = float4(w[0], w[1], w[2], w[3]);
    o.high = float4(w[4], w[5], w[6], w[7]);
    return o;
}

// Lays over it what somebody painted: how much of each layer, all together at most 1.
Weights paint_over(Weights w, Weights paint) {
    float rest = saturate(1 - dot(paint.low + paint.high, float4(1)));
    w.low = w.low * rest + paint.low;
    w.high = w.high * rest + paint.high;
    return w;
}

float layer_weight(Weights w, int i) {
    return i < 4 ? w.low[i] : w.high[i - 4];
}

float3 average_color(Layer layers[MAX_LAYERS], Weights w) {
    float3 c = 0;
    for (int i = 0; i < MAX_LAYERS; i++) c += layers[i].average.rgb * layer_weight(w, i);
    return c;
}

#endif
