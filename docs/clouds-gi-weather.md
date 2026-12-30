# Clouds, indirect light and weather

The three systems that build on [outdoor-lighting.md](outdoor-lighting.md): what was found, what was
chosen and why, how it works, and what each part costs.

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

**Marching** happens in a picture of half the size; Low and Medium take one pixel in four of that per
frame. Earlier frames smooth it, moved along with the wind. Steps grow with distance and
through empty air.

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

## Fog, rain, snow and lightning

**Fog** has a volume of its own that reaches 24 km, with slices from 1 m on. The air volume of the
atmosphere is too coarse near the camera for rays between trees, and its tables must not contain
weather. Mist, dust and the veil of rain are lit by the sun through shadow maps and clouds, by the
sky and by the probes. Mist collects where the ground lies lower than the land around it, and
under trees. It is put in front of air, clouds and scene once, so nothing counts twice.

**Rain and snow** near the camera are drops without memory: a number and the distance all of them
have fallen give the place. They are drawn in the last pass, after the temporal filter, so they stay
sharp and leave no trails. The ground maps keep them from falling through the ground, and forests hold part
of the rain back. Splashes find their place in the depth of the picture.

**Surfaces** get wet, muddy and white in the lighting pass, so whatever is drawn takes part. Puddles stand
on flat ground and show rings while it rains. Smooth surfaces mirror what is in the picture, else the
ground maps, else the sky; rough ones use the probes.

**Lightning** strikes where and when the storm says; the same moment shows the same strike. The flash
lights clouds, fog, rain and ground by itself. Shadow maps and probes take no note of it, so
it causes no extra work. `render.thunder` returns what is heard in a frame, after the time sound
takes; `render.strike_lightning` makes one strike.

**Wind** is one field: it moves clouds, mist, rain, snow and plants. In space, time and strength it
is that of the weather; gusts run over the land.

## Who owns what

| Part                              | Written by           | How often                                    | Read by                                   |
|-----------------------------------|----------------------|----------------------------------------------|-------------------------------------------|
| Weather grid, 64 x 64             | `weather_update`, CPU | one row per frame; all at once after a jump | the weather map, lightning                |
| Weather map, 256 x 256 x 4 layers | `weather_update`, GPU | every frame                                 | clouds, fog, rain, surfaces, ground light |
| Light in the clouds, 3 volumes    | `clouds_light`       | a sixteenth per frame, more when the sun or the clouds move fast | clouds, sun shadows, air, fog, ground light |
| Ground maps, 5 levels             | `indirect_update`    | one when the camera has moved on             | probes, fog, rain, mirrors                |
| Light of the ground maps          | `indirect_update`    | one level per frame                          | probes, mirrors                           |
| Probes, 4 grids                   | `indirect_update`    | one grid per frame                           | lighting, fog, ground light               |
| Fog volume                        | `fog_update`         | every frame, while there is any              | lighting, lightning                       |

All of a frame reads the same constants, made once in `weather_update`.

## Quality

The presets differ in sizes and counts only. `Custom` opens each of them in the F5 panel, or takes them
from a file with `--custom=`. `--budget=8` keeps the GPU below 8 ms if it can: it lowers steps in clouds, rays of
probes and drops of rain in four stages, down quickly and up slowly, with a gap in between so that it does
not swing. **It can only save about 1 ms**, because most of a frame is terrain and models. To
save more, lower `--scale`.

## Measured

M1 Pro, 200 frames each, one run each, while other programs were running, so single worst frames may be
theirs. The canyon of the demo world at 10:00, High, 2560 x 1440 at 67%; milliseconds of the GPU.

| Scene                    | Median | 95%  | Worst | Clouds | Light in clouds, 95% | Indirect | Fog |
|--------------------------|--------|------|-------|--------|----------------------|----------|-----|
| No weather, no indirect  | 6.2    | 7.3  | 8.5   |        |                      |          |     |
| Broken clouds            | 10.1   | 11.3 | 12.9  | 1.2    | 0.4                  | 0.9      |     |
| Thunderstorm             | 10.7   | 11.8 | 14.3  | 0.9    | 0.3                  | 1.1      | 0.8 |
| Heavy rain               | 9.4    | 10.7 | 13.3  | 0.8    | 0.2                  | 1.2      | 0.9 |
| Snow                     | 9.5    | 10.4 | 13.8  | 0.9    | 0.2                  | 1.2      | 0.9 |
| Mist at 7:30             | 9.2    | 10.4 | 11.0  | 0.8    | 0.2                  | 1.0      | 1.4 |
| Flying at 60 m/s         | 10.9   | 12.8 | 15.0  | 1.1    | 0.5                  | 1.0      |     |
| Flying at 600 m/s        | 11.6   | 14.4 | 17.3  | 1.7    | 0.4                  | 1.3      |     |
| Time at 600 x            | 11.6   | 13.9 | 17.2  | 1.0    | 2.7                  | 0.7      |     |
| Forest                   | 10.7   | 11.8 | 14.0  | 0.6    | 0.7                  | 1.1      |     |

| Quality, broken clouds | Median | 95%  | Worst | GPU memory |
|------------------------|--------|------|-------|------------|
| Low                    | 8.0    | 8.9  | 9.8   | 960 MB     |
| Medium                 | 8.3    | 9.0  | 11.8  | 997 MB     |
| High                   | 9.7    | 10.6 | 12.5  | 1067 MB    |
| Ultra                  | 11.7   | 13.6 | 15.1  | 1118 MB    |
| Cinematic              | 16.6   | 18.6 | 20.7  | 1610 MB    |
| High at 1920 x 1080    | 7.0    | 7.8  | 8.8   | 1008 MB    |
| Low at 1920 x 1080     | 5.6    | 6.3  | 8.4   | 902 MB     |

Rain and snow add 0.4 ms to the last pass. Reading the probes and the weather adds 0.6 to 0.9 ms to
lighting. The CPU spends 0.1 ms on the weather. Passes overlap on this GPU, so they do not add up to the frame.

## Limits

- Ground maps cannot hold rooms: there is no indoor light, and no roof keeps rain out. Buildings
  need both.
- Nothing in the engine glows yet, so indirect light knows the sun, the sky and the ground only.
- Shadow maps keep the nearest thing towards the sun. In the soft edge of a mountain's shadow, trees
  lose theirs for about two minutes while the sun goes behind the ridge.
- Plants sway, but their shadows stand still, and their motion is not known to the temporal filter.
- Trees are not part of the ground maps except as a dark, rough cover.
- Puddles are the only water. Nights are black apart from lightning.
- Thunder is reported, not played: there is no sound.
