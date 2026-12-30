# From light to picture

How rendered light becomes the picture on screen: motion, temporal filter and upscaling, ambient
occlusion, reflections, exposure, lens, grading and display. What was found, what was chosen and why.
What is done, tested and measured is tracked in [image-status.md](image-status.md).

## What the engine had

| System                    | State before                                                              | Consequence                                        |
|---------------------------|---------------------------------------------------------------------------|----------------------------------------------------|
| GPU layer                 | Metal only, thin, passes timed one by one, 32 at most                     | Kept; needs views of single mips and more passes   |
| Pass order                | Written out in `render`, no graph                                         | Kept, see below                                    |
| Rendering                 | Deferred, 8 byte G-buffer, one lighting pass in compute                   | Kept                                               |
| Depth                     | Reversed, infinite, 32-bit; camera at the origin                          | Kept; linear distance is `near / z`                |
| Units                     | cd/m² times exposure in RGBA16F: pre-exposed, scene-referred              | Kept                                               |
| Motion                    | From depth and camera; clouds with the wind                               | Plants that sway had none                          |
| Temporal filter           | One pass that also upscales: Catmull-Rom history, variance clipping in YCoCg, compressed colour, exposure of the history corrected, motion of the nearest pixel | Good base; no test, no view inside, fixed resolution |
| Vendor upscaler           | MetalFX behind `gpu.Upscaler`                                             | Kept                                               |
| Exposure                  | Histogram on the GPU, percentiles, centre weight, eye adaptation in stops per second, manual | Kept; no camera, no local exposure |
| Bloom                     | "Glare": energy-conserving pyramid without threshold                      | Kept; its strength was compiled in                 |
| Tone mapping              | AgX, compiled in, no grading                                              | Becomes one of several, baked into a table         |
| Ambient occlusion         | Painted into materials, plus canopies and probes metres apart             | Nothing between a stone and a hill                 |
| Reflections               | Sky map, ground maps, and 26 steps through the depth for wet ground       | March replaced; order of fallbacks kept            |
| Depth of field, motion blur, lens | Missing                                                           | New                                                |
| Anti-aliasing without history | Missing                                                               | FXAA                                               |
| Budget                    | Lowers samples in clouds and probes; "can only save about 1 ms"           | Joined by dynamic resolution                       |
| Sky, clouds, fog, probes, weather, shadows | Complete                                                 | Untouched                                          |

**Not in the engine at all:** moving or skinned objects, transparent surfaces, particles other than rain,
water, buildings, mirrors, lamps. What only exists to serve those cannot be tested here and was not
written; the last section says where it goes.

## Choices

**No render graph.** The order is fixed, there are under forty passes, Metal tracks hazards itself, and every
feature already owns its memory and frees it when off. A graph would add aliasing of transient targets. The transient
targets at 1440p hold about 60 MB of 828, and most live from the G-buffer to the temporal filter, so they overlap.

**One temporal filter.** Occlusion, reflections and shadows use noise that changes per frame and let the one filter
average it. Each history of its own would cost memory, a pass and its own way to leave trails. Clouds and fog
keep theirs, because they live at other resolutions.

**Motion** is previous minus current position in shares of the screen, without jitter, at render resolution.
The camera's part comes from depth. Whatever moves by itself writes only its own part, into a
third target of the scene pass that is cleared to zero. So still things need no code and blur can treat the two apart.

**Occlusion: GTAO** (Jimenez 2016) with the changes of XeGTAO, at half size, with bent normals. Its reach
stays below the distance of the probes, which hold everything larger, so nothing darkens twice. It enters
the light of the sky and the probes, never sunlight and never the finished picture.

| Considered   | Why not                                                        |
|--------------|----------------------------------------------------------------|
| SSAO, HBAO   | Needs tuning by eye; no bent normal                            |
| Ray tracing  | Alpha-tested plants in the millions, no hardware on older Macs |
| Full size    | Four times the cost for detail the temporal filter blurs anyway |

**Reflections stay inside the lighting pass.** Only wet ground is smooth enough to mirror, a few percent of the
pixels at most. A pass of its own would need the surface after rain, a target, a denoiser and a history. The
ray walks a pyramid of nearest depths and falls back to the ground maps, then the sky. That is already ordered by
confidence, and each takes only what the one before left.

**Grading is one table.** White balance, grading and tone mapping are functions of one colour. They are baked
into a small 3D table when a number changes and cost one lookup per pixel, whatever is set.

**Texture detail is paid for.** With fewer pixels inside than outside, textures have to be read finer than those pixels
ask for, or the filter has no detail to put back. It costs bandwidth in the scene pass, so every quality has its own amount.

