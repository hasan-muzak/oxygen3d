# Measuring

    ./build/oxygen --forest=50000 --grass=1000000 --suite=build/suite.json

draws fixed camera paths with every way to make edges and to scale up, at 1280x720, 1920x1080 and 2560x1440, prints a table and
writes all numbers as JSON: machine, frame rate, times of the frame on CPU and GPU with their 95th and 99th percentiles, times of all
passes, memory, and what was drawn. `--suite-sizes`, `--suite-path` and `--suite-mode` choose a part of it. A table for people is written
beside it, as `suite.md`.

* `--suite-sizes=all` goes from 720p to 8K, `--suite-sizes=4K,5120x2160` takes any. The display does not matter.
* Before a large size is tried, its memory is forecast. What does not fit into `--memory-limit` gigabytes (80 % of what the system
  advises, if not given) or into the largest texture is left out, and the reason is in the results. Nothing is ever made smaller silently.
* `--size=4K --shot=out.png` draws one picture of that size, `--shot=out.exr` its light before the camera. In the window, F6 has the
  size, F7 saves the picture in full; the window shows it smaller.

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

### Every size from 720p to 8K

Same place and path as the forest of 10,000 trees above, measured in one series on the display of 1920x1080. **The display does not
limit the size**: pictures are drawn into textures of the full size and nothing is shown, scaled or waited for. *Native* draws every pixel;
the others draw 67 % of the width and height. Clouds, occlusion and the depth pyramid have half the inner size at every size, as always.
1080p and 4K were repeated at the end; medians moved by at most 2.1 %.

| Output | Mode | Inside | FPS | 1% low | Frame | GPU | Memory (MB) |
|--------|------|--------|-----|--------|-------|-----|-------------|
| 720p | native, no anti-aliasing | 1280x720 | 177.4 | 148.3 | 5.7 / 6.4 / 6.7 | 5.6 | 844 |
| 720p | native, temporal | 1280x720 | 160.1 | 131.4 | 6.3 / 7.2 / 7.5 | 6.2 | 875 |
| 720p | own temporal upscaling | 858x482 | 234.7 | 178.8 | 4.2 / 5.1 / 5.6 | 4.2 | 849 |
| 720p | MetalFX Spatial | 858x482 | 249.5 | 182.9 | 4.0 / 4.9 / 5.4 | 4.0 | 851 |
| 720p | MetalFX Temporal | 858x482 | 204.8 | 168.1 | 4.9 / 5.6 / 5.8 | 4.9 | 888 |
| 1080p | native, no anti-aliasing | 1920x1080 | 100.1 | 90.5 | 10.0 / 10.8 / 11.0 | 10.0 | 889 |
| 1080p | native, temporal | 1920x1080 | 87.7 | 77.1 | 11.4 / 12.5 / 12.9 | 11.4 | 958 |
| 1080p | own temporal upscaling | 1286x724 | 140.4 | 116.9 | 7.1 / 8.0 / 8.5 | 7.1 | 903 |
| 1080p | MetalFX Spatial | 1286x724 | 152.5 | 124.3 | 6.5 / 7.6 / 8.0 | 6.6 | 905 |
| 1080p | MetalFX Temporal | 1286x724 | 118.4 | 104.1 | 8.5 / 9.2 / 9.5 | 8.5 | 990 |
| 1440p | native, no anti-aliasing | 2560x1440 | 62.7 | 58.3 | 16.1 / 16.8 / 17.0 | 16.1 | 958 |
| 1440p | native, temporal | 2560x1440 | 54.2 | 49.6 | 18.5 / 19.7 / 20.1 | 18.5 | 1081 |
| 1440p | own temporal upscaling | 1715x965 | 90.7 | 79.3 | 11.0 / 12.1 / 12.6 | 11.0 | 979 |
| 1440p | MetalFX Spatial | 1715x965 | 97.1 | 83.1 | 10.3 / 11.3 / 12.0 | 10.3 | 982 |
| 1440p | MetalFX Temporal | 1715x965 | 75.0 | 69.0 | 13.4 / 14.2 / 14.4 | 13.4 | 1129 |
| 4K | native, no anti-aliasing | 3840x2160 | 30.3 | 28.8 | 33.3 / 34.3 / 34.6 | 33.3 | 1136 |
| 4K | native, temporal | 3840x2160 | 26.1 | 24.6 | 38.6 / 39.9 / 40.4 | 38.6 | 1413 |
| 4K | own temporal upscaling | 2573x1447 | 45.9 | 42.0 | 21.9 / 23.2 / 23.7 | 21.9 | 1188 |
| 4K | MetalFX Spatial | 2573x1447 | 48.8 | 45.2 | 20.6 / 21.6 / 22.0 | 20.6 | 1193 |
| 4K | MetalFX Temporal | 2573x1447 | 37.2 | 35.1 | 27.1 / 27.9 / 28.3 | 27.1 | 1521 |
| 5K | native, no anti-aliasing | 5120x2880 | 18.0 | 16.9 | 56.0 / 58.0 / 58.8 | 56.0 | 1388 |
| 5K | native, temporal | 5120x2880 | 15.4 | 14.0 | 65.4 / 68.5 / 70.2 | 65.4 | 1877 |
| 5K | own temporal upscaling | 3430x1930 | 27.3 | 25.5 | 36.9 / 38.3 / 38.8 | 36.9 | 1473 |
| 5K | MetalFX Spatial | 3430x1930 | 28.8 | 27.4 | 35.0 / 36.0 / 36.4 | 35.0 | 1481 |
| 5K | MetalFX Temporal | 3430x1930 | 21.8 | 20.7 | 46.3 / 47.5 / 48.0 | 46.4 | 2064 |
| 8K | native, no anti-aliasing | 7680x4320 | 8.4 | 7.9 | 120.4 / 124.6 / 126.2 | 120.5 | 2110 |
| 8K | native, temporal | 7680x4320 | 7.1 | 6.7 | 142.1 / 147.4 / 149.3 | 142.2 | 3211 |
| 8K | own temporal upscaling | 5146x2894 | 12.8 | 12.1 | 78.8 / 81.3 / 82.2 | 78.8 | 2296 |
| 8K | MetalFX Spatial | 5146x2894 | 13.4 | 12.8 | 75.1 / 77.1 / 77.7 | 75.1 | 2315 |
| 8K | MetalFX Temporal | 5146x2894 | 10.1 | 9.1 | 99.1 / 102.7 / 108.5 | 99.1 | 3621 |

Four times as many pixels take 3.3 to 3.7 times as long natively, from 1080p to 4K and from 4K to 8K. 4K at 60 FPS is out of reach of this
machine in this place: the fastest way gives 49.

The memory is that of Metal. `memory_program` in result files made before 30 December 2026, 13:30, is too high: the suite did not give
back its own notes on each frame, which added up over a series.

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
