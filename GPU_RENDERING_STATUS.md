# GPU-driven drawing: what is done

States: *Not Started*, *In Progress*, *Implemented*, *Compiled*, *Runtime Tested*, *Visually Validated*, *Performance Validated*,
*Blocked*. A state includes those before it. How it works is in [docs/gpu-driven.md](docs/gpu-driven.md), the numbers in
[docs/measuring.md](docs/measuring.md#many-stiff-things).

## Before (30 December 2026)

What the engine did, before anything was changed:

| Part | Then |
|------|------|
| Ground | Quadtree on the CPU, 0.05 ms; drawn as instances of one patch |
| Plants, stones of the forest | Already chosen by the GPU: cells by the CPU, then instances, levels, fading, compaction, sorting and indirect draws |
| Things that move by themselves | Body by body on the CPU, uploaded whole in every frame, no levels of detail, at most 16,384 in view |
| Hidden things | Nothing was left out for being hidden. The depth pyramid held the nearest depth, which cannot tell that |
| Shadows | Maps of still things kept from frame to frame; plants chosen on the GPU for each map |

Things at 1080p, medians of 120 frames, showed the CPU as the part that grows:

| Things | CPU for things (ms) | CPU frame (ms) | Sent per frame (MB) | GPU scene (ms) |
|--------|------|------|------|------|
| 10 | 0.00 | 0.26 | 0.32 | 3.15 |
| 100 | 0.01 | 0.25 | 0.37 | 3.22 |
| 1000 | 0.07 | 0.34 | 0.65 | 3.88 |
| 4000 | 0.22 | 0.60 | 1.32 | 7.30 |

So the plan was a second home for things that are stiff and many (`Crowd`), and to leave bodies with bones, waves and changing shapes
where they were.

## Now

| Part | State | Notes |
|------|-------|-------|
| Persistent scene on the GPU | Performance Validated | Handles with generations, chunks of 64 by cells of 64 m, only changes are sent. A test compares what the GPU holds with what was sent, after thousands of random changes |
| Far from the origin | Runtime Tested | Places are kept as a cell and an offset, relative to the camera in the shader. Moving the camera sends nothing |
| Beside the picture | Performance Validated | Chunks first, then each member. The planes are moved by one and a half pixels, for the shifted picture of the filter over time |
| Levels of detail | Performance Validated | By the error in pixels. Two levels share the pixels while they change over, so there are no jumps and nothing has to be remembered. Coarser for shadows and mirrors |
| Hidden things | Performance Validated | Two steps, so nothing is missing after a jump: depth is the same to the last bit with and without, in 16 jumps at odd sizes. Decides by itself whether it pays |
| Groups drawn as one shape (HLOD) | Visually Validated | One level of groups, shapes for them come from the caller. Members and group change over with the same number, so there is never a hole |
| Coarser meshes | Runtime Tested | `render.simplify`, by cubes. Simple and never fails; a tool that looks at the shape would keep more with fewer triangles |
| Compaction, indirect draws | Performance Validated | Within groups of 64, then one addition for each group. A view without room is told of and gets more in the next frames |
| Shadows | Runtime Tested | Things beside the picture cast into it; still ones are kept in the maps, moving ones have the near map of their own |
| Mirrors and probes | Runtime Tested | Chosen for each side |
| Movement for the filters over time | Runtime Tested | New ones and jumps are told apart from movement |
| Second queue | Performance Validated | Choosing runs beside the last frame. Also for plants of the picture |
| The same by the CPU | Performance Validated | For comparison, chosen with F6 or `--crowd-steps=CPU`; a test compares both, member by member |
| Panel and debug views | Runtime Tested | F6, *GPU-driven rendering*: limits, hidden things, held view, levels, chunks, farthest depth, live numbers |
| Suite with steps, made-up places | Performance Validated | `--crowd`, `--suite-steps` |
| Metal API and shader validation | Runtime Tested | Rocks, City, Dynamic with mirrors, probes, things, and plants: no error |
| Materials for crowds | In Progress | On the branch `material-system`; here only colour, roughness, metal and four free numbers |
| Automatic change to the CPU's list | Not Started | Not needed so far: see the results |
| Bounds as lines, overdraw as a view | Not Started | |
| Groups in groups, shapes for groups made by the engine | Not Started | |
| Transparent and cut-out members | Not Started | Plants have holes, in their own path |
| Loading of shapes while running | Not Started | All shapes stay in memory, so there is always one to draw |

## Looked at and not built

| Part | Why |
|------|-----|
| Meshlets, mesh shaders | They would save vertex work. From 7.4 million triangles in the picture to none, a frame gets 1.1 ms faster of 11; clusters could win a part of that. Worth another look for single things with millions of triangles |
| Indirect command buffers | They save the CPU's work of recording draws. A frame with 1200 indirect draws takes the CPU 0.3 ms in all, with 2000 0.4 to 0.5. Apple's advice is the same: only when thousands of draws keep the CPU busy |
| Prefix sums, SIMD-group functions for compaction | Not compared. Choosing among a million takes 0.3 to 0.6 ms, most of it reading |
| Other graphics interfaces | The engine only has Metal. Nothing in `engine/render` knows it; the second queue and its rules are in `engine/gpu` |
