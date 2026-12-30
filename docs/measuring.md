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

## Many stiff things

    ./build/oxygen --altitude=8 --weather=Broken --time=10 --crowd=City --crowd-count=1000000 --suite=build/city.json --suite-sizes=1080p --suite-path=Walk --suite-steps=CPU,Levels,Occlusion,All

compares the steps of [drawing by the GPU](gpu-driven.md) in a place made from numbers (`app/crowds.odin`). **These places are synthetic, too.**
*Rocks*: stones of 9,000 triangles and five coarser levels, 15 cm to 3 m, on open mountains; more of them reach farther. *City*: one house for
nine crates, blocks of 16 houses with one shape from far away. *Open*: everything can be seen, floating over the land. *Dynamic*: a tenth of the
stones fly, and 64 come and go in every frame.

1920x1080, native with the temporal filter, High, path *Walk*, 300 frames. Frame: median and 95th percentile in ms. What is drawn is counted at the
end of the path. Every series but *Open* was run twice; medians differ by at most 9 %. The first run of *Open* was disturbed by another program
and is not used, so that place stands on one run. The first run is shown; the CPU took 2.16 ms in the city of a million in it and 0.41 in the second.
*Rocks* with 100,000 was measured shortly before hidden things were made automatic; what is shown of it did not change with that.

| Place | Way | FPS | 1% low | Frame | CPU ms | Draws | Things drawn | Triangles | Memory (MB) |
|-------|-----|-----|--------|-------|--------|-------|--------------|-----------|-------------|
| Rocks, 10,000 | one by one, no levels | 52 | 44 | 18.0 / 22.3 | 0.55 | 19 | - | - | 865 |
| Rocks, 10,000 | list from the CPU | 96 | 85 | 10.4 / 11.2 | 0.59 | 115 | 2,820 | 2,663,566 | 871 |
| Rocks, 10,000 | GPU, beside the picture | 55 | 40 | 17.2 / 23.1 | 0.29 | 115 | 2,453 | 22,146,490 | 871 |
| Rocks, 10,000 | + levels of detail | 96 | 83 | 10.4 / 11.1 | 0.26 | 115 | 2,820 | 2,663,566 | 871 |
| Rocks, 10,000 | + always hidden things | 87 | 37 | 10.8 / 17.2 | 0.29 | 187 | 2,797 | 2,657,032 | 876 |
| Rocks, 10,000 | everything, as it decides itself | 94 | 82 | 10.6 / 11.3 | 0.41 | 115 | 2,820 | 2,663,566 | 876 |
| Rocks, 100,000 | list from the CPU | 88 | 67 | 11.1 / 13.9 | 4.56 | 115 | 17,019 | 7,399,998 | 890 |
| Rocks, 100,000 | + levels of detail | 87 | 67 | 11.0 / 14.1 | 0.22 | 115 | 17,019 | 7,399,998 | 890 |
| Rocks, 100,000 | + always hidden things | 85 | 66 | 11.4 / 13.7 | 0.24 | 187 | 16,591 | 7,288,502 | 895 |
| Rocks, 500,000 | list from the CPU | 72 | 44 | 16.2 / 17.2 | 16.16 | 115 | 44,921 | 14,023,794 | 969 |
| Rocks, 500,000 | everything, as it decides itself | 77 | 58 | 12.5 / 16.7 | 0.22 | 146 | 41,791 | 13,340,738 | 974 |
| Rocks, 1,000,000 | list from the CPU | 38 | 23 | 31.9 / 33.9 | 31.90 | 115 | 66,689 | 18,568,614 | 1069 |
| Rocks, 1,000,000 | everything, as it decides itself | 70 | 45 | 14.0 / 20.5 | 0.35 | 146 | 61,506 | 17,474,932 | 1076 |
| City, 100,000 | list from the CPU | 133 | 94 | 7.5 / 9.2 | 4.25 | 1207 | 52,933 | 1,230,852 | 906 |
| City, 100,000 | + levels of detail | 128 | 110 | 7.8 / 8.8 | 0.30 | 1207 | 52,933 | 1,230,852 | 907 |
| City, 100,000 | + always hidden things | 125 | 106 | 8.0 / 9.0 | 0.41 | 2007 | 6 | 89,856 | 910 |
| City, 100,000 | everything, as it decides itself | 129 | 109 | 7.7 / 8.8 | 0.41 | 2007 | 6 | 89,856 | 913 |
| City, 1,000,000 | list from the CPU | 35 | 22 | 34.4 / 37.1 | 34.40 | 1207 | 179,182 | 2,671,200 | 1161 |
| City, 1,000,000 | + levels of detail | 106 | 80 | 9.2 / 11.3 | 0.31 | 1207 | 179,182 | 2,671,200 | 1173 |
| City, 1,000,000 | + always hidden things | 125 | 98 | 8.1 / 9.5 | 0.41 | 2007 | 7 | 89,964 | 1165 |
| City, 1,000,000 | everything, as it decides itself | 127 | 90 | 7.9 / 9.8 | 2.16 | 2007 | 7 | 89,964 | 1182 |
| Open, 100,000 | list from the CPU | 75 | 44 | 12.5 / 20.0 | 4.74 | 115 | 30,042 | 14,450,458 | 897 |
| Open, 100,000 | + levels of detail | 74 | 47 | 12.3 / 19.8 | 0.22 | 115 | 30,042 | 14,450,458 | 897 |
| Open, 100,000 | + always hidden things | 72 | 47 | 13.5 / 19.7 | 0.25 | 187 | 29,938 | 14,425,758 | 902 |
| Open, 100,000 | everything, as it decides itself | 74 | 47 | 12.6 / 19.7 | 0.23 | 115 | 30,042 | 14,450,458 | 902 |
| Dynamic, 100,000 | list from the CPU | 78 | 60 | 12.1 / 16.0 | 6.02 | 155 | 17,091 | 7,609,502 | 937 |
| Dynamic, 100,000 | everything, as it decides itself | 76 | 59 | 12.6 / 16.4 | 1.33 | 155 | 17,091 | 7,609,502 | 942 |

