# From light to picture: status

What each word means: **Implemented**: in the engine, not a sketch. **Compiled**: engine and shaders build. **Tested**: an automated test
fails when it breaks. **Seen**: someone or something looked at pictures of it. **Measured**: timed on an Apple M4, see
[image-formation.md](image-formation.md) and [measuring.md](measuring.md). What was tried for Metal is in [metal.md](metal.md). Nothing here was tried on another machine.

| Part                                   | Implemented | Compiled | Tested | Seen | Measured | Remarks |
|----------------------------------------|-----|-----|-----|-----|-----|---------|
| Motion of camera, clouds, plants       | yes | yes | yes | yes | yes | |
| Movement of stiff, skinned, waving and rebuilt things | yes | yes | yes | yes | yes | Compared pixel by pixel with where each point was; things that appear or jump keep no history |
| Shadows of things that move            | yes | yes | yes | yes | yes | One map of 120 x 120 m, drawn every frame |
| Histories, cuts, jitter, disocclusion  | yes | yes | yes | yes | yes | Doubt by depth lowers the weight of the history |
| Own temporal filter with upscaling     | yes | yes | yes | yes | yes | |
| MetalFX Temporal                       | yes | yes | yes | yes | yes | With HDR colour, depth, motion, jitter, a mask, restart, and a resolution that changes; exposure is in the colour |
| MetalFX Spatial                        | yes | yes | yes | yes | yes | Takes the finished picture; grain and sharpening come before it |
| Interface for other upscalers          | yes | yes | falling back | - | - | Only MetalFX is behind it; nothing pretends to be another |
| Dynamic resolution                     | yes | yes | yes | no  | yes | Controller tested with simulated load, pictures across changes |
| FXAA                                   | yes | yes | no  | yes | yes | |
| SMAA 1x, four levels, edges from depth | yes | yes | yes | yes | yes | Tables made by our code, equal to the authors' within rounding; licence in docs/licences |
| Sharpening                             | yes | yes | yes | yes | with post | |
| Depth pyramid                          | yes | yes | through its users | yes | yes | Above its goal |
| GTAO, bent normals                     | yes | yes | yes | yes | yes | |
| Specular occlusion                     | yes | yes | no  | no  | with lighting | |
| Reflections in the picture             | yes | yes | yes | yes | no  | Only wet ground is smooth enough |
| Planar reflections (mirrors, still water) | yes | yes | yes | yes | yes | 35 dB against a camera behind the mirror; the engine has no water of its own, so a pond is a flat thing |
| Local reflection probes, boxes and balls | yes | yes | yes | yes | yes | 97 % of a ball's pixels show the right wall of a room; no fog in the pictures; no blending from an old picture to a new one |
| Editor for probes (F6), kept in the picture file | yes | yes | file, opening | no | - | |
| Exposure from a camera's settings      | yes | yes | formula | no | - | |
| Tone curves, grading, table            | yes | yes | yes | yes | yes | ACES is a fit, AgX a polynomial fit, not the full transforms |
| Looks from .cube files                 | yes | yes | no  | yes | with post | |
| Local exposure                         | yes | yes | yes | part | yes | |
| Volumes                                | yes | yes | yes | no  | - | From files; the panel only lists them |
| Depth of field                         | yes | yes | yes | yes | yes | Blur in front only seen on ground, not on things that stand before others |
| Autofocus                              | yes | yes | yes | no  | yes | The way to a new distance was not looked at |
| Motion blur                            | yes | yes | yes | part | yes | |
| Vignette, fringes, distortion, grain   | yes | yes | roughly | part | with post | |
| Lens flare                             | yes | yes | yes | yes | with post | |
| Panel (F6): undo, files, times, compare | yes | yes | every slider, ways, undo, files | yes | - | Clicks in the real window, too; what needs eyes is in panel-checklist.md |
| Settings kept from one start to the next | yes | yes | yes | yes | - | `--fresh` starts without them |
| Debug views                            | yes | yes | some run | most | - | Motion, Trust and Depth_Pyramid ran, but were not looked at |
| Quality presets                        | yes | yes | existing test | no | Low, High | |
| Pictures of any size up to 8K, preview, PNG and EXR, limits of memory | yes | yes | sizes, limits, preview, EXR, panel | yes | yes | EXR not with MetalFX Spatial, which returns no light |
| Made-up forest, suite of measurements  | yes | yes | yes | yes | yes | Synthetic; results in measuring.md |

## Not started

| Part                          | Why |
|-------------------------------|-----|
| Masks for transparent things | The engine has none besides rain and clouds |
| Local exposure and lens effects on rain | Rain is drawn after them |

## Blocked

| Part            | Why |
|-----------------|-----|
| FSR, DLSS, XeSS | Their SDKs do not support Metal, the only backend of the engine |