**Local exposure: bilateral grid.** It separates the light of an area from its detail without halos and is read
once per pixel. Pyramids of the picture's brightness need several reads and leave halos.

**Depth of field: gather at half size**, near and far apart. Scattering sprites cost what the picture dictates.

**Motion blur: tiles** (McGuire 2012, Guertin 2014). Tiles where nothing moves are left alone.

**Effects are numbers from 0.** Everything about the picture is one plain struct of numbers. Zero turns an effect
off, with its passes and memory. So volumes can blend anything, and there is one place for every value.

## Vendor upscalers

The engine only runs on Metal. None of these can be linked into it:

| SDK    | Needs (from their documentation)   | Here                                     |
|--------|-------------------------------------|------------------------------------------|
| FSR    | Direct3D 12 or Vulkan               | Not integrated                           |
| DLSS   | Windows or Linux, NVIDIA RTX        | Not integrated                           |
| XeSS   | Windows, Direct3D or Vulkan         | Not integrated                           |
| MetalFX | macOS 13                           | `--upscaler=MetalFX-Temporal` or `MetalFX-Spatial`; without them, our own filter |

They would go behind the interface in `engine/gpu/upscale.odin`. The renderer asks the backend for a list of what works on this
computer, and gives every upscaler the same inputs: colour, depth, motion, jitter, how much the past is in doubt, and restart. A temporal
one takes the place of our filter; a spatial one takes the finished picture. The list only holds what the backend can do.

## Reflections

A shiny pixel asks five sources in turn. Each takes the share it is sure of and leaves the rest, so nothing counts twice:

1. **Mirrors** (`Renderer.reflections.mirrors`): a second camera behind the plane, cut to what can be seen in it, with clip distances at
   its surface. The two largest in view get one. What lies on the plane and faces along it uses the picture; its own small waves shift
   and blur it. `mirror_every` spares frames.
2. **The picture itself**, for smooth surfaces, as before.
3. **Probes** (`Renderer.reflections.probes`), at every roughness: boxes or balls whose walls bring each reflection to its place.
   One side of a cube is drawn per frame, then six blurred layers in three more frames, in a spare slot, so nobody sees half a probe.
   They are taken again when the sun, the ground or plants around them have changed, or all the time if they are `moving`.
   The most important ones get the memory.
4. **The maps of the ground** from above.
5. **The sky**. Mirrors and probes only store what stands before the sky, so clouds in them are never old.

Pictures for mirrors and probes are lit without mirrors and probes: a mirror in a mirror shows the sky. Without any in the world there
are no passes and no memory, and the lighting shader is the one without them.

Cost at 1920 x 1080, High, 67 percent inside, no models, medians of 100 frames: 6.05 ms without, 7.66 with two mirrors in view, 7.57 with
them in every second frame, 6.67 with eight probes that are up to date. Side of a probe: up to 1.6 ms in the frames that draw one.

## Edges without a history

SMAA 1x after Jimenez et al. 2012: edges, weights, mixing. In a test with boxes at 40 angles, against 16 samples per pixel: nothing
37.1 dB, FXAA 40.7, SMAA Low 42.5, High 43.3. It took 0.33 ms at 1080p, FXAA 0.48.

## Order of the passes

| Pass            | Reads                                             | Writes                               | When                         |
|-----------------|---------------------------------------------------|--------------------------------------|------------------------------|
| mirror, probe   | world, shadow maps, sky, light of the probes      | pictures of the surroundings         | a mirror in view; a probe that is out of date |
| scene           | world                                             | G-buffer, depth, own movement        | always; movement with weather, models and a history |
| clouds          | depth, weather, own history                       | clouds, half size                    | weather                      |
| depth pyramid   | depth                                             | nearest depth, 1/2 to 1/128          | occlusion or weather         |
| occlusion       | depth, pyramid, normals                           | bent normal and open share, half size | occlusion                   |
| motion          | depth now and before, own movement, clouds        | motion, doubt                        | a history                    |
| sun shadows     | depth, shadow maps                                | what the sun reaches                 | outdoors                     |
| lighting        | all above, sky, probes, last picture              | scene, exposed                       | always                       |
| resolve/upscale | scene, motion, doubt, depth, last picture         | picture, output size                 | a history                    |
| exposure        | scene                                             | exposure of the next frame           | outdoors                     |
| color table     | numbers of the picture                            | table                                | only when a number changes   |
| lens            | depth, scene                                      | distance of the focus, light of the sun | depth of field or flare   |
| defocus         | picture, depth, lens                              | picture                              | `defocus` > 0                |
| motion blur     | picture, depth, motion, own movement              | picture                              | `camera_blur` or `object_blur` > 0, and a history |
| areas           | picture                                           | brightness of areas                  | local exposure               |
| glare           | picture                                           | glare                                | `glare` > 0                  |
| post            | picture, glare, areas, lens, table                | output                               | always                       |
| fxaa or smaa    | output                                            | output                               | `--aa=FXAA`, `--aa=SMAA`     |
| rain, interface | table, depth                                      | output, at its full size             | when there are any           |

