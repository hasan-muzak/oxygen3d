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
speed, Q and E move the sun. `--help` lists the options.

    ./build/oxygen --view=orbit                # ground, high or orbit
    ./build/oxygen --bench=300 --no-terrain    # GPU times, no window
    ./build/oxygen --shot=out.png              # picture, no window

## Layout

| Path             | Contents                                                    |
|------------------|-------------------------------------------------------------|
| `engine/gpu`     | GPU layer; the only place that knows Metal                  |
| `engine/planet`  | Planet quadtree, tile streaming, ground height on the CPU   |
| `engine/render`  | Frame, atmosphere and terrain modules                       |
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
