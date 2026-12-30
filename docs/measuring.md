# Measuring

    ./build/oxygen --forest=50000 --grass=1000000 --suite=build/suite.json

draws fixed camera paths with every way to make edges and to scale up, at 1280x720, 1920x1080 and 2560x1440, prints a table and
writes all numbers as JSON: machine, frame rate, times of the frame on CPU and GPU with their 95th and 99th percentiles, times of all
passes, memory, and what was drawn. `--suite-sizes`, `--suite-path` and `--suite-mode` choose a part of it.

* The camera moves by frames and not by the clock, so every run draws the same pictures. *Walk* is at eye level, *Flight* passes over at
  40 m/s and has to load ground and plants, *Turn* is a full turn on the spot.
* Nothing is shown, so no display slows the frames down. Before the clock starts, everything is loaded and every pipeline has run.
* *1% low* is the rate of the slowest hundredth of 300 frames, which is three frames: it moves from run to run.
* The times of passes overlap, so they add up to more than the frame. What belongs to *shadows*, *temporal* and *post* are such sums.
* Triangles and plants are counted on the same path afterwards, as counting copies buffers.

## The made-up forest

`--forest=N` makes trees, grass and stones from numbers alone (`engine/forest`), so load can be measured without files. **It is
synthetic. It tells how the engine scales, not how fast a forest made by artists would be.** Two kinds of trees with four levels of detail
each, tufts of grass, stones; leaves are cut from pictures; wind, shadows, bounced light, clouds and fog work as for other plants.
`--grass`, `--rocks`, `--tree-reach`, `--grass-reach`, `--tree-triangles` and `--plain-forest` change it. The numbers are those around the
camera; how many are standing and how many are drawn is counted on the GPU and printed.