## Memory

At 2560 x 1440 with 67 percent inside, the engine holds 843.5 MB, 15.4 more than before: occlusion 3.7, depth pyramid 2.5, the rest
is the second depth and the doubt about the history. At 1920 x 1080 it is 777.8 MB, 9.3 more. All effects together add another 46 MB at
1080p, nearly all of it for two pictures of the output's size. Textures of an effect are made when it is first used and given back
in the first frame without it. Changing the resolution inside makes the targets anew; the history stays, as it has the output's size.

## Time

Apple M4, 10:00, broken clouds, no models, quality High, 67 percent inside, median of 150 frames, both versions one after the other.

| Milliseconds            | 2560 x 1440 | 1920 x 1080 | Goal at 1080p |
|-------------------------|-------------|-------------|---------------|
| Whole frame, before     | 7.58        | 4.74        |               |
| Whole frame, now        | 9.07        | 5.56        |               |
| Motion                  | 0.56        | 0.32        | 0.10 - 0.30   |
| Depth pyramid           | 0.78        | 0.46        | 0.05 - 0.20   |
| Occlusion               | 0.87        | 0.52        | 0.30 - 0.80   |
| Resolve, with upscaling | 1.61        | 0.90        | 0.70 - 2.10   |
| Exposure                | 0.24        | 0.17        | 0.05 - 0.20   |
| Glare                   | 0.45        | 0.26        | 0.15 - 0.50   |
| Post, with the table    | 0.66        | 0.48        | 0.10 - 0.30   |
| Local exposure          |             | 0.26        | 0.15 - 0.50   |
| Depth of field          |             | 0.89        | 0.40 - 1.20   |
| Motion blur, standing still |         | 0.41        | 0.20 - 0.60   |
| Whole frame, every effect on |        | 7.13        |               |

Passes overlap on this GPU, so they add up to more than the frame, and a pass is charged for what it shares: the pyramid takes
0.26 at 1440p when occlusion is off. Motion, pyramid and post miss their goals. Post missed its goal before, too. Of the
time that was added at 1440p, about 0.6 ms is finer textures, 0.7 occlusion, and the rest the pyramid. Reflections are
part of lighting and were not timed on a wet scene. Nothing was measured with models, as those of the demo are not in the repository.

What finer textures give, against a picture with nine samples per pixel, on ground at 1280 x 720:

| `texture_detail`        | Likeness  | Detail kept | Scene pass at 1440p |
|-------------------------|-----------|-------------|---------------------|
| 0 (Low, and as before)  | 38.9 dB   | 50 %        | 2.8 ms              |
| 0.5 (Medium, High)      | 39.4 dB   | 55 %        | 3.3 ms              |
| 1 (Ultra)               | 39.9 dB   | 59 %        | 3.9 ms              |
| 1.8 (Cinematic)         | 40.3 dB   | 65 %        | 5.1 ms              |

Leaves with holes gain more: in the test of the filter, 0.5 instead of 1.8 costs 0.6 to 1.8 dB. What it costs to draw a real forest finer
is not known yet, so High stays at 0.5.

## Risks

| Risk                                                | What is done about it                                                     |
|-----------------------------------------------------|---------------------------------------------------------------------------|
| Trails and flicker of the filter                    | A test films six moves and compares the last frame with sixteen samples per pixel |
| A jump shows the old place                          | `view_is_cut`, `Camera.cut`; leaving a debug view starts the history again |
| Occlusion darkens twice                             | Reach of 1.5 m, below the probes; the darker of painted and found counts; tested on open ground |
| Resolution swings back and forth                    | Steps of 5 percent, rest after each, more time needed to go up than down; tested with simulated load |
| Targets made anew cause a hitch                     | Only on a change of step; how long it takes was not measured              |
| The table for grading is too coarse                 | A test compares it with the formulas; 64 for Ultra and Cinematic          |
| A clip in a sharp, saturated grade shows the table  | Mean error stays below one step of 255, single colours are off by up to 70 with `Clipped` at 16 to 32 |
| Wrong use of Metal                                  | The API validation layer ran once without a message, in rain, with depth of field and local exposure; other modes were not tried |

## Where missing things would go

* **Transparent surfaces** need a mask for the filter, drawn after lighting, that raises the weight of the new frame.
* **Another vendor's upscaler** needs another backend of `engine/gpu` first.
* **Several views** take one `Renderer` each; nothing is shared between them but the world's files.
