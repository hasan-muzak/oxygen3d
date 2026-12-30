# Status of vegetation

Branch `vegetation`, from `texture-streaming-2`. "Done" means there is code in use and a test or a measurement for it.

## Done

| What | Where | Checked by |
|---|---|---|
| Blades of grass made by the GPU in every frame from the ground that is drawn; nothing is kept on the CPU | `engine/render/grass.odin`, `shaders/grass_make.slang` | `grass_grows_on_the_ground`: feet at most 8 mm off the ground, 114 of 114 blades in the same place after a step |
| Three levels of detail (13, 5 and 1 triangles), fewer and wider blades with distance, growing out of the ground instead of popping up | same | pictures only |
| What grows where, from the layers of the ground: `"grass"` in `assets/ground/material.json` | `engine/render/material.odin` | pictures; wrong numbers are refused, without a test yet |
| One field of gusts for grass, trees and the material node `wind_bend` | `shaders/wind.slang` | `grass_remembers_the_wind` for grass; trees and materials only by the tests they had before |
| Movement by the wind for the filters over time | `shaders/grass.slang` | the same test compares the wind of two frames; ghosts were not measured |
| Trees, bushes and stones are never half transparent: with distance the last ones get smaller instead. Before, one in twelve was a ghost even beside the camera | `shaders/scatter_select.slang` | `plants_are_never_ghosts`: 712 of 5519 before, 0 of 5784 now |
| Far trees are pictures from 64 sides (impostors) with normals and without light in them, on one square instead of three crossed boards; their shadows, too | `engine/render/impostor.odin`, `shaders/impostor.slang` | `pictures_stand_for_far_trees`: covers 1.03 to 1.08 of what the mesh covers, colour within 10 %, from the lit side, from above and against the sun |
| Wetness and snow | come from the lighting, as for every leaf | not looked at yet |

Off by default; `--blades` or the switch "grass" turns it on.

## Measured

Apple M4, 1920 x 1080 with the usual render scale of 0.67, 1.7 m above the ground, median of a run of 90 frames, one run each.

| Scene | GPU frame without | with grass | blades drawn | triangles of grass |
|---|---|---|---|---|
| Open meadow | 6.54 ms | 9.43 ms | 158,544 | 446,528 |
| 5000 made-up trees | 6.85 ms | 9.60 ms | 156,810 | 435,586 |

Making the blades takes 0.5 ms of that. Grass holds 18.5 MB. The trees are computed from numbers; the real model files are not in the repository.

Pictures of far trees instead of boards, 20,000 made-up trees: 6.96 ms instead of 6.93 ms level, 5.45 ms instead of 5.53 ms from above, so no
difference beyond that between two runs.

Plants from files (a bought package, not in git; `assets/models/forest.json` lists 38 models of it, among them grass, ferns, ivy, lilies and
young trees), 1080p, scale 0.67, single runs: edge of a forest 8.48 ms, inside it 7.37 ms, open slope 7.90 ms. The same slope with blades
made by the GPU instead was 9.44 ms.

Blades behind hills are not made (`hills_hide_only_hidden_grass`: 2 to 210 of about 665 cells left out in eight directions, no pixel
differs). Where no hill hides anything, asking costs 0.3 ms.

## Known faults

- Grass from files ends at 45 m, and beyond that the ground has another colour.

- Pictures of far trees are flat: where the shadow of another tree falls on one, it does not follow the crown. Broad-leaved trees look a
  little darker than the mesh that takes over nearer by.

- The end of the grass at 110 m can still be seen as a line on open slopes.
- Grass casts no shadows, and is missing in mirrors and probes.
- Blades behind hills or trees are made and drawn; only the frustum is checked.

## Not started

Impostors for the files of `tools/models.py` (only the made-up trees bake theirs), one picture for a whole group of trees, wind for separate branches, species with presets and seasons, distribution by ecology,
persistent changes and streaming of them, painting plants in the editor, the vegetation part of F6 and its debug views, the stress tests
(1M and 5M blades, 10k to 100k trees, 1440p and 4K).

## Put off on purpose

- Grass that bends where something touches it: until there are physics and scripts. A first version that passes its test is on the branch `grass-interaction`.
- Collision with trees, felling them: the same. The engine has no physics yet.
