# Clouds, indirect light and weather

Design of the three systems that build on [outdoor-lighting.md](outdoor-lighting.md): what was
found, what was chosen and why, and what each part may cost.

## What the engine offers, and what it lacks

| Found                                                  | Consequence                                              |
|--------------------------------------------------------|----------------------------------------------------------|
| M1 Pro has no hardware for tracing rays                | Rays for indirect light are marched in software          |
| The world is ground with models on it; no buildings    | A height map seen from above can stand for the world     |
| 64-bit planet-centred positions, camera-relative GPU   | Noise in planet coordinates has no seams; there is no origin to rebase |
| Sky light is measured from a picture of the sky        | Clouds drawn into that picture light everything          |
| Tables hold light for a sun of 1 lux                   | Clouds do the same, so exposure and dusk just work       |
| Shadow maps are kept because nothing moves             | Swaying plants must stay subtle or shadows would lie     |
| Motion comes from depth alone                          | Things that move by themselves need to write their own   |
| Passes are listed by hand, no render graph             | Kept: order is fixed, and there are few passes           |
| No water, no buildings, no lamps, no sound             | Hooks only: ripples, roofs, emissive light, thunder      |

## Clouds

**Density** comes from two tiling 3D textures made once on the GPU: a Perlin-Worley shape and a finer
one that eats at the edges. A coarse field of the weather says how much cloud there is, of
which kind, and how high it grows. Noise is looked up in planet coordinates shifted by the wind.

**Marching** happens for a quarter of the pixels of a half-size picture per frame; the rest comes from
the frames before. Steps grow with distance and through empty air.

**Light on clouds.** Marching towards the sun from every sample is what makes clouds expensive.
Instead, two volumes around the camera hold how much cloud lies towards the sun and towards the
sky. They are renewed a little per frame and drift with the wind, so they stay right in between.
The same volumes give the shadows of clouds on the ground, in the air and in the indirect light,
so all of them agree.

| Considered                        | Why not                                                     |
|-----------------------------------|-------------------------------------------------------------|
| March to the sun at every sample  | Five to eight times the density lookups                     |
| Separate shadow map for clouds    | A second truth beside the light inside the clouds           |
| Stored voxel clouds               | Hundreds of MB, or a small sky                              |
| Simulated fluids                  | Far beyond the budget                                       |

## Indirect light

| Considered            | GPU time | Memory | Leaks | Large worlds | Verdict here                           |
|-----------------------|----------|--------|-------|--------------|----------------------------------------|
| Probes, hardware rays | low      | medium | some  | yes          | No hardware for it on the target       |
| Probes, marched rays  | low      | low    | some  | yes          | **Chosen**: rays march the height map  |
| Radiance cascades     | high in 3D | high | few   | hard         | Memory grows too fast in 3D            |
| Screen space only     | medium   | low    | none  | yes          | Forgets everything out of view         |
| Sparse voxels         | high     | high   | many  | hard         | Rebuilding while streaming             |
| Distance fields       | medium   | high   | some  | yes          | Needs a field per model, which none has |

The ground around the camera is kept as nested square maps seen from above: height, colour, normal
and forest. Each texel also stores the light it sends out. Rays from the probes march the height maps and
read that light; the light of the maps contains the probes of the frame before, so bounces add up.
Probes follow the ground in a few layers, which wastes none underground.

A probe stores only how its surroundings differ from the open sky. The light of the sky itself stays exact
and changes at once, nothing is counted twice, and where probes end the difference fades to zero.

**Limit:** a height map cannot hold a room. When the engine gets buildings, they need a second
representation for rays; the probes and everything that reads them can stay.

## Weather

**The weather is a function** of place, time and seed: `weather_at(place, time)`. Nothing is
simulated step by step, so it is the same on every machine, has no edges, needs nothing saved, and
survives jumps in time and place. Pressure, moisture and instability are moving noise on the
sphere, shaped by latitude, season, time of day and height. Clouds, rain, fog and storms follow from them.
Wetness and snow on the ground are sums over the past hours of the same function.

A grid around the camera is filled from it a few rows per frame and goes to the GPU, where everything
reads it. Weather can also be set by hand; it then changes over gradually.

## Budgets

High, M1 Pro, 2560 x 1440 at 67% (1715 x 965 rendered, about 1080p's 80%).

| Part                                     | GPU budget |
|------------------------------------------|------------|
| Clouds: marching, history, light volumes | 2.0 ms     |
| Shadows of clouds                        | 0.3 ms     |
| Indirect light                           | 2.0 ms     |
| Fog in the air volume                    | 0.8 ms     |
| Rain or snow                             | 0.4 ms     |
| Weather field, wetness, snow             | 0.3 ms     |
