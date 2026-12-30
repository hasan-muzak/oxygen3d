// The wind as everything that bends in it feels it: grass, leaves, trees and materials. It is one field over the land, so a gust
// that lies down the grass is the one that shakes the tree behind it.
#ifndef OXYGEN_WIND
#define OXYGEN_WIND

// Smooth noise from 0 to 1 that repeats after `cells`, a power of two.
float wind_noise(float3 p, int cells) {
    float3 fl = floor(p), f = p - fl;
    int3   c = int3(fl);
    f = f * f * (3 - 2 * f);
    float v[2];
    for (int z = 0; z < 2; z++) {
        float row[2];
        for (int y = 0; y < 2; y++) {
            float ends[2];
            for (int x = 0; x < 2; x++) {
                uint3 k = uint3((c + int3(x, y, z)) & (cells - 1));
                uint  h = k.x * 0x8da6b343u ^ k.y * 0xd8163841u ^ k.z * 0xcb1ab31fu;
                h ^= h >> 15; h *= 0x2c1b3c6du; h ^= h >> 12;
                ends[x] = float(h & 0xffffu) / 65535.0;
            }
            row[y] = lerp(ends[0], ends[1], f.x);
        }
        v[z] = lerp(row[0], row[1], f.y);
    }
    return lerp(v[0], v[1], f.z);
}

// How strong the wind blows at a place right now, against its mean: from about 0.2 in a lull to 1.9 in a gust. `place` is in tiles
// of 512 m like frame.place, and `drift` is how far the gusts have come, in the same tiles. Everything repeats with them, so all
// factors here are whole numbers.
float gust_at(float3 place, float3 drift) {
    float broad = wind_noise((place - drift) * 8, 8);           // 64 m across
    float small = wind_noise((place - drift) * 64, 64);         // 8 m, along with them
    float quick = wind_noise((place - drift * 2) * 32 + 0.5, 32); // 16 m, overtaking
    float g = broad * 0.55 + quick * 0.3 + small * 0.15;
    return 0.2 + 1.7 * smoothstep(0.22, 0.78, g);
}

#endif
