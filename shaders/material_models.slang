// Ways to reflect light beyond the plain one of lighting_common.slang, which includes this file. Each is the plain one
// with something in front of it or in place of a part of it, and none sends back more light than it gets.
#ifndef OXYGEN_MATERIAL_MODELS
#define OXYGEN_MATERIAL_MODELS

// Must match Model in engine/material/ir.odin.
static const uint STANDARD_MODEL = 0, LEAF_MODEL = 1, COAT_MODEL = 2, STRETCHED_MODEL = 3, CLOTH_MODEL = 4, SUBSURFACE_MODEL = 5, UNLIT_MODEL = 6, GLASS_MODEL = 7;

// What the third and fourth target of the scene hold.
struct Special {
    float4 extra;  // varnish: how much, roughness, normal of the mesh; brushed: how much, angle; cloth: colour, roughness; skin: colour, thickness
    float4 glow;   // rgb: light of its own (cd/m2), a: 1 + model + 8 times (specular in 63 steps), so 0 says there is nothing here
};

// Half numbers are exact up to 2048.
Special pack_special(Surface s) {
    Special o;
    o.extra = s.extra;
    o.glow = float4(min(s.glow, 60000), 1 + float(s.model) + 8 * floor(saturate(s.specular) * 63 + 0.5));
    return o;
}

void unpack_special(inout Surface s, float4 extra, float4 glow) {
    if (glow.a < 0.5) return;
    uint code = uint(glow.a - 0.5);
    s.model = code & 7u;
    s.specular = float(code >> 3) / 63;
    s.extra = extra;
    s.glow = glow.rgb;
    // It said that light comes through, so that its back got a shadow; the rest is up to the model.
    if (s.model == SUBSURFACE_MODEL && s.kind == LEAF) s.kind = SOLID;
}

// An axis across the normal, the same wherever the normal is the same.
float3 any_tangent(float3 n) { return normalize(cross(n, abs(n.z) < 0.9 ? float3(0, 0, 1) : float3(1, 0, 0))); }

// The angle of a direction around the normal, and back. Both ways along a brushed line look the same.
float pack_tangent(float3 n, float3 t) {
    float3 x = any_tangent(n), y = cross(n, x);
    return frac(atan2(dot(t, y), dot(t, x)) / PI + 1);
}

float3 unpack_tangent(float3 n, float a) {
    float3 x = any_tangent(n), y = cross(n, x);
    return x * cos(a * PI) + y * sin(a * PI);
}

// GGX that is rougher one way than the other (Burley 2012), with the masking that belongs to it (Heitz 2014).
float ggx_stretched(float ax, float ay, float3 l, float3 v, float3 h) {
    float3 q = float3(h.x / ax, h.y / ay, h.z);
    float  k = dot(q, q);
    float  m = l.z * length(float3(ax * v.x, ay * v.y, v.z)) + v.z * length(float3(ax * l.x, ay * l.y, l.z));
    return 1 / (PI * ax * ay * k * k) * 0.5 / max(m, 1e-5);
}

// Fuzz (Estevez and Kulla 2017) with the masking of Neubelt and Pettineo. By itself it sends back up to 1.8 times what
// falls on it at flat angles; `fuzz_share` is a fit to that, within 0.03.
float fuzz(float roughness, float nl, float nv, float nh) {
    float a = max(roughness * roughness, 0.0225), s = sqrt(saturate(1 - nh * nh));
    return (2 + 1 / a) * pow(max(s, 1e-4), 1 / a) / (2 * PI) / (4 * max(nl + nv - nl * nv, 1e-4));
}

float fuzz_share(float roughness, float nv) {
    float r = max(roughness, 0.15), x = max(nv, 0.03);
    float a = 1.5798 + r * (-5.2778 + r * (2.5917 + r * (3.793 - r * 3.2114)));
    float b = -15.0231 + r * (47.5848 + r * (-64.8694 + r * 30.0018));
    float c = 4.3781 + r * (4.3677 - r * 4.8172);
    return exp(a + x * (b + x * (c + x * (-9.0413 + 3.8106 * r + x * 2.3212))));
}

// Varnish mirrors 4 % at right angles. This much gets through on one way: what its lobe does not send back, summed up
// over all directions, so that at flat angles nothing is taken away twice.
float through_coat(float coat, float roughness, float c) {
    float2 share = reflected_share(roughness, c);
    return 1 - coat * (0.04 * share.x + share.y);
}

// How much light gets through something thin from behind, for a thickness of 0 to 1.
float through_skin(float thickness) { return 0.5 * saturate(exp(-4 * thickness) - 0.018); }

