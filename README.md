# Oxygen3D

A 3D-only game engine in Odin. Runs on macOS (Metal) today; the GPU layer is
built so a Vulkan backend can be added without touching the rest.

## Build and run

    brew install odin sdl3 openexr
    ./setup.sh          # once: fetches the Slang shader compiler
    ./build.sh          # build/oxygen
    ./build/oxygen      # fly around
    ./test.sh

Run from the repository root. Click to capture the mouse, Esc to release it and
again to quit. WASD, Space and Ctrl move, Shift is faster, the wheel sets the
speed, Q and E move the sun. F4 copies the exact view as an `--at=` option and
saves it to `captures/view.txt`, to show the same picture again;
`captures/views.txt` keeps all of them. `--help` lists the options.

    ./build/oxygen --view=orbit                # ground, high or orbit
    ./build/oxygen --bench=300 --no-terrain    # GPU times, no window
    ./build/oxygen --shot=out.png              # picture, no window

The picture is drawn at 67% resolution and upscaled over several frames.
`--scale` changes that, `--aa=Off` turns it off, and `--aa=Vendor` uses MetalFX,
which is sharper when nothing moves but costs over twice as much.

## Height maps

Terrain made in Gaea or any other tool goes on the planet as a height map:

    ./build/oxygen --map=peak.png --map-size=10 --map-height=2600
    ./build/oxygen --map=island.exr --only-map

Reads PNG, TIFF and EXR, and square little-endian RAW/R16 (16-bit whole) and R32
(32-bit real) files. Use at least 16 bits; 8-bit files give stepped ground.
`--map-size` is the width in km, `--map-height` the metres from value 0 to 1;
take both from the tool. For files that hold metres, use `--map-height=1`.

The map blends into the procedural ground at its edges (`--map-fade`), and
detail finer than its pixels is added (`--map-detail`). `--only-map` puts sea
around it instead. In code, `render.load_maps` takes up to 16 maps, anywhere on
the planet; later ones lie on top.

EXR can be left out of a build with `-define:EXR=false`.

## Worlds

A world is a height map with masks beside it. The demo world is 32 x 32 km, made
with [Astra Terrain](https://github.com/astra-3d/astra-terrain):

    python3 assets/ground/fetch.py               # once: ground textures, 18 MB, CC0
    build/oxygen --world=worlds/kita/data
    build/oxygen --world=worlds/kita/data --place=0.6,0.66 --altitude=60

`--place` is how far east and south to start, from 0 to 1. The data is not in the
repository. To make it again, build Astra Terrain with `worlds/astra-run.patch`,
which lets it run without a window, then:

    python3 worlds/kita/build.py ASTRA/src/editor/library.txt OUT
    astra-terrain --run OUT/kita.astra --resolution 4096 > OUT/log.txt
    python3 worlds/convert.py OUT 32 worlds/kita/data

The converter finds the water itself, with `tools/rivers`: rain runs down the land
at full resolution, large hollows become lakes, and rivers cut into the lowest
ground, so no water stands above its banks. Steep places become waterfalls.

## Water

Seas have waves from a wind spectrum (`--wind`, in m/s); rivers follow the flow of
the world. The surface bends what lies below it, mirrors the picture above it and
gathers light on shallow ground. Waterfalls are sheets that fly off the edge, with
spray where they land. `--no-water` turns all of it off, and then it costs nothing.

## Landscape auto material

`assets/ground/material.json` lists layers of ground and rules that place them.
Rules are painted over each other from first to last. Each can look at `slope`
(degrees), `height` (m), `shore` (m above the nearest water) and the masks
`forest`, `moisture`, `cold` and `sand` (0 to 1). `"slope": [34, 43]` starts at
34 degrees and is full at 43; turn the numbers around for the opposite.

A layer is a folder with `color`, `normal` (OpenGL), `arm` (occlusion, roughness,
metal) and `height` as JPG or PNG. `size` is its width in metres, `tint`
multiplies the colour. Up to 8 layers and 16 rules.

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
| `engine/planet`  | Planet quadtree, tile streaming, ground height on the CPU   |
| `engine/heightmap` | Height map file readers                                   |
| `engine/render`  | Frame, atmosphere, terrain, shadow and temporal modules     |
| `engine/profile` | Timings, counters, hitches, traces and reports              |
| `engine/overlay` | The profiler on screen                                      |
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
