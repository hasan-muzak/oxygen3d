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
| Trees and stones, by whole mips | `engine/render/mips.odin` |
| One limit for all memory | `engine/render/memory.odin` |
| Statistics and views | `textures_panel` in `engine/overlay/picture.odin`, `picture_view` in `shaders/lighting_common.slang` |

`engine/texture` knows nothing about the GPU, so it is tested without one.

## What was there before

- **Pictures of materials** were one array of 1024 x 1024 RGBA8 layers with all mips, 5.6 MB each, whatever the size of
  the source. It doubled when full: the frame waited for the GPU and memory held both arrays. A changed file waited, too.
  This way is still there (`--whole-textures`), to compare with.
- **Ground layers** (`engine/render/material.odin`) are read at the start, on the main thread, into two more such arrays of
  45.2 MB each. When a material used the same pictures, they were in memory twice. They are read in pages now, from the
  same places as those of materials.
- **Trees and stones** (`engine/render/models.odin`) were BC3 with all mips, read at the start. See below.
- `gpu.memory()` knows what every label holds, but nothing kept to a budget. See below.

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
| pages, wishes in a pass of their own | 8.8 ms (whole textures in that run: 8.1 ms) |

So things are drawn once more, every second frame, at an eighth of the size and without colours; the compiler drops
everything but the lookups. Glass and decals blend and ask for themselves. Shadows, mirrors and probes ask for nothing and
show what is there. The pass costs what the triangles cost: 1.1 to 1.5 ms for 2400 balls of 2048 triangles, but 8 to 12 ms
when each had 18,432. The pass does not know what the ground hides, so pages behind a hill are fetched for nothing.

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

## Pictures of light

A `Picture` node whose file ends in `.hdr` reads light instead of colours, up to 65504 times as bright as white, for things
that glow or for skies on a screen. The file must be a Radiance one with rgbe pixels, rows from top to bottom. It is kept as
BC6H, 16 bytes for 4 x 4 pixels, written in the four modes with one line through the colours. The GPU reads 786,432 values
out of random blocks exactly as the program does. A smooth picture came back 0.12 of 255 off; rgbe itself rounds by more.

They lie in a pool of their own of up to 4 layers (6.9 MB each), which only exists when there is such a picture. The table
has room for three of 8192 x 8192. Scenes without them got no slower (gallery 13.40 and 13.41 ms, ground 10.31 and 10.30 ms,
medians of four runs before and after). Folders of materials take no `.hdr`, and with `whole` pictures light is cut off at 1.

## In a frame

1. Take over pictures that a thread has opened. The last page of each is fetched first and stays for good.
2. Copy pages that have arrived, the coarsest first, 48 at most (3.3 MB).
3. Read the wishes of some frames ago. For a missing page, those between it and what is there are fetched too, the coarsest
   first, but never more than there are places for.
4. Empty the places least worth keeping: not seen for longest, with a bonus for what was seen often. Nothing seen in the
   last frames goes, so a full cache does not go round in circles. An empty place rests until no frame reads it any more,
   so up to a quarter of them is kept empty: with only 48, resting places held everything up to about ten pages a frame.
5. Bring the table up to date.

When more than 70 % of the places hold something seen just now, everything gets a quarter of a mip coarser, up to four mips,
and finer again below 45 %.

## Many large pictures

`--scene Pictures --picture-folders <folder>` is an alley of 2400 balls. Here with 64 folders of 4096 x 4096, made from four
of `assets/ground` by enlarging them, at 1080p without terrain, 300 frames. Uncompressed and whole they would need 11 GB
(worked out, not tried). Medians, with the 95 % value in brackets:

