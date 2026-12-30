# Landscapes: status

How it works and what it costs is in [docs/landscape.md](docs/landscape.md). Words mean the same as in [MATERIAL_SYSTEM_STATUS.md](MATERIAL_SYSTEM_STATUS.md):
**Tested**: an automated test fails when it breaks. **Seen**: pictures were looked at. **Measured**: timed. All on one Apple M4 with Metal.

| Part | State | Remarks |
|---|---|---|
| Audit, choice of the geometry | Done | The quadtree of the planet stays |
| Levels, change between them, skirts, own levels for shadows | Was there, tested | |
| Heights in memory (32 bit) and in files (16 bit for each tile) | Tested | |
| Layers of changes, opacity, order, lock, undo and redo by changed tiles | Tested | |
| Brushes: raise, lower, flatten, smooth, sharpen, noise, terrace, ramp, erosion, stamp, erase, paint | Tested | |
| Roads and rivers by points | Tested, seen | No bridges, no crossings that know of each other |
| Copy and paste of a region | Tested | Heights only, not paint |
| Panel (F9), preview of the brush, map of the ground | Tested, seen | By simulated clicks |
| Making: noise, ridges, bent lines, blocks, coasts, rivers, rain, slides | Tested, measured | |
| Moisture, cold, flow, hollows, lakes, biomes | Tested, seen | |
| Auto material: 9 inputs, paint over rules, softness for each layer | Tested, seen | The softness by pictures only |
| No repeating textures | Seen, measured | |
| Only textures that show are read | Measured | |
| Stones that go into the ground softly | Tested, seen | Single bodies; not crowds, trees or decals |
| Questions: height, normal, slope, layers, biome, region, rays | Tested, measured | |
| Fine squares around the eye, made or read from a file | Tested, seen, measured | |
| Saving with checks for damage | Tested | |
| Debug views: levels, triangles, height, slope, layers, weights | Compiled, some seen | |
| Benchmarks 1, 4, 16, 64 km; 1080p, and 1440p and 4K for the largest | Measured | Median and 95 %, no 99 %. Without trees; not with snow, coast or cliffs as scenes of their own |

## Known flaws

- With fine levels, small round patches of grass or scree can lie on steep rock. The fine relief was suspected and measured: it is not the cause
  (0.15 % of steep ground becomes flat with it, 0.14 % without). The cause was not found.
- Pebbles of river beds look too large from high up, because textures grow with distance.
- Fast flight over fine samples has slower frames when tiles are made again: 95 % under 7.0 ms, the median is 6.0.

## Not there

| Part | Why |
|---|---|
| Choosing patches on the GPU, leaving out those behind hills | The CPU needs far less than a millisecond for it |
| Virtual texture of the finished ground | Belongs with `texture-streaming`, where it is not begun either |
| Displacement, parallax, scattered debris | Not started |
| Brushes on fine samples | They change the coarse ones; the fine relief follows |
| Pressure of a pen | The brushes take it, the window does not pass it on |
| Own pictures as brushes from a file | Two forms are built in; the code takes any picture |
| Selections other than a box | Not started |
| Plants that know hollows, flow, shade or paint | They read six of the nine inputs |
| Several landscapes at once in the program | The renderer keeps a list of maps, the program shows one |
| Vulkan, DX12 | The engine has only Metal |
