# Oxygen3D

A 3D-only game engine in Odin. Runs on macOS (Metal) today; the GPU layer is
built so a Vulkan backend can be added without touching the rest.

## Build and run

    brew install odin sdl3 openexr
    ./setup.sh          # once: fetches the Slang shader compiler
    ./build.sh          # build/oxygen
    ./build/oxygen      # fly around
    ./test.sh

Run from the repository root. Click to look around with the mouse; Esc gives the pointer back, and
pressed again it closes the panels. Close the window or press Cmd+Q to quit. WASD, Space and Ctrl move, Shift is faster, the wheel sets the
speed. F4 copies the exact view as an `--at=` option and
saves it to `captures/view.txt`, to show the same picture again;
`captures/views.txt` keeps all of them. `--help` lists the options.

    ./build/oxygen --view=orbit                # ground, high or orbit
    ./build/oxygen --bench=300                 # GPU times, no window
    ./build/oxygen --shot=out.png              # picture, no window
    ./build/oxygen --shot=out.png --size=8K    # any size, whatever the display; .exr keeps the light
    ./build/oxygen --shot=out.png --frames=60  # a row of pictures, to look for flicker

The picture is drawn at 67% resolution and upscaled over several frames.
`--scale` changes that, `--aa=Off` turns it off (`SMAA` and `FXAA` smooth single pictures), and `--upscaler=MetalFX-Temporal` or
`MetalFX-Spatial` uses those of Apple,
which is sharper when nothing moves but costs over twice as much.

## Sun, sky and light

The sun stands where it does on the Earth at the date, time and place that are set. Sky,
haze, dusk and the light in the shade follow from the air it shines through. Light is in
real units and the exposure adapts by itself.

    ./build/oxygen --time=18:50 --date=2026-06-21      # local time
    ./build/oxygen --time=6:00 --time-speed=600        # ten minutes per second
    ./build/oxygen --haze=5000                         # see 5 km through morning mist
    ./build/oxygen --quality=Ultra                     # Low, Medium, High, Ultra, Cinematic, Custom

F5 opens the settings: time, place, sun, air, exposure, shadow distance and quality, all of
which change the picture at once. Save writes them to `captures/environment.json`, or to the file given
with `--environment=`. "Look inside", or `--show=` followed by a name, shows one part
alone, such as `Sunlight`, `Skylight`, `Transmittance`, `Rayleigh`, `Mie`, `Multiple`, `Air`, `Cascades`,
`Shadow_Map`, `Exposure` or `Tables`. `--no-shadows` and `--no-outdoors` turn things off.

Nights are black: there is no moon and there are no stars yet. Water is missing as well.
[docs/outdoor-lighting.md](docs/outdoor-lighting.md) explains how it works and what it costs.

## Weather

Clouds, wind, rain, snow, fog, storms and wet or white ground follow from the place, the date and a seed,
so the same moment always has the same weather. It can also be chosen; it then comes over gradually.

    ./build/oxygen --weather=Thunderstorm      # also Clear, Fair, Broken, Overcast, Drizzle, Heavy_Rain,
                                               # Mist, Dense_Fog, Snow, Dusty
    ./build/oxygen --seed=7                    # other natural weather
    ./build/oxygen --custom=quality.json       # own numbers for the quality, as saved in the F5 panel
    ./build/oxygen --budget=8                  # do less in clouds and light when the GPU needs over 8 ms

    ./build/oxygen --budget=8 --lowest-scale=0.5   # lower the resolution first, down to half
    ./build/oxygen --picture=captures/picture.json --tone=Neutral   # camera, lens, grading and film
    ./build/oxygen --look=film.cube            # a table of colours over the graded picture
    ./build/oxygen --aa=SMAA                   # smooth edges without a history; FXAA is simpler
    ./build/oxygen --altitude=3 --mirrors=3 --probes=4   # mirrors, a pond, and probes for reflections
    ./build/oxygen --forest=50000 --grass=1000000   # a made-up forest for load tests, see docs/measuring.md
    ./build/oxygen --altitude=8 --crowd=City --crowd-count=1000000   # a million stiff things, see docs/gpu-driven.md