| | standing | 20 m/s | 40 m further every 60 frames | 20 m/s, a quarter of the room |
|---|---|---|---|---|
| Memory for pages, with those on their way | 102.8 MB | 102.8 MB | 102.8 MB | 40.8 MB |
| Pages seen | 527 (549) | 663 (733) | 527 (667) | 178 (203) |
| Seen and not there yet | 0 % (0.2) | 30 % (42) | 0.8 % (26) | 21 % (32) |
| Shown coarser than asked for, mips on average | 0 (0) | 0.32 (0.50) | 0.01 (0.31) | 0.21 (0.36) |
| Copied in a frame | 0 (0) | 3.3 MB (3.3) | 0 (3.3) | 0.2 MB (2.4) |
| From the wish to the copy | 4.6 ms (4.8) | 5.8 ms (9.0) | 4.3 ms (20.8) | 4.2 ms (5.0) |

- With a quarter of the room, less is missing only because less is asked for: everything is made coarser.
- Frames took 4 to 5 ms here while the camera moved as if they took 16.7, so pages had less time to come than in a game.
  The files were on the internal disk and probably partly in the memory of the system, so reading may be slower elsewhere.
- In flight the limit of 48 pages a frame is reached all the time.

The table is from before pools could grow and pages were fetched ahead. Since then, single runs of the same alley: standing,
nothing is missing with 123.9 MB; at 20 m/s 21 % is missing instead of 30.5 %, 0.21 mips coarser instead of 0.32; at 5 m/s
1.7 % instead of 8.0 %.

### Larger pictures and more pixels

The same alley on an M4 with 16 GB, scale 1, 300 frames, medians, each run twice: 64 folders of 4096 x 4096, and 8 folders of
8192 x 8192, enlarged from four of 2048. The second run was never more than 0.3 ms or 1 % of the pages away from the one
shown. Flying is 20 m/s, a sixtieth of a second further in each frame however long that took.

| Folders | Pixels | | GPU frame | Pages seen | Seen and not there yet | Mips coarser | Pools | All memory |
|---|---|---|---|---|---|---|---|---|
| 64 x 4096 | 1920 x 1080 | standing | 6.7 ms | 941 | 0 % | 0 | 165 MB | 417 MB |
| | | flying | 6.7 ms | 1159 | 30 % | 0.31 | 165 MB | 419 MB |
| | 2560 x 1440 | standing | 11.0 ms | 1157 | 0 % | 0 | 165 MB | 535 MB |
| | | flying | 11.0 ms | 1397 | 37 % | 0.43 | 165 MB | 538 MB |
| | 3840 x 2160 | standing | 23.1 ms | 1304 | 0 % | 0 | 165 MB | 868 MB |
| | | flying | 23.7 ms | 1582 | 40 % | 0.48 | 165 MB | 870 MB |
| 8 x 8192 | 1920 x 1080 | standing | 6.7 ms | 328 | 0 % | 0 | 62 MB | 314 MB |
| | | flying | 6.8 ms | 508 | 0 % | 0 | 165 MB | 419 MB |
| | 2560 x 1440 | standing | 11.3 ms | 580 | 0 % | 0 | 103 MB | 473 MB |
| | | flying | 11.5 ms | 891 | 3.7 % | 0.04 | 165 MB | 538 MB |
| | 3840 x 2160 | standing | 23.8 ms | 1034 | 0 % | 0 | 165 MB | 868 MB |
| | | flying | 24.0 ms | 964 | 4.9 % | 0.05 | 165 MB | 870 MB |

- Whole, with the same compression and all mips, the first set would take 4.3 GB and the second 2.1 GB. That is worked out:
  the program has no way to hold whole pictures of that size, so there is no measured frame to set beside these.
- With 64 folders in flight, the limit of 48 pages copied in a frame is reached all the time, and a third of the pages are
  late. They are shown half a mip coarser meanwhile.
- 165 MB is all that the pools may take by default. Where they are full, pictures may be made coarser as a whole.
- At 4K more than half of the frame is not the drawing of the scene, and pages have no part in it.
- Cooking a folder of 8192 x 8192 takes 13.4 s and 5.6 GB of memory at its peak, one of 4096 x 4096 3.5 s and 1.4 GB; the
  files are 379 and 95 MB. It happens once. `--bench` and `--shot` wait for it.

## Ahead of the camera

