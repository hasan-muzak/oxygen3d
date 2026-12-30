// Reads pictures that lie in memory in pages; see engine/render/textures.odin and docs/textures.md. What it
// binds follows whatever was declared before it was included; see bind_pages.

#ifndef PAGE_LIGHT
#define PAGE_LIGHT 1  // pictures may hold light (.hdr), in a pool of their own
#endif

// Must match Sheet in engine/render/textures.odin.
struct Sheet {
    uint shape;      // binary logarithms of width and height, 5 bits each, then the number of grids; highest bit: is there; the one below: holds light
    uint mean[3];     // 4 bytes for each plane, or the three floats of light
    uint first[12];  // page of each grid, then the one with the small mips. In the first sheet: frame, mips to be off by
};
StructuredBuffer<Sheet>          sheets;
StructuredBuffer<uint>           page_table;
RWStructuredBuffer<Atomic<uint>> page_wishes;
Texture2DArray<float4>           page_colors;
Texture2DArray<float2>           page_slopes;
Texture2DArray<float2>           page_rest;
#if PAGE_LIGHT
Texture2DArray<float4>           page_light;
#endif
SamplerState                     page_sampler;

static const uint PAGE = 128;           // pixels, without the border. PAGE in textures.odin
static const uint PAGE_BORDER = 4;      // BORDER in engine/texture/file.odin
static const uint PAGE_SIDE = PAGE + 2 * PAGE_BORDER;
static const uint SHEET_PAGES = 16;     // SHEET_PAGES in textures.odin
static const float PAGE_STRETCH = 4;    // samples along a slanted surface; see create_page_sampler

// With WISH, a pixel stands for so many of the picture in each direction. WISH_SCALE in textures.odin
static const float WISH_SCALE = 8;

// Set by the fragment shader. Things are drawn once more, with WISH, only to say which pages they would like. What blends
// says it itself: one pixel in 64, another one in every frame.
#define ASKS (WISH || GLASS || DECAL || PREVIEW)
static bool page_asks = false;

void pages_seen_from(float4 position) {
#if WISH
    page_asks = true;
#elif ASKS
    uint2 p = uint2(position.xy);
    uint  f = sheets[0].first[0] * 37;
    page_asks = (p.x & 7) == (f & 7) && (p.y & 7) == (f >> 3 & 7);
#endif
}

#if !ASKS
// For the views: of all that a pixel read, what is farthest from what it would have liked.
// Noted only while `page_watch` is set. A view reads everything a second time for it, in a branch of its own: noted
// along the way it made every ordinary frame slower (0.17 ms for the ground at 1080p).
static bool   page_watch = false;
static float2 page_mips = 0;  // asked for, and read
static uint   page_place = 0;
static bool   page_edge = false, page_there = true, page_any = false;

float3 page_view() { return page_any ? picture_view(frame.debug.x, page_mips.x, page_mips.y, page_there, page_place, page_edge) : float3(0.05); }
#endif

// Where to read: in the pools, or nowhere yet.
struct Page_Spot {
    float3 place;
    float2 gx, gy;
    uint   sheet;
    float  late;   // mips that it is coarser than it should be
    bool   there;
};

