# Status of texture streaming

Branch `texture-streaming`, from `material-system`. How it works and what was measured: [docs/textures.md](docs/textures.md).
"Done" means there is code in use and a test or a measurement for it.

| Part | State |
|---|---|
| Audit | Done for pictures of materials, ground layers and models. The tiles of the terrain (heights, normals, albedo, layers: 402.6 MB) stream already in a way of their own and were only listed. |
| Cooking: tiles, borders, mips, BC4/5/7, checksums, only what changed | Done |
| Cooking: HDR (BC6H), ASTC, pictures that do not repeat | Not begun |
| Page table, cache, fallback to coarser pages, places kept for good | Done, for pictures of materials |
| Wishes from the GPU, read later and never waited for | Done, for things, glass and decals; written for crowds, where only the picture is tested, not that wishes come |
| Reading, dropping and repeating requests in threads, limited copies in a frame | Done |
| Fewer mips when not everything fits, and more again | Done |
| Mip streaming of whole textures (trees, stones) | Not begun |
| Ground layers of the terrain in pages (would save the 90.4 MB they take now) | Not begun |
| Runtime virtual texture for the terrain | Not begun |
| One budget for all memory of the GPU | Not begun; the pool of pages has a fixed size that can be set |
| Fetching ahead of a moving camera | Not begun |
| Nodes for materials (residency, mip bias, runtime textures) | Not begun; `Picture` and `Ground` nodes read pages without any change to materials |
| F6: statistics and views | Not begun; the numbers are collected in `Texture_Numbers` |
| Benchmarks | Done at 1080p for 64 sets of 4096 x 4096: standing, flying, jumping, little memory. Not begun: 8K sets, large terrain, 1440p and 4K, against whole textures of that size |

## Checked

- 118 tests pass. New ones: compression, places of pages, the table against a slow second opinion under 1500 random frames,
  no place filled while a frame may still read it, a full cache at rest, cooking, damaged and short files, pages against
  whole textures at six distances and in four shapes, 24 places for far more pages with a jumping camera, damaged pages.
- Two faults put into the shader on purpose (border off by two pixels, columns and rows swapped) are both found.
- Metal's API and shader validation are clean for things, crowds, glass and changing files.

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

- `stretched_members_keep_their_material` failed whenever its shaders came from the cache, on `material-system` as well: it
  did not wait for the ground. It does now.
