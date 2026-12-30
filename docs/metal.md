# The engine on Metal

What was looked at on an Apple M4, what came of it, and what was left alone. *Measured* means timed; *by reading* means that the code
was gone through and nothing was timed. Nothing here is visible above `engine/gpu`: the renderer knows textures, buffers, passes and
pipelines, not Metal.

| Topic | How | Result |
|-------|-----|--------|
| Shaders compiled ahead | measured | Starting after a change of the shaders took 6.1 s for 46 pipelines, 5.2 of them to read text. `build_shaders.sh` makes a `.metallib` for each file, and the start takes 0.9 s. Later starts take 0.01 s, as the system keeps the rest. Without Xcode's Metal compiler the engine reads the text |
| Reading depth | measured | Motion and the depth pyramid gather four texels at once: 0.2 ms less of 12.5 at 1080p native in a forest, with the same result to the last bit |
| Skipping the shadow filter in full shadow | measured | No gain, not kept |
| Parts of the sun's shadows | measured | Of 3.15 ms at 1080p native: search 1.1, contact rays 0.7, distant blockers 0.3. All of it already depends on the quality |
| Gaps and waiting | measured | In a Metal System Trace of a forest the GPU was busy 99.95 % of the time. The longest gap was 0.17 ms. The CPU works 0.2 to 0.4 ms per frame and waits for the GPU the rest |
| Mixed precision | by reading | Not done. The temporal filter works with squares of colours, whose differences are too small for 16 bits. Other passes were not tried |
| Tiles: joining passes | by reading | Lighting cannot run inside the scene's tiles: between the two, clouds, occlusion, motion and the sun's shadows need the finished depth of the whole picture |
| Memoryless targets | by reading | None fits. Every depth and colour target is read by a later pass |
| Load and store | by reading | Passes that cover the whole picture do not load it. Everything stored is read later |
| Reuse of memory (heaps, aliasing) | by reading | Not done. Targets of effects that are off do not exist at all. Most memory is ground: 400 MB of tiles, which live from frame to frame and cannot share |
| Shared memory of CPU and GPU | by reading | Constants and lists are written straight into shared buffers, three frames in turn; nothing is copied to the GPU a second time |
| Indirect command buffers, argument buffers | by reading | Not done. The CPU records plants, terrain and shadows in under 0.1 ms, and a whole frame with 2,000 indirect draws in 0.4 ms |
| Sizes of thread groups, SIMD-group functions | not tried | 8 x 8 everywhere |
| Variants of shaders | by reading | Made when shaders are built, so what is off costs nothing. Function constants would do the same later |
| Second queue for choosing what to draw | measured | It runs beside the last frame, so vertices of the next one start earlier: 2.5 of 13.5 ms with 100,000 stones, 1.1 of 10.6 with a million tufts of grass. Nothing tracks hazards between queues; the rules are at `gpu.begin_early` |
| Synchronization | by reading | Metal tracks hazards; in the trace above it cost no visible time |

## Checked with Metal's own tools

* **API validation** and **shader validation**: seven runs each, over rain, snow, storm with lightning, dense fog, night and no weather; every way to
  scale up; all effects at once; mirrors, probes, moving things, a forest, all panels; Low, High and Ultra. No error. A shader that was
  broken on purpose was reported, so the check works. The API layer also hints at settings that are made twice; they were left alone.
* **Frame capture**: `MTL_CAPTURE_ENABLED=1 ./build/oxygen --bench=1 --capture=build/frame.gputrace` writes a frame for Xcode. That it is written was
  checked; the frame was not gone through in Xcode.
* **Memory**: a test makes a renderer with all effects, changes it on the way and ends it, twice; not one texture or buffer is left.
* **Bandwidth** was not measured. The trace has no such counters without a setup in Xcode.

Measure with these layers off: they make everything many times slower.
