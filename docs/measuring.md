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

## Results

Measured on 30 December 2026: Apple M4 with 10 GPU cores (families Apple9, Mac2, Metal4), 16 GB shared by CPU and GPU, macOS 27.0, a display of
1920x1080 at 165 Hz (so that size is also its native one). Quality High, 10:00, broken clouds, no validation, nothing else running on purpose.
Times are milliseconds. A series at the end repeated the first medians within about 1 %. Upscaled modes draw 67 % of the width and height.

Path *Walk*. Frame and GPU: median, 95th, 99th percentile.

| Scene | Output | Mode | FPS | 1% low | Frame | GPU | CPU | Memory (MB) |
|-------|--------|------|-----|--------|-------|-----|-----|-------------|
| Bare ground | 1280x720 | native, no anti-aliasing | 211 | 171 | 4.7 / 5.4 / 5.7 | 4.8 / 5.4 / 5.6 | 0.19 | 729 |
| Bare ground | 1280x720 | native, temporal | 190 | 163 | 5.2 / 5.8 / 6.1 | 5.3 / 5.8 / 6.1 | 0.19 | 753 |
| Bare ground | 1280x720 | own temporal upscaling | 279 | 233 | 3.6 / 4.1 / 4.3 | 3.6 / 4.1 / 4.3 | 0.18 | 730 |
| Bare ground | 1280x720 | MetalFX Spatial | 298 | 247 | 3.4 / 3.9 / 4.0 | 3.4 / 3.9 / 4.0 | 0.20 | 732 |
| Bare ground | 1280x720 | MetalFX Temporal | 235 | 190 | 4.3 / 5.0 / 5.2 | 4.3 / 5.0 / 5.1 | 0.19 | 769 |
| Bare ground | 1920x1080 | native, no anti-aliasing | 115 | 104 | 8.6 / 9.3 / 9.5 | 8.6 / 9.3 / 9.5 | 0.19 | 773 |
| Bare ground | 1920x1080 | native, temporal | 102 | 93 | 9.8 / 10.4 / 10.6 | 9.8 / 10.4 / 10.7 | 0.20 | 826 |
| Bare ground | 1920x1080 | own temporal upscaling | 161 | 142 | 6.2 / 6.8 / 7.0 | 6.2 / 6.7 / 7.0 | 0.19 | 780 |
| Bare ground | 1920x1080 | MetalFX Spatial | 172 | 151 | 5.8 / 6.3 / 6.6 | 5.8 / 6.4 / 6.6 | 0.22 | 782 |
| Bare ground | 1920x1080 | MetalFX Temporal | 135 | 118 | 7.4 / 8.1 / 8.3 | 7.4 / 8.1 / 8.3 | 0.20 | 866 |
| Bare ground | 2560x1440 | native, no anti-aliasing | 72 | 67 | 14.0 / 14.6 / 14.8 | 14.0 / 14.6 / 14.8 | 0.18 | 838 |
| Bare ground | 2560x1440 | native, temporal | 62 | 59 | 16.0 / 16.7 / 17.0 | 16.0 / 16.7 / 17.0 | 0.19 | 936 |
| Bare ground | 2560x1440 | own temporal upscaling | 102 | 93 | 9.8 / 10.5 / 10.7 | 9.8 / 10.4 / 10.7 | 0.20 | 850 |
| Bare ground | 2560x1440 | MetalFX Spatial | 110 | 100 | 9.1 / 9.7 / 9.9 | 9.1 / 9.7 / 10.0 | 0.21 | 853 |
| Bare ground | 2560x1440 | MetalFX Temporal | 84 | 78 | 11.8 / 12.5 / 12.7 | 11.8 / 12.5 / 12.6 | 0.19 | 1000 |
| 10,000 trees, 100,000 tufts | 1280x720 | native, no anti-aliasing | 178 | 149 | 5.6 / 6.4 / 6.5 | 5.7 / 6.4 / 6.5 | 0.21 | 844 |
| 10,000 trees, 100,000 tufts | 1280x720 | native, temporal | 160 | 133 | 6.2 / 7.2 / 7.4 | 6.2 / 7.2 / 7.5 | 0.21 | 875 |
| 10,000 trees, 100,000 tufts | 1280x720 | own temporal upscaling | 234 | 176 | 4.2 / 5.2 / 5.6 | 4.2 / 5.2 / 5.7 | 0.21 | 849 |
| 10,000 trees, 100,000 tufts | 1280x720 | MetalFX Spatial | 249 | 183 | 4.0 / 4.9 / 5.4 | 4.0 / 4.9 / 5.5 | 0.23 | 851 |
| 10,000 trees, 100,000 tufts | 1280x720 | MetalFX Temporal | 205 | 168 | 4.9 / 5.7 / 5.9 | 4.9 / 5.6 / 5.8 | 0.22 | 888 |
| 10,000 trees, 100,000 tufts | 1920x1080 | native, no anti-aliasing | 100 | 90 | 10.1 / 10.8 / 11.1 | 10.0 / 10.8 / 11.0 | 0.21 | 889 |
| 10,000 trees, 100,000 tufts | 1920x1080 | native, temporal | 88 | 77 | 11.4 / 12.4 / 12.9 | 11.4 / 12.4 / 12.9 | 0.21 | 958 |
| 10,000 trees, 100,000 tufts | 1920x1080 | own temporal upscaling | 141 | 116 | 7.1 / 8.0 / 8.6 | 7.1 / 8.0 / 8.5 | 0.21 | 903 |
| 10,000 trees, 100,000 tufts | 1920x1080 | MetalFX Spatial | 152 | 123 | 6.6 / 7.6 / 8.1 | 6.6 / 7.6 / 8.1 | 0.23 | 905 |
| 10,000 trees, 100,000 tufts | 1920x1080 | MetalFX Temporal | 118 | 104 | 8.5 / 9.2 / 9.6 | 8.5 / 9.2 / 9.5 | 0.22 | 990 |
| 10,000 trees, 100,000 tufts | 2560x1440 | native, no anti-aliasing | 62 | 58 | 16.2 / 17.0 / 17.1 | 16.2 / 17.0 / 17.2 | 0.21 | 958 |
| 10,000 trees, 100,000 tufts | 2560x1440 | native, temporal | 53 | 49 | 18.8 / 19.9 / 20.3 | 18.9 / 19.9 / 20.3 | 0.22 | 1081 |
| 10,000 trees, 100,000 tufts | 2560x1440 | own temporal upscaling | 90 | 79 | 11.1 / 12.1 / 12.7 | 11.1 / 12.1 / 12.7 | 0.21 | 979 |
| 10,000 trees, 100,000 tufts | 2560x1440 | MetalFX Spatial | 96 | 83 | 10.5 / 11.4 / 12.0 | 10.5 / 11.4 / 12.0 | 0.23 | 982 |
| 10,000 trees, 100,000 tufts | 2560x1440 | MetalFX Temporal | 75 | 69 | 13.5 / 14.2 / 14.4 | 13.5 / 14.2 / 14.3 | 0.22 | 1129 |
| 100,000 trees, 1,000,000 tufts | 1920x1080 | native, no anti-aliasing | 72 | 61 | 13.9 / 15.3 / 15.6 | 13.9 / 15.2 / 15.6 | 0.23 | 968 |
| 100,000 trees, 1,000,000 tufts | 1920x1080 | native, temporal | 65 | 54 | 15.5 / 17.0 / 17.8 | 15.5 / 17.0 / 17.8 | 0.24 | 1037 |
| 100,000 trees, 1,000,000 tufts | 1920x1080 | own temporal upscaling | 93 | 74 | 10.8 / 12.3 / 12.8 | 10.7 / 12.4 / 12.9 | 0.24 | 983 |
| 100,000 trees, 1,000,000 tufts | 1920x1080 | MetalFX Spatial | 96 | 75 | 10.4 / 11.8 / 12.6 | 10.4 / 11.7 / 12.6 | 0.26 | 985 |
| 100,000 trees, 1,000,000 tufts | 1920x1080 | MetalFX Temporal | 82 | 69 | 12.2 / 13.4 / 13.8 | 12.2 / 13.3 / 13.7 | 0.25 | 1069 |

