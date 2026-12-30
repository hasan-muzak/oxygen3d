# Many stiff things

`render.Crowd` holds things that do not bend: stones, houses, crates, machines. Their places stay on the GPU, which finds out in every
frame what is seen, how fine it has to be, and what to draw. Things with bones or changing shapes belong into `render.Things`.

    c := render.make_crowd()
    stone := render.add_crowd_shape(&c, levels)          // the finest first, with their errors in metres
    m := render.add_member(&c, {shape = stone, place = p, turn = q, stretch = 1, color = 0.4, roughness = 0.9})
    settings.crowd = &c
    render.move_member(&c, m, place, turn, stretch)      // jumped = true when it did not move there
    render.remove_member(&c, m)                          // m is never mistaken for another one later

Members that move often should have the flag `Moves`; otherwise every step draws the kept shadow maps again.

## A frame

1. **Changes** (`crowd_update`). What was added, moved or removed goes to the GPU, at most 40,000 members per frame; the rest waits.
2. **Choice** (`crowd_select.slang`) for the picture. Chunks of 64 beside the picture go first. A group of threads takes a chunk, finds
   its members in view, their levels, and writes them with one addition. Then the lists are sorted by level and the draws written.
3. Shadow maps, mirrors and probes choose for themselves, with flat levels and larger errors.
4. **Scene**. With hidden things left out, only those that were seen some frames ago are drawn.
5. **Farthest depth** of 2 x 2 pixels, again and again (`farthest.slang`), then a second choice: everybody is asked again, whoever is not
   hidden is remembered, and those that were not drawn yet are drawn into the same picture. Then light, as for everything else.

Any doubt means *visible*: what reaches the camera, or needs more levels than there are. Numbers for the panel are read four frames
later, so nothing waits.

## What waits for what

| Who | Reads | Writes | Order |
|-----|-------|--------|-------|
| Changes | uploads | places, colours, chunks | On the second queue, after `gpu.mark_drawn` of the last frame |
| Choice | places, chunks, bits of who was seen three frames ago | lists and draws that no frame in flight uses | On the second queue, after the changes. The frame waits for it |
| Scene, shadows, mirrors | places, lists, draws | depth and colours | |
| Second choice | farthest depth, the same bits | new bits, its own lists | In the frame, before `gpu.mark_drawn` |

Metal watches this within a queue, and nobody does between the two, hence the sets of buffers. The first frames after the buffers have
grown do everything on the main queue.

**Why a second queue.** The GPU works on vertices, pixels and compute passes at the same time. While the light of one frame is computed, the
vertices of the next can be drawn, but not if they wait for a choice that stands in line behind that light. With 100,000 stones this was
2.5 of 13.5 ms.

## Memory

A member that stands still or moves takes 96 bytes on the GPU and 113 on the CPU, plus what is empty in its chunk. With all lists,
bits and shapes, measured: see the results. Lists grow with what is in view, not with what exists.

## Limits

* 512 levels of all shapes together, eight for each shape, 4095 shapes, 65,535 groups.
* Colour, roughness and metal, no pictures yet.
* The error of a level counts from the nearest point of its ball, so long shapes get finer than they need.
* The error is about the shape, not about light and shadow on it: small relief on a wall goes sooner than an eye would like. Give such levels a larger error.
* In a place where everything is seen and cheap, asking what is hidden only costs; *Auto* finds that out within 128 frames.

## Where the ideas come from

Drawing first what was seen last and asking the depth for the rest: Haar and Aaltonen, *GPU-Driven Rendering Pipelines*, SIGGRAPH 2015;
also [in VTK](https://docs.vtk.org/en/latest/release_details/9.4/webgpu-occlusion-culler.html). Joining points in cubes: Rossignac and Borrel, 1993.
Indirect draws before command buffers: Apple, [WWDC 2023](https://developer.apple.com/videos/play/wwdc2023/10125/). Work on two queues:
Apple, [Synchronizing events within a single device](https://developer.apple.com/documentation/metal/synchronizing-events-within-a-single-device).
No code was taken from any of them.