F6 has the picture: tone curve, grading, local exposure, lens, depth of field and motion blur, with undo
and a switch to compare. All effects are off until a number asks for them.
The window starts with the settings it was left with, kept in `captures/`; `--fresh` starts without them.
[docs/panel-checklist.md](docs/panel-checklist.md) lists what to look at by hand.
[docs/image-formation.md](docs/image-formation.md) explains the way from light to picture,
[docs/image-status.md](docs/image-status.md) says what is done, tested and measured.
[docs/gpu-driven.md](docs/gpu-driven.md) explains how the GPU finds out what to draw, and
[GPU_RENDERING_STATUS.md](GPU_RENDERING_STATUS.md) how far that is.

F5 has everything else: amounts, wind, clouds, wet and snow by hand, and a button for lightning.
`--show=Weather_Map`, `Clouds`, `Fog`, `Probes`, `Relief` and `Bounced` look inside; `--no-weather` and
`--no-indirect` turn things off. [docs/clouds-gi-weather.md](docs/clouds-gi-weather.md) explains how it
works, what it costs and what is missing.

## Materials

Things and crowds can wear materials made of nodes, which become shaders while the program runs. F8 opens the editor.

    ./build/oxygen --scene=Gallery             # one ball of each; also Cliff, Vegetation, Wet, Decals, Stress
    ./build/oxygen --cook-materials            # make all shaders beforehand

[docs/materials.md](docs/materials.md) explains them, [MATERIAL_SYSTEM_STATUS.md](MATERIAL_SYSTEM_STATUS.md) says what is done.

## Landscapes

    ./build/oxygen --landscape=1               # mountains and rivers from a number; F9 has brushes, roads, rivers and layers

[docs/landscape.md](docs/landscape.md) explains them, [LANDSCAPE_SYSTEM_STATUS.md](LANDSCAPE_SYSTEM_STATUS.md) says what is done.

## Height maps

Terrain made in Gaea or any other tool goes on the planet as a height map:

    ./build/oxygen --map=peak.png --map-size=10 --map-height=2600
    ./build/oxygen --map=island.exr --only-map

Reads PNG, TIFF and EXR, and square little-endian RAW/R16 (16-bit whole) and R32
(32-bit real) files. Use at least 16 bits; 8-bit files give stepped ground.
`--map-size` is the width in km, `--map-height` the metres from value 0 to 1;
take both from the tool. For files that hold metres, use `--map-height=1`.

The map blends into the procedural ground at its edges (`--map-fade`), and
detail finer than its pixels is added (`--map-detail`). `--only-map` puts a plain
around it instead. In code, `render.load_maps` takes up to 16 maps, anywhere on
the planet; later ones lie on top.

EXR can be left out of a build with `-define:EXR=false`.

## Worlds

