# Status of texture streaming

Branch `texture-streaming-2`, from `main`, where `texture-streaming` has arrived. How it works and what was measured: [docs/textures.md](docs/textures.md).
"Done" means there is code in use and a test or a measurement for it.

| Part | State |
|---|---|
| Audit | Done for pictures of materials, ground layers and models. The tiles of the terrain (heights, normals, albedo, layers: 402.6 MB) stream already in a way of their own and were only listed. |
| Cooking: tiles, borders, mips, BC4/5/7, checksums, only what changed | Done |
| Cooking: pictures of light (.hdr, kept as BC6H) | Done for single pictures in materials. Only Radiance files; no .exr |
| Cooking: ASTC, pictures that do not repeat | Not begun |
| Page table, cache, fallback to coarser pages, places kept for good | Done, for pictures of materials and layers of the ground |
| Wishes from the GPU, read later and never waited for | Done, for things, glass and decals; written for crowds, where only the picture is tested, not that wishes come |
| Reading, dropping and repeating requests in threads, limited copies in a frame | Done |
| Fewer mips when not everything fits, and more again | Done |
| Mip streaming of whole textures (trees, stones) | Done, tested with made-up forests; the real models are not in this checkout |
| Ground layers of the terrain in pages | Done: 20 to 75 MB with what is on its way, depending on the view, instead of 90.4 MB |
| Runtime virtual texture for the terrain | Done as a choice, `--ground-pages`, off by default: faster, but it takes more memory and far ground is softer. Not begun: decals drawn into it, reading it from things that stand on the ground |
| One budget for all memory of the GPU | Done for what is streamed; going over because of everything else is reported, not prevented |
| Fetching ahead of a moving camera | Done |
| Nodes for materials | Done: `Picture_State` (residency), `Coarser_Look` (mip bias), `World_UV`; `Picture` and `Pictures` with a name are parameters. Not begun: runtime textures |
| F6: statistics and views | Done |
| Benchmarks | Done at 1080p, 1440p and 4K for 64 sets of 4096 x 4096 and 8 of 8192 x 8192, standing and flying; the ground at all three; at 1080p also jumping and with little memory. Whole pictures of that size are only worked out, not measured. Not begun: sets that really have so much detail (these are enlarged), other machines |

## Checked

- 149 tests pass, and ten scenes run without a complaint from the checks of Metal for calls and shaders. Since the first part: ground in pages against whole pictures, sharing of memory, pools that shrink and grow,
  looking ahead, trees against whole pictures, trees with little memory and with files that end too soon, the views and their panel,
  ground mixed before against ground mixed for every pixel, and its pages after the land was changed,
  light through BC6H and against another picture, Radiance files whole and broken.
- 118 tests passed after the first part. New ones then: compression, places of pages, the table against a slow second opinion under 1500 random frames,
  no place filled while a frame may still read it, a full cache at rest, cooking, damaged and short files, pages against
  whole textures at six distances and in four shapes, 24 places for far more pages with a jumping camera, damaged pages.
- Two faults put into the shader on purpose (border off by two pixels, columns and rows swapped) are both found.
- Metal's API and shader validation are clean for things, crowds, glass, changing files, forests, views and little memory.

## Measured (M4, 1080p, medians of three runs)

| Scene | Whole textures | Pages |
|---|---|---|
| Cliff, GPU frame | 8.1 ms | 8.8 ms |
| Gallery, GPU frame | 7.8 ms | 7.8 ms |
| Gallery, memory for pictures of materials | 90.4 MB | 102.8 MB |
| 64 sets of 4096 x 4096, memory | 11 GB (worked out) | 102.8 MB |

For the four small pictures there are today, pages cost a little and save nothing. With many large ones they are what makes
it possible. In fast flight, what is shown is 0.3 mips coarser than it should be.

## Found on the way

- In a scene with special materials, views of the light were drawn without the histogram: nine buffers in a list with room
  for eight, and the ninth was dropped in silence. Metal's validation found it; it is in `main`, too.
- `stretched_members_keep_their_material` failed whenever its shaders came from the cache, on `material-system` as well: it
  did not wait for the ground. It does now.
