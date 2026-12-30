# The panels, by hand

Tests click every slider of grading, wheels, mixer, local exposure, lens and depth of field, and compare the picture beside the panel
(`tests/controls_test.odin`). They also go through all ways to scale up, all kinds of edges, the resolution, one step of the quality, undo, redo
and *Neutral*, and check that open panels alone change nothing. What is kept from one start to the next was tried in the real window.

What needs eyes or a moving camera is left. Start with `./build/oxygen --forest=10000 --altitude=3 --fresh`, press F6:

| Do | See |
|----|-----|
| *Motion blur*: both to 1, shutter 180, then turn with the mouse (click into the world, Esc gives the pointer back) | The world smears while turning, and is sharp the moment it stops |
| *Motion blur*, *Longest* | Fast turns smear less far |
| *Depth of field*: strength 4, focus 0, walk up to a tree | The focus follows within a second; *Focus speed* changes how fast |
| *Lens*: grain 1, then *Grain size* and *Grain colour* | Coarser grain; coloured grain |
| *Lens*: *Reflections of the sun* 1, look at the sun | Ghosts opposite the sun, gone when a hill hides it |
| *Resolution and edges*: every *Way* while walking | No trails behind trees, no black frame at the change |
| *GPU per frame* 6 ms, *May go down to* 50 % | "now ... inside" shrinks within seconds, no flashes |
| *Reflections*: *Add here*, *Show probes* | A ball stands where the camera was; its picture comes within a second |
| Start with `--crowd=City --crowd-count=100000`; *GPU-driven rendering*, *Hold what is seen*, then walk around a house | Houses that were hidden or beside the picture are missing |
| The same, *Show levels of detail*, and fly up | Colours change without a jump in the picture |
| F5, *Show*: every debug view, then None | Each shows something; the picture comes back without trails |
| F5, *Quality*: Low to Cinematic | A short halt, then the picture; no errors in the terminal |
| *Size, saving and measuring*: 4K, then *Save PNG* | The same picture, a little sharper; a file of 3840x2160 in `captures/` |
| *Save*, change something, *Load* | The saved look is back |
| Close the window and start again without `--fresh` | Everything as it was left |
| *Textures and memory*: `Picture_Sharpness`, then *Forget all pages* | Green; a moment of red, then green again |
| The same, *Limit for memory* far to the left | The picture gets softer; what is held goes down, or how much too much it is stands there in red |
| `--scene=Gallery`, F8, type into *Find* | Nodes that fit; the camera does not walk off while typing |
| F8: Cmd+Z, Shift+Cmd+Z, Cmd+D, Delete, Home | Back, forward, a twin, gone, the whole graph |
| `--landscape=1`, F9: raise a hill, Cmd+Z | A ring on the ground, a hill, gone again |
| F9, *Work with* Copy, drag a box, press elsewhere | The piece lies there too; one Cmd+Z takes it away |
| Esc twice | Panels close; the program stays |
