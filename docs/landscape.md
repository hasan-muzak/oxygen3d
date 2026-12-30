# Landscapes

Ground that rivers have shaped, that can be worked on while it is seen, and that says what lies where. It lies on the planet; around it the planet goes on.

    ./build/oxygen --landscape=1                       # 8 km, made from the number 1; F9 opens the tools
    ./build/oxygen --landscape=1 --landscape-size=64 --landscape-samples=4096 --landscape-levels=3   # samples down to 2 m around the eye
    ./build/oxygen --landscape=1 --landscape-size=16 --landscape-levels=2 --landscape-store=big.store   # all levels into a file
    ./build/oxygen --landscape-file=big.store          # and read piece by piece; also a .land file saved with F9

What is finished, tested and missing is in [LANDSCAPE_SYSTEM_STATUS.md](../LANDSCAPE_SYSTEM_STATUS.md).

## Why it is built like this

The engine had a quadtree on a cube around the planet, with patches of 32 x 32 squares that change gently into coarser ones, skirts against cracks,
and tiles of heights, normals and layers made by the GPU. That stayed. Clipmaps would need their own way over a ball, and the tree already
gives levels by the error on the screen. Choosing the patches costs the CPU 0.1 to 0.2 ms together with everything else in a frame, so moving that
to the GPU, or asking which patches hide behind hills, has little to win.

A landscape is a map of heights that lies on this ground:

1. `engine/landscape` holds the ground as made, and layers of changes in tiles, so nothing that people do destroys what was there. It knows nothing of the GPU.
2. `engine/render/landscape.odin` gives heights and signs to the GPU and has only those tiles made again that a change touches.
3. `engine/render/windows.odin` lays up to six levels of finer squares around the eye.
4. `assets/ground/material.json` says which layer of ground lies where.

## Making

`generate` makes plains, hills and ranges from noise, lets rivers cut in at an eighth of the detail, then rains on all of it and lets loose ground slide.
The same number makes the same land. The raw shape depends only on the place; water needs the whole landscape, so tiles cannot be made one by one before
it has run. Finer levels do depend on nothing but the place.

1024 x 1024 heights take about 1 s and 4096 x 4096 about 16 s on all processors.

## Working (F9)

Raise, lower, flatten, smooth, sharpen, roughen, terrace, ramp, wear by water, stamp, erase and paint, each with radius, strength, hardness, spacing and form.
Roads and rivers are laid by points, in a layer of their own. *Copy* and *Paste* take a piece to another place, higher or upside down as well.
Layers can be hidden, locked, moved and made weaker.

Left button works, right button looks around, `[` and `]` change the size, Cmd+Z and Shift+Cmd+Z go back and forward, Return ends a road.

A dab of 40 m takes 0.07 ms and one of 200 m 0.53 ms, whatever the size of the land. Where water flows is worked out on another thread after the button is let go.

## What lies where

`material.json` has up to 8 layers and 16 rules, later rules over earlier ones. A rule can look at slope (degrees), height (m), forest, moisture, cold, sand,
hollow (-1 crest to 1 hole), flow of water and shade. Two numbers are the ends of a ramp, in either order. `breakup` frays the edge. Painting goes over all rules.

    {"layer": "rock", "slope": [34, 43], "breakup": 0.4}

A layer has `size` (m), `tint`, `bump` and `soft`: 0.02 lets its stones stick out with hard edges, 0.25 is usual, 1 blends widely.
Biomes come from cold, moisture, rain and height, which rules read themselves, so there is no rule for a biome by name.

No texture shows its repetition: each pixel takes one of the turned and moved copies around it. Of eight layers only the ones that show are read, three at most.

Plants follow slope, height, forest, moisture, cold and sand, but not hollow, flow, shade or paint.

## Asking

`landscape.height_at`, `normal_at`, `slope_at`, `heights_at` (many), `copy_heights` (a region), `place_at` (moisture, cold, biomes) and `raycast` need only the CPU.
`render.ask_ground` and `raycast_ground` also know the planet around it and the layers. A ray over 1.3 km takes about 1 µs.

`render.rest_on_ground` gives a body the colour of the ground at its foot, so no hard line shows where a stone goes into it.

## Larger than memory

The coarse samples of the whole landscape are always there. Finer squares of 1024 samples follow the eye, coarsest first, made on another thread or read
from a `.store`. Until one is there the coarser ground is seen, so there are no holes, also after a jump. Four levels take 67 MB, however large the land is.
A tile in a file that is damaged is refused, and the coarser ground stays.

Brushes work on the coarse samples only. Rays look along the coarse ground first and can miss a fine bump that stands alone.

## What it costs

Apple M4, 9:30, clear, no trees (their models were not there), temporal filter, 180 frames, 30 m up unless said otherwise. One run each; the one that was repeated came out the same to
0.02 ms. Median / 95 % of the time of the GPU for a frame, in ms. *Ground* is the pass that draws all surfaces, here the ground alone.

| Landscape | View | Output | Frame | Ground | Triangles | Landscape (MB) | All (MB) |
|---|---|---|---|---|---|---|---|
| 1 km, 512² | ground | 1080p | 5.23 / 5.49 | 2.33 | 933,888 | 2.1 | 783 |
| | 2500 m up | 1080p | 4.77 / 5.00 | 1.51 | 604,160 | | |
| | 1.8 m up | 1080p | 4.98 / 5.19 | 1.23 | 872,448 | | |
| 4 km, 1024² | ground | 1080p | 4.65 / 5.01 | 1.89 | 915,456 | 8.4 | 789 |
| | 2500 m up | 1080p | 4.70 / 5.01 | 1.43 | 612,352 | | |
| | 1.8 m up | 1080p | 4.97 / 5.21 | 1.27 | 839,680 | | |
| 16 km, 2048² | ground | 1080p | 5.17 / 5.43 | 2.42 | 897,024 | 33.6 | 815 |
| | 2500 m up | 1080p | 5.38 / 5.59 | 2.00 | 583,680 | | |
| | 1.8 m up | 1080p | 4.81 / 5.02 | 1.04 | 821,248 | | |
| 64 km, 2048² and 4 levels | ground | 1080p | 4.51 / 4.89 | 1.79 | 1,052,672 | 100.7 | 882 |
| | ground | 1440p | 7.35 / 7.62 | 2.31 | 1,052,672 | | 947 |
| | ground | 4K | 15.39 / 15.67 | 3.45 | 1,054,720 | | 1139 |
| | 2500 m up | 1080p | 4.83 / 5.08 | 1.49 | 690,176 | | |
| | 1.8 m up | 1080p | 4.92 / 5.12 | 1.25 | 980,992 | | |
| | 80 m up, 250 m/s | 1080p | 5.98 / 7.00 | 1.56 | 1,042,432 | | |

The CPU needs 0.16 to 0.21 ms for a frame, 0.40 (95 %: 1.40) in flight. The views differ between the sizes, so the rows say what each costs, not that larger is cheaper.
These were taken before `soft` was added, which changes nothing in the picture at its usual value and was not timed by itself.