A world is a height map with masks beside it. The demo world is 32 x 32 km, made
with [GeoGen](https://jangafx.com/software/geogen):

    python3 assets/ground/fetch.py               # once: ground textures, 18 MB, CC0
    build/oxygen --world=worlds/kita/data
    build/oxygen --world=worlds/kita/data --place=0.4192,0.5325 --altitude=70 --pitch=-6

`--place` is how far east and south to start, from 0 to 1. The data is not in the
repository. To make it again:

    python3 worlds/kita/build.py                 # writes worlds/kita/geogen/kita.geogen
    open worlds/kita/geogen/kita.geogen          # in GeoGen: File > Export...
    python3 worlds/convert.py worlds/kita/geogen 32 worlds/kita/data

`worlds/geogen.py` reads and writes GeoGen projects, so the project itself is code.
Any other height map works too, from GeoGen, Gaea or elsewhere. Put it in a folder as
`height.png` (16 bits) or `height.exr` and say how high black and white are, in
metres. Ground below zero is drawn as a plain:

    python3 worlds/convert.py FOLDER 16 worlds/mine/data -200 1800

Masks `flow.png` and `sediment.png` beside it are used if they are there. Forest,
moisture, cold and sand follow from the shape of the land.

## Landscape auto material

`assets/ground/material.json` lists layers of ground and rules that place them.
Rules are painted over each other from first to last. Each can look at `slope`
(degrees), `height` (m) and the masks `forest`, `moisture`, `cold` and `sand`
(0 to 1). `"slope": [34, 43]` starts at
34 degrees and is full at 43; turn the numbers around for the opposite.

A layer is a folder with `color`, `normal` (OpenGL), `arm` (occlusion, roughness,
metal) and `height` as JPG or PNG. `size` is its width in metres, `tint`
multiplies the colour. Up to 8 layers and 16 rules.

## Models on the ground

`assets/models/forest.json` lists models, and rules that say where they stand:
share of the places, size, clumps, how far they follow the slope, and the same
ramps as the auto material (slope, height, forest, moisture, cold, sand).
The models themselves come from files and are not in the repository. For a Unity
package:

    tools/unitypackage.py FOREST.unitypackage UNPACKED prefab mat asset fbx tga png
    tools/models.py assets/models/forest.json UNPACKED assets/models/forest

The second step takes the levels of detail, materials and pictures of the
prefabs, compresses the pictures and writes one set. Mind the licence of a
package before giving anything away that was made from it.

The GPU plants cells of ground around the camera with the function that shapes the
terrain, then chooses what is in view and at which level of detail, and writes its
own draws. Levels fade into each other. Trees reach 1.5 km; farther away the ground shows the colour of the forest. They do not
move in the wind yet. `--no-models` turns everything off.

## Profiling

F1 shows the profiler, F2 freezes it, F3 saves a trace to `captures/` for
ui.perfetto.dev. Click a bar in the frame graph to study that frame, or a hitch
to see what caused it. The switches turn features off while running.

    ./build/oxygen --bench=200 --report=before.json    # then change something
    ./build/oxygen --bench=200 --compare=before.json   # fails when slower
    ./build/oxygen --bench=200 --fly=30 --trace=t.json

Add `profile.zone("name")` to a scope to time it, `profile.counter` to count.
GPU passes are timed by themselves. "GPU frame" is the time a frame adds to the
GPU's work; passes overlap, so they can add up to more. Build with
`-define:PROFILE=false` to leave the profiler out.

## Layout

| Path             | Contents                                                    |
|------------------|-------------------------------------------------------------|
| `engine/gpu`     | GPU layer; the only place that knows Metal                  |
| `engine/environment` | Date, place, sun, air and weather; knows nothing about the GPU |
| `engine/planet`  | Planet quadtree, tile streaming, ground height on the CPU   |
| `engine/texture` | Pictures in pages: cooking, files, and which pages stay in memory |
| `engine/heightmap` | Height map file readers                                   |
| `engine/render`  | Frame, terrain, models, air, light, shadows, clouds, weather |
| `engine/profile` | Timings, counters, hitches, traces and reports              |
| `engine/overlay` | The profiler and the settings on screen                     |
| `shaders`        | Slang shaders, compiled to `build/shaders`                  |
| `app`            | Viewer                                                      |

## Rules

- World positions are 64-bit and planet-centred. The GPU only gets offsets from
  the camera or a patch centre.
- Every feature is optional. Off means no memory, no passes, and compiled out of
  the other shaders.
- `height_at` exists in `engine/planet` (`height.odin`, `maps.odin`) and `shaders/planet.slang`.
  Change both; `./test.sh` checks that they agree.
- Budgets on an M1 Pro: 100+ FPS without terrain; 60 FPS as the design target
  for dense scenes, never below 30.