Page_Spot find_page(uint sheet, float2 uv, float2 gx, float2 gy, bool ask) {
    Page_Spot o = {float3(0), float2(0), float2(0), sheet, 0, false};
    uint shape = sheets[sheet].shape;
    if (shape >> 31 == 0) {
#if !ASKS
        if (page_watch) {
            page_any = true;
            page_there = false;
        }
#endif
        return o;
    }
    uint2  bits = uint2(shape & 31, shape >> 5 & 31);
    uint   grids = shape >> 10 & 31, longer = max(bits.x, bits.y);
    float2 size = float2(1u << bits.x, 1u << bits.y);
    // As the GPU does it: the shorter side of a pixel's footprint decides, unless it is too long for the samples.
    float2 x = gx * size, y = gy * size;
    float  a = dot(x, x), b = dot(y, y);
    float  spread = max(min(a, b), max(a, b) / (PAGE_STRETCH * PAGE_STRETCH));
    float  level = 0.5 * log2(clamp(spread, 1e-12, 1e18)) + asfloat(sheets[0].first[1]);
#if WISH
    level -= log2(WISH_SCALE);
#endif
    uint   mip = uint(clamp(level, 0, float(longer)));
    uint   grid = min(mip, grids);

    uv = frac(uv);
    uint number = sheets[sheet].first[grid];
    if (grid < grids) {
        uint2 pages = (max(uint2(1u << bits.x, 1u << bits.y) >> grid, 1) + PAGE - 1) / PAGE;
        uint2 cell = min(uint2(uv * float2(max(uint2(1u << bits.x, 1u << bits.y) >> grid, 1))) / PAGE, pages - 1);
        number += cell.y * pages.x + cell.x;
    }
#if ASKS
    if (ask) page_wishes[number >> 5].or(1u << (number & 31));
#endif

    uint entry = page_table[number];
    uint slot = entry & 0xffffff, got = grid + (entry >> 24);
    // In the page with the small mips there is a finer choice.
    if (got >= grids) got = max(mip, grids);
    float2 now = float2(max(uint2(1u << bits.x, 1u << bits.y) >> got, 1));
    float2 at = uv * now;
#if !ASKS
    if (page_watch && (!page_any || got - mip > uint(page_mips.y - page_mips.x))) {
        page_any = true;
        page_mips = float2(mip, got);
        page_place = slot;
        float2 side = frac(at / PAGE);
        page_edge = got < grids && any(min(side, 1 - side) < 1.5 / PAGE);
    }
#endif
    if (got < grids) at -= min(floor(at / PAGE), ceil(now / PAGE) - 1) * PAGE - PAGE_BORDER;
    else {
        // See small_mip_place in engine/texture/file.odin.
        uint small = (1u << longer) >> got;
        at += PAGE_BORDER;
        if (small * 2 < PAGE) {
            at.x += PAGE / 2 + 2 * PAGE_BORDER;
            // The sum of what lies above it: PAGE / 4, PAGE / 8 and so on, each with its borders.
            uint above = got - grids - 1;
            at.y += float(PAGE / 2 - (PAGE / 2 >> above) + above * 2 * PAGE_BORDER);
        }
    }
    float whole = float(SHEET_PAGES * PAGE_SIDE);
    o.place = float3((float2(slot % SHEET_PAGES, slot / SHEET_PAGES % SHEET_PAGES) * PAGE_SIDE + at) / whole, float(slot / (SHEET_PAGES * SHEET_PAGES)));
    float bias = exp2(asfloat(sheets[0].first[1]));
    o.gx = gx * now / whole * bias;
    o.gy = gy * now / whole * bias;
    o.late = float(got - mip);
    o.there = true;
    return o;
}

// `plane` 0: colour (square root) with height, 1: slope, 2: roughness and occlusion.
float4 page_mean(uint sheet, uint plane) {
#if PAGE_LIGHT
    if ((sheets[sheet].shape >> 30 & 1) != 0) return float4(sqrt(float3(asfloat(sheets[sheet].mean[0]), asfloat(sheets[sheet].mean[1]), asfloat(sheets[sheet].mean[2]))), 1);
#endif
    return unpackUnorm4x8ToFloat(sheets[sheet].mean[plane]);
}

// Light comes as its square root too, so nobody else has to know the difference.
float4 read_color_page(Page_Spot s) {
#if PAGE_LIGHT
    [branch] if (s.there && (sheets[s.sheet].shape >> 30 & 1) != 0) return float4(sqrt(page_light.SampleGrad(page_sampler, s.place, s.gx, s.gy).rgb), 1);
#endif
    return s.there ? page_colors.SampleGrad(page_sampler, s.place, s.gx, s.gy) : page_mean(s.sheet, 0);
}

// Slope, roughness and occlusion.
float4 read_detail_page(Page_Spot s) {
    if (!s.there) return float4(page_mean(s.sheet, 1).xy, page_mean(s.sheet, 2).xy);
    return float4(page_slopes.SampleGrad(page_sampler, s.place, s.gx, s.gy), page_rest.SampleGrad(page_sampler, s.place, s.gx, s.gy));
}
