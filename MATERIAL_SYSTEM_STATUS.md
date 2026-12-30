# Materials: status

How it works is in [docs/materials.md](docs/materials.md). A file that exists does not count as done, so each part has the furthest state
that somebody or something checked:

**Implemented**: in the engine, not a sketch. **Compiled**: engine and shaders build. **Tested**: an automated test runs it and fails when it
breaks. **Seen**: pictures of it were looked at. **Measured**: timed on the GPU. All on one Apple M4 with Metal; nothing was tried elsewhere.

Times are in [docs/materials.md](docs/materials.md#what-it-costs): whole scenes with and without materials, not single materials.

| Part | State | Remarks |
|---|---|---|
| Audit of the renderer, architecture | Implemented | In docs/materials.md |
| Files: masters, instances, functions, shared numbers | Tested | Written and read again, circles refused, overrides, switches |
| Typed graph, checks, folding, no dead code, no doubles | Tested | Mistakes name node and pin |
| Slang from graphs, cache, compiling beside the frame | Tested | Only users of a changed file are compiled again |
| Last good shader stays after a mistake | Tested | Graph, function and shared file |
| Files read again while running | Tested | |
| Buffer of parameters, pictures, table for crowds | Tested | Pictures are not compressed |
| Every kind of node | Compiled | By a test, each by itself; not every one was looked at |
| Standard, metal, leaves, varnish, brushed, cloth, skin, unlit | Tested, seen | Light given back in even light: 0.83 to 1.02 of what came |
| Glass, clear and frosted | Tested, seen | Limits in docs/materials.md |
| Hexagons, boxes, scattered cells, parallax, detail bumps, height blending | Compiled, seen in some materials | No test compares their pictures |
| Decals | Tested, seen | On a wall, a rock and the ground; Shader Validation clean. Limits in docs/materials.md |
| Weather in graphs, wet and snow over all materials | Seen | In heavy rain; no test of materials through a day |
| Bending in the wind | Seen, motion tested | A wave made by a material is written down to 0.01 pixel; plants in wind were only looked at |
| Near and far level | Tested | Ten materials where the shader changes: colours differ by under 0.5 % on average |
| Members of crowds with materials | Tested, seen | Also stretched and mirrored ones; no glass |
| Cooking (`--cook-materials`) | Run by hand | 333 shaders, 12.8 MB, 16 s from nothing, 0.2 s when all are there |
| 25 materials | Tested, seen | Made from patterns; nine use CC0 pictures |
| Scenes: Gallery, Cliff, Vegetation, Wet | Seen | |
| Scene: Decals | Seen | |
| Scene: Stress | Seen | 6000 single bodies |
| Editor (F8): graph, wires, undo, search, previews, parameters, shaders, memory, Slang | Tested, seen | By simulated clicks; typing in the real window was not tried |
| Debug views of metal, model, special, own light, wrong numbers | Compiled | |
| Metal API validation | Clean | For the tests of materials, crowds, models and the editor |
| Metal Shader Validation | Clean | Materials, glass, crowds, models and editor |
| Benchmarks at 1080p, 1440p and 4K | Measured | Two rounds, at most 5 % apart. Not large terrain, which does not use materials; not at 67 % with upscaling |
| Lighting only the tiles with special surfaces | Not started | One such surface makes the light of the whole picture 1.1 ms dearer at 1080p, 4.1 at 4K |
| Comparison with stored pictures | Not started | |

## Not there

| Part | Why |
|---|---|
| Skin blurred across the surface | Not started; light only reaches around the edge of the shadow |
| Functions opened in the editor | Only through their files |
| Graphs for terrain and plants | They keep their own shaders |
| Running without graph files after cooking | The cache holds the shaders, but graphs are still read |
| Vulkan, DX12 | The engine has only Metal. The graph and the Slang know nothing about it |