* **What the GPU does instead of the CPU** is worth 4 ms of the CPU at 100,000 and 31 to 34 ms at 1,000,000, where the CPU is the limit. At 100,000 the
  GPU is the limit either way, and the frame rate is the same within 3 %.
* **Levels of detail** are most of the gain for detailed things: 10,000 stones go from 18 to 10.4 ms.
* **Leaving out hidden things** gains 1.2 ms in the city of a million, nothing worth having at 100,000, and costs 0.4 to 1.2 ms where little is
  hidden. That is why it decides by itself.
* **Moving things** cost the CPU: 10,000 that fly take 1.3 ms, above the goal of 1 ms.
* **60 frames per second** hold in the median in every place with the last way, up to a million. The slowest hundredth falls below in *Rocks* from 500,000 on, *Open* and *Dynamic*.

Five million stones ran at 59 FPS (32 for the slowest hundredth), 15.6 ms in the median, 1.9 GB on the GPU; one run. The CPU needed 149 ms for its list.

Memory of the GPU for each member with all lists and bits: 812 to 974 bytes at 10,000, where lists have a smallest size, 266 to 282 at 100,000, about 207
at 1,000,000 (*Rocks*) and 300 (*City*).

Other sizes, 100,000 stones, one run:

| Output | Mode | FPS | 1% low | Frame |
|--------|------|-----|--------|-------|
| 720p | native, temporal | 156 | 106 | 6.1 / 8.3 |
| 720p | own temporal upscaling | 208 | 128 | 4.5 / 7.2 |
| 720p | MetalFX Temporal | 160 | 113 | 6.0 / 8.2 |
| 1440p | native, temporal | 55 | 46 | 17.7 / 21.1 |
| 1440p | own temporal upscaling | 83 | 61 | 11.4 / 15.4 |
| 1440p | MetalFX Temporal | 61 | 49 | 16.1 / 19.7 |
| 4K | native, temporal | 27 | 25 | 36.5 / 39.2 |
| 4K | own temporal upscaling | 45 | 36 | 21.8 / 26.2 |
| 4K | MetalFX Temporal | 32 | 27 | 31.0 / 35.9 |

Triangles cost less than one would think: with an allowed error of 0.5, 1, 2 and 4 pixels, 100,000 stones draw 14.8, 7.4, 4.5 and 3.5 million of them and take
13.4, 11.0, 10.7 and 10.5 ms. Without any stones it is 9.9 ms.

### Dense grass

Plants had their own way over the GPU before and were not moved. 107,310 trees at 1080p, native with the temporal filter, one run each:

| Tufts standing | Plants drawn | Their triangles | FPS | 1% low | Frame | Memory (MB) |
|------|------|------|------|------|------|------|
| 1,097,106 | 192,122 | 920,004 | 71 | 54 | 13.5 / 17.1 | 1060 |
| 5,481,404 | 910,681 | 2,359,836 | 43 | 34 | 23.0 / 27.4 | 1252 |

Five million tufts miss 60 FPS on this machine natively.
