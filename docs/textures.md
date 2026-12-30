# Textures in pages

Pictures of materials lie in memory only as far as they are seen. They are cooked into files of small pages; shaders note
which pages they would like; threads read those, and a few of them are copied to the GPU in every frame. What is not there
yet is shown from a coarser page, and the coarsest page of every picture never leaves. No frame waits for the GPU or a file.

| Part | Where |
|---|---|
| Compression (BC4, BC5, BC7) | `engine/texture/blocks.odin` |
| Cooking | `engine/texture/cook.odin` |
| Files, and where pages lie in a picture | `engine/texture/file.odin` |
| Which pages stay | `engine/texture/cache.odin` |
| Threads, copies, wishes, budget of a frame | `engine/render/textures.odin` |
| Reading in shaders | `shaders/pages.slang` |

`engine/texture` knows nothing about the GPU, so it is tested without one.

## What was there before

- **Pictures of materials** were one array of 1024 x 1024 RGBA8 layers with all mips, 5.6 MB each, whatever the size of
  the source. It doubled when full: the frame waited for the GPU and memory held both arrays. A changed file waited, too.
  This way is still there (`--whole-textures`), to compare with.
- **Ground layers** (`engine/render/material.odin`) are read at the start, on the main thread, into two more such arrays of
  45.2 MB each. When a material uses the same pictures, they are in memory twice. *Not changed yet.*
- **Trees and stones** (`engine/render/models.odin`) are BC3 with all mips, read at the start. *Not changed yet.*
- `gpu.memory()` knows what every label holds, but nothing keeps to a budget.

## Choices, and what they rest on

Measured on an Apple M4 with 16 GB.

**Software pages, not sparse textures of the GPU.** Metal's have pages of 16 KB, whose shape depends on the format, and
Vulkan and Direct3D 12 differ again. A table of our own is the same everywhere. Metal's were not tried.

**BC, not ASTC.** The M4 reads both. PCs read only BC, and one cooked file should do for all. Phones would need ASTC.
BC7 is written with mode 6 only. On the eight folders of `assets/ground`:

| | dB |
|---|---|
| colour, with the height in alpha (BC7) | 35.7 to 54.0 |
| height | 30.0 to 44.6 |
| normals in BC5 | 37.5 to 45.9 |
| normals with roughness and occlusion in one BC7, which was not taken | 25.7 to 36.7 |

**Pages of 128 pixels with a border of 4.** The border feeds the filter along slanted surfaces (4 samples) and keeps whole
blocks. 64 would spend 27 % more on borders than the pixels need, 256 only 6 %, but would bring four times as much for a
corner that shows. The files allow 64, 128 and 256; the renderer uses 128. The three were not raced against each other.

**Every page holds its next smaller mip.** For a quarter more memory, the GPU blends between two mips with one look at the
table instead of two.

**Pages lie 16 x 16 in a layer.** A layer for each page would be simpler, but the driver pads small textures:

| 1024 pages of 136 x 136 with two mips, BC7 | MB |
|---|---|
| a layer for each | 100.7 |
| 8 x 8 in a layer | 33.0 |
| 16 x 16 in a layer | 27.5 |

**Wishes have a pass of their own.** At first the shaders that draw the picture also noted pages, one pixel in 64. A shader
that writes to memory keeps this GPU from leaving out what lies behind something else, and that was dear. In the scene
Cliff at 1080p:

| | GPU frame |
|---|---|
| whole textures | 8.2 ms |
| pages, wishes in the same shader | 12.1 ms |
| the same, without the early test of depth | 31.0 ms |
| the same, without wishes | 8.8 ms |
| pages, wishes in a pass of their own | 9.3 ms (whole textures in that run: 8.6 ms) |

So things are drawn once more, every second frame, at an eighth of the size and without colours; the compiler drops
everything but the lookups. Glass and decals blend and ask for themselves. Shadows, mirrors and probes ask for nothing and
show what is there. The pass does not know what the ground hides, so pages behind a hill are fetched for nothing.

A wish is a bit for each page, so there is nothing to sort out and nothing can overflow.

## Cooking

Pictures are cooked when they are first needed, or when a file has changed, into `build/textures`. Whether anything changed
is told by a hash of the files and of the settings. Without the sources, the cooked file will do.

- Sizes become powers of two. Resizing, mips and borders go on at the other end, since pictures repeat.
- Colours are averaged as light. Normals are averaged as directions; the length they lose is added to the roughness
  (Toksvig 2005). Alpha of single pictures keeps the share of pixels that it cuts out.
- Every page has a checksum, and so does the header. A page that cannot be read is tried three times, then reported once,
  and the coarser one stays in its place.

A folder of 1024 x 1024 takes 6 MB on disk. The four of the Gallery take about a second to cook.

## In a frame

1. Take over pictures that a thread has opened. The last page of each is fetched first and stays for good.
2. Copy pages that have arrived, the coarsest first, 24 at most (1.7 MB).
3. Read the wishes of some frames ago. For a missing page, those between it and what is there are fetched too, the coarsest
   first, but never more than there are places for.
4. Empty the places least worth keeping: not seen for longest, with a bonus for what was seen often. Nothing seen in the
   last frames goes, so a full cache does not go round in circles. An empty place rests until no frame reads it any more.
5. Bring the table up to date.

When more is seen than fits, everything gets a quarter of a mip coarser, up to four mips, and finer again once less than
60 % of the places are in use.

## Limits today

- The pool has a fixed size (`Texture_Settings`): 89.5 MB, and 8.9 MB for pages on their way. For four pictures of 1024 x
  1024 that is no less than whole textures took. It pays off with more or larger pictures; that is not measured yet.
- The table has room for 262,144 pages: 35 folders and 11 single pictures of 8192 x 8192.
- No HDR (BC6H), and no picture that does not repeat.