How the made-up forest scales, 1920x1080, own temporal upscaling, 100,000 tufts asked for:

| Trees standing | FPS | 1% low | GPU median | GPU 99% | Plants drawn | Their triangles |
|----------------|-----|--------|------------|---------|--------------|-----------------|
| 1,020 | 145 | 120 | 6.9 | 8.3 | 18,153 | 42,510 |
| 10,495 | 141 | 117 | 7.1 | 8.5 | 19,291 | 111,164 |
| 53,852 | 127 | 101 | 7.7 | 9.7 | 24,281 | 323,066 |
| 107,310 | 113 | 85 | 8.3 | 11.5 | 30,653 | 601,590 |

The ground adds about 926,000 triangles, and a frame has 51 draw calls. In *Flight* at 40 m/s, with ground and plants loading, 10,000 trees
gave 153 FPS and 120 for the slowest hundredth.

### What takes the time

Longest passes in the median, native temporal at 1920x1080 with 100,000 trees and 1,000,000 tufts, 15.5 ms:

| Pass | Median | 95% |
|------|--------|-----|
| scene | 6.69 | 7.10 |
| sun shadows | 2.76 | 3.22 |
| lighting | 1.71 | 2.10 |
| occlusion | 1.26 | 1.48 |
| motion | 1.23 | 1.52 |
| resolve | 0.96 | 0.97 |
| cloud history | 0.92 | 1.15 |
| shadow maps | 0.86 | 4.11 |
| scatter look | 0.78 | 0.97 |
| post | 0.62 | 1.00 |

* The GPU is the limit everywhere; the CPU works about 0.2 ms per frame.
* Shadow maps swing the most from frame to frame, 0.9 ms in the median and 4.1 in the 95th percentile, so they are the likely cause of the slowest frames.
* **MetalFX Temporal costs more than our own filter here** (8.5 against 7.1 ms at 1080p in the forest) and is steadier after jumps and on moving things.
  MetalFX Spatial is the fastest and keeps the least detail. The own filter stays the default.
* Starting: 0.9 s for the shaders the first time after a change, 0.01 s later, see [metal.md](metal.md).
