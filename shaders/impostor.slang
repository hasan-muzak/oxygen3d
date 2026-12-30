// Far plants as one square that faces the viewer, with a picture of the plant from about where it is seen. A picture holds TILES x TILES
// of them, from all sides and from above. engine/render/impostor.odin bakes them and must match what is here.
#ifndef OXYGEN_IMPOSTOR
#define OXYGEN_IMPOSTOR

static const float IMPOSTOR_EDGE = 0.94;  // of a tile that is used, so that neighbours do not show in the smaller copies

// Directions of the upper half on a square from -1 to 1: level ones on its edge, straight up in the middle.
float2 impostor_square(float3 d) {
    d /= abs(d.x) + abs(d.y) + abs(d.z);
    return float2(d.x + d.z, d.x - d.z);
}

float3 impostor_direction(float2 p) {
    float3 d = float3((p.x + p.y) * 0.5, 0, (p.x - p.y) * 0.5);
    d.y = 1 - abs(d.x) - abs(d.z);
    return normalize(d);
}

// Right and up of a picture taken from `d`. Never asked for straight up.
void impostor_axes(float3 d, out float3 right, out float3 up) {
    right = normalize(cross(float3(0, 1, 0), d) + float3(1e-5, 0, 0));
    up = cross(d, right);
}

struct Impostor_Spot {
    float2 uv;     // in the whole picture
    float  inside; // 0 outside the tile
};

// `quad` is the place on the square, from -1 to 1, that faces `d`. `chance` picks one of the four pictures around that direction, each as
// often as it is near, which the filter over time turns into a blend.
Impostor_Spot impostor_spot(float2 quad, float3 d, uint tiles, float2 chance) {
    float2 g = (impostor_square(d) * 0.5 + 0.5) * float(tiles - 1);
    float2 tile = clamp(floor(g + chance), 0, float(tiles - 1));
    float3 right, up, r, u;
    impostor_axes(d, right, up);
    impostor_axes(impostor_direction(tile / float(tiles - 1) * 2 - 1), r, u);
    float3 p = right * quad.x + up * quad.y;
    float2 s = float2(dot(p, r), dot(p, u));
    Impostor_Spot o;
    o.inside = max(abs(s.x), abs(s.y)) < 1 ? 1 : 0;
    o.uv = (tile + float2(s.x, -s.y) * (0.5 * IMPOSTOR_EDGE) + 0.5) / float(tiles);
    return o;
}

#endif