Every fourth frame, in one that would not ask for anything else, wishes are drawn from where the camera will be in 0.12 s if
it goes on as now (`--page-ahead`, F6). They never take the last places from what is seen. 0.25 s was worse than 0.12 in both
flights, and letting guesses replace half of the real wishes did not help at all.

## One limit for all memory

`--gpu-budget` in MB, or the slider in F6; otherwise what the system advises. Every 12 frames, what is held in all is
counted. What is not streamed comes first; the rest is shared between pages and the pictures of trees, each at least what it
cannot do without. Pools grow and shrink by layers of 256 pages, and whatever does not fit is coarser. If even the least is
too much, the program says by how much, on stderr and in F6: it cannot make targets or meshes smaller.

## Ground mixed before

With `--ground-pages`, the layers of the ground are not mixed for every pixel of every frame, but once, into pages that are
kept. These lie on the plane of the ground around the camera, in 12 levels of 64 x 64 pages, the finest half a metre wide.
The passes for wishes ask for them as for other pages; up to 8 are drawn in a frame, from above, compressed on the GPU (BC1
for colours, BC5 for bumps and for roughness with occlusion) and copied into a pool of up to 10 layers, 11.8 MB each, which
is under the same limit as everything else. A page is drawn again when finer pictures or tiles have come or the land was
changed. Until a page is there, a coarser one stands in. Colours are kept relative to the mean of the layers, so the light
and dark of the land still comes from the tiles.

Measured on an M4, `--view ground`, 200 frames each, one run, medians:

| | Frame, usual | Frame, mixed before | Memory, usual | Memory, mixed before |
|---|---|---|---|---|
| 1080p | 10.19 ms | 8.83 ms | 834 MB | 940 MB |
| 1080p, flying 20 m/s | 10.33 ms | 9.14 ms | 834 MB | 940 MB |
| 1080p, flying 100 m/s | 10.57 ms | 9.64 ms | 834 MB | 940 MB |
| 1440p | 16.61 ms | 14.57 ms | 939 MB | 1057 MB |
| 4K, drawn at 0.67 | 19.72 ms | 17.77 ms | 1045 MB | 1163 MB |

It is off by default, for two reasons. It takes about 106 to 118 MB more. And the picture is not quite the same: 2.7 of 255
apart in the test, 3.8 in the view of the ground before the pool got its present size; ground that is far away and seen at a
flat angle is softer, which shows on dark rock between snow. In a fast flight some pages come late and are coarse at first.
Decals are not drawn into the pages, and the views of the pages of pictures switch back to the usual way.

## Trees and stones

They have few pictures of 2048 x 2048, and one tree nearby needs all of one, so pages would gain little. Each picture lies in
one of three arrays, of 256, 1024 or 2048 pixels, with all smaller mips. While the GPU chooses what to draw, it notes how
near the nearest one of every shape comes; from that and from how densely the shape is covered follows the size. A thread
reads the picture, it is copied in one go and shown bit by bit. To become smaller, it is copied on the GPU.

With a made-up forest of 20,000 trees at 1080p, seen from above the ground: 89.6 MB before, less than 2 MB now; a tree right
before the camera takes 38 MB in the forest of the tests. The picture is the same (0.006 of 255 apart in a test). *Not tried
with the real models: they are not in this checkout.*

## Looking inside

F6, *Textures and memory*: the limit, what is held, pages seen, missing, copied and thrown out, the time from wish to
picture. The pages can be held, forgotten and made coarser. Views, also with `--show=`:

| View | Shows |
|---|---|
| `Picture_Sharpness` | green as sharp as asked for, yellow one mip coarser, orange two, red more, violet nothing there |
| `Picture_Wanted`, `Picture_Shown` | the mip that would be right and the one that is read, a colour for each |
| `Picture_Pages` | every page in a colour, with its border |
| `Picture_Pool` | the pages as they lie in memory; an empty place shows what was there last |

For the ground they have a shader of their own: even unused, they cost 0.17 ms there.

## Limits today

- The table has room for 262,144 pages: 35 folders, 8 single pictures and 3 pictures of light of 8192 x 8192.
- No picture that does not repeat, and light only from `.hdr`, not from `.exr`.