// As reflect_light, for whatever the model is.
float3 reflect_light_special(Surface s, float3 v, float3 l, float size) {
    if (s.model == UNLIT_MODEL) return 0;
    float  nl = dot(s.normal, l), nv = max(dot(s.normal, v), 1e-3);
    float3 h = normalize(v + l);
    if (s.model == STRETCHED_MODEL) {
        if (nl <= 0) return 0;
        float3 t = unpack_tangent(s.normal, s.extra.y), u = cross(s.normal, t), f0 = reflectance(s);
        float  a = saturate(max(s.roughness * s.roughness, 0.004) + size * 0.5);
        float  ax = max(a * (1 + s.extra.x), 0.002), ay = max(a * (1 - s.extra.x), 0.002);
        float  lobe = ggx_stretched(ax, ay, float3(dot(t, l), dot(u, l), nl), float3(dot(t, v), dot(u, v), nv), float3(dot(t, h), dot(u, h), dot(s.normal, h)));
        float2 enter = reflected_share(s.roughness, nl), leave = reflected_share(s.roughness, nv);
        float3 inner = body_color(s) / PI * (1 - f0 * enter.x - enter.y) * (1 - f0 * leave.x - leave.y);
        return (inner + lobe * fresnel(f0, dot(v, h)) * bounced_mirror(f0, s.roughness, nv)) * nl;
    }
    if (s.model == SUBSURFACE_MODEL) {
        // Light goes in at one place and comes out at others, so it reaches around the edge of the shadow, the farther
        // the more of a colour comes back. Dividing by (1 + w)^2 keeps the sum the same.
        float3 w = 0.5 * saturate(s.extra.rgb), body = s.albedo;
        float  behind = through_skin(s.extra.a);
        float3 round = max(nl + w, 0) / ((1 + w) * (1 + w));
        s.albedo = 0;
        float2 enter = reflected_share(s.roughness, abs(nl)), leave = reflected_share(s.roughness, nv);
        float3 sum = nl > 0 ? reflect_light(s, v, l, size) : float3(0);
        float  f0 = 0.08 * s.specular;
        sum += body / PI * (1 - f0 * enter.x - enter.y) * (1 - f0 * leave.x - leave.y) * ((1 - behind) * round + behind * saturate(s.extra.rgb) * saturate(-nl));
        return sum;
    }
    float3 below = reflect_light(s, v, l, size);
    if (s.model == COAT_MODEL) {
        float3 n = from_octahedron(s.extra.zw);
        float  cl = dot(n, l), cv = max(dot(n, v), 1e-3);
        if (cl <= 0) return 0;
        float a = saturate(max(s.extra.y * s.extra.y, 0.002) + size * 0.5);
        below *= through_coat(s.extra.x, s.extra.y, cl) * through_coat(s.extra.x, s.extra.y, cv);
        return below + s.extra.x * fresnel(float3(0.04), dot(v, h)).x * ggx(a, cl, cv, saturate(dot(n, h))) * cl;
    }
    if (s.model == CLOTH_MODEL && nl > 0) {
        float share = fuzz_share(s.extra.a, nv), keep = 1 / max(1, share * 1.03);
        below *= 1 - max(s.extra.r, max(s.extra.g, s.extra.b)) * min(share * keep, 1);
        below += s.extra.rgb * fuzz(s.extra.a, nl, nv, saturate(dot(s.normal, h))) * keep * nl;
    }
    return below;
}

// What a brushed surface mirrors lies around a normal that leans towards the eye across the lines (Revie 2012).
float3 mirror_normal(Surface s, float3 v) {
    if (s.model != STRETCHED_MODEL) return s.normal;
    float3 t = unpack_tangent(s.normal, s.extra.y), along = s.extra.x >= 0 ? cross(s.normal, t) : t;
    float3 across = cross(cross(along, v), along);
    return normalize(lerp(s.normal, safe_unit(across, s.normal), abs(s.extra.x) * saturate(5 * s.roughness)));
}

float3 safe_unit(float3 a, float3 other) {
    float d = dot(a, a);
    return d > 1e-12 ? a * rsqrt(d) : other;
}

// As reflect_sky. `coat` is what the varnish mirrors.
float3 reflect_sky_special(Surface s, float3 v, float3 plane, float3 back, float3 mirror, float3 coat) {
    if (s.model == UNLIT_MODEL) return 0;
    if (s.model == SUBSURFACE_MODEL) plane = lerp(plane, back * saturate(s.extra.rgb), through_skin(s.extra.a));
    float3 below = reflect_sky(s, v, plane, back, mirror);
    float  nv = saturate(dot(s.normal, v));
    if (s.model == COAT_MODEL) {
        float  cv = saturate(dot(from_octahedron(s.extra.zw), v));
        float2 share = reflected_share(s.extra.y, cv);
        float  shiny = s.extra.x * (0.04 * share.x + share.y);
        return below * (1 - shiny) * (1 - 0.05 * s.extra.x) + coat * shiny * s.occlusion;
    }
    if (s.model == CLOTH_MODEL) {
        float share = min(fuzz_share(s.extra.a, nv), 1);
        return below * (1 - max(s.extra.r, max(s.extra.g, s.extra.b)) * share) + s.extra.rgb * share * plane / PI * s.occlusion;
    }
    return below;
}
#endif
