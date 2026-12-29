# Oxygen3D

A 3D-only game engine in Odin. Runs on macOS (Metal) today; the GPU layer is
built so a Vulkan backend can be added without touching the rest.

## Build and run

    brew install odin sdl3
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
- `height_at` exists in `engine/planet/height.odin` and `shaders/planet.slang`.
  Change both; `./test.sh` checks that they agree.
- Budgets on an M1 Pro: 100+ FPS without terrain; 60 FPS as the design target
  for dense scenes, never below 30.
