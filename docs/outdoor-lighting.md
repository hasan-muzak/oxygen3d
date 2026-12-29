# Sun, sky and outdoor light

How the outdoor lighting works, why it was built this way, and what it may cost.

## Where the engine stood

| Found                                             | Consequence                                              |
|---------------------------------------------------|----------------------------------------------------------|
| Forward pass that writes plain colour, no light   | Replaced by a small G-buffer and one lighting pass       |
| Constant exposure                                 | Light is in real units; exposure is measured on the GPU  |
| 64-bit planet-centred world, `z` = north pole     | Sun direction comes from the date and time, planet-fixed |
| Reversed infinite Z, camera at the origin         | Shadow and air lookups are camera-relative as well       |
| Terrain tiles hold normals; models hold normal, occlusion and roughness | Used by the G-buffer               |
| GPU-driven models with per-view culling           | The same culling serves every shadow view                |
| Nothing on screen moves by itself (no wind yet)   | Shadow maps can be kept between frames                   |

## Choices

**Atmosphere: Hillaire 2020** over Bruneton 2017 and per-pixel marching. Bruneton's
4D table must be rebuilt when any parameter changes and shows seams at the horizon;
marching every pixel costs milliseconds. Hillaire needs four small tables, all
parameters can change live, and it works from the ground to orbit. Above
60 km the tables stop paying off and pixels are marched directly. The glow around the sun
is too sharp for a table, so the sky table holds light divided by the phase function, which is
multiplied back for each pixel.

**Colours of the air.** Papers list scattering at 680, 550 and 440 nm. Used as screen red, green
and blue these turn dusk purple, because ozone absorbs most near 610 nm, where screen red is. The
defaults were fitted to a path tracer with 31 wavelengths instead.

**Units.** Tables hold scattering for a sun of 1 lux, so they do not depend on the
sun's strength. Everything on screen is luminance in cd/m² times the exposure.

**Light: deferred.** Leaves hide each other many times over. With a G-buffer of 8 bytes
the shadow filter, contact shadows and light run once per pixel, and debug views need no
extra material shaders. Transparent things will be drawn afterwards with the same
functions (`lighting_common.slang`, `aerial.slang`).

**Shadows: cached clipmap** over fitted cascades and virtual shadow maps. Every
cascade is a square around the camera in the sun's plane, not a fit to the view, so
turning the camera changes nothing and a cascade stays valid until the camera has moved
an eighth of its width. Virtual shadow maps would add a page table, page marking and
per-page culling to gain sharpness that the sun's penumbra mostly removes again.

**Penumbra: PCSS** with the sun's real angular size. Blockers a long way off, such as
mountains, are filtered in a coarse cascade; near ones in a fine one.

**Box depth.** Under a low sun the ground in a wide map reaches far along the light, so boxes grow
deeper with the width of the map. What lies outside a box counts as not covered.

**Reflection:** GGX and Lambert. The body gets only what the surface has not mirrored, and
light that bounces between facets is added back, so a white surface returns 0.65 to 1.05 of
what it gets at every roughness and angle. `surfaces_make_no_light` measures that.

**Sky light:** nine spherical-harmonic coefficients for diffuse and a small octahedral
map per roughness for reflections, both taken from the atmosphere itself.

## Frame

| Pass              | Reads                               | Writes                 | When                      |
|-------------------|-------------------------------------|------------------------|---------------------------|
| atmosphere tables | parameters                          | transmittance, multiple scattering, irradiance | parameters changed |
| sky view          | tables                              | sky view               | sun or altitude changed   |
| sky light         | tables                              | sky map, harmonics     | the same, spread over frames |
| shadow maps       | terrain, models                     | cascades               | a cascade is out of date  |
| scene             | terrain, models                     | G-buffer, depth        | every frame               |
| air               | tables, cascades                    | aerial perspective     | every frame               |
| sun shadows       | depth, G-buffer, cascades           | sun visibility         | every frame               |
| lighting          | all of the above                    | scene (HDR, exposed)   | every frame               |
| exposure          | scene                               | exposure for the next frame | every frame          |
| motion, resolve   | scene, depth                        | anti-aliased image     | every frame               |
| glare, post       | image                               | display                | every frame               |

Metal runs compute passes beside vertex work of the same queue by itself, so there is no
second queue.

## Modules

| Module                         | Responsibility                                        |
|--------------------------------|-------------------------------------------------------|
| `environment/solar.odin`       | Sun position and distance from date, time and place   |
| `environment/environment.odin` | Parameters, defaults, checks, files, clock            |
| `render/atmosphere.odin`       | Atmosphere tables and when they are out of date       |
| `render/skylight.odin`         | Diffuse and specular light of the sky                 |
| `render/shadows.odin`          | Cascades, their cache and the shadow filter           |
| `render/lighting.odin`         | G-buffer, lighting pass, debug views                  |
| `render/exposure.odin`         | Metering and adaptation                               |
| `render/glare.odin`            | Scattering of bright light in the lens                |
| `render/quality.odin`          | Presets                                               |

`environment` knows nothing about the GPU and nothing in it knows the renderer.

## Cost

M1 Pro, 2560 x 1440 at 67%, `worlds/kita`, 10:00, 70 m above a forest valley
(`--place=0.4192,0.5325 --altitude=70 --pitch=-6`). GPU milliseconds per frame.

| Preset    | Still, median | Flying at 30 m/s, median | 95%  | Memory, all of the engine |
|-----------|---------------|--------------------------|------|---------------------------|
| no light  | 4.3           |                          |      | 896 MB                    |
| Low       | 6.3           | 6.4                      | 7.8  | 929 MB                    |
| Medium    | 6.4           | 6.9                      | 8.7  | 957 MB                    |
| High      | 6.9           | 7.5                      | 9.4  | 1012 MB                   |
| Ultra     | 7.6           | 7.7                      | 9.6  | 1034 MB                   |
| Cinematic | 10.0          | 12.7                     | 17.2 | 1403 MB                   |

"No light" and High are medians of five runs each, taken in turns; the others are single runs,
which vary by about 0.5 ms. So all of the outdoor light costs about 2.6 ms on High, 1.5 ms of
it for shadows. Sky alone, without terrain, takes 3.0 ms per frame including anti-aliasing.

| Pass, High                   | Budget                | Measured, median          |
|------------------------------|-----------------------|---------------------------|
| atmosphere tables            | 5 ms, once            | 5 ms, once                |
| sky view + sky light         | 0.6 ms while changing | 0.2 ms at 600 x speed     |
| shadow maps                  | 0 still, 3 ms moving  | 0 still, 0.3 ms flying (95%: 2.0), 1.7 ms at 600 x speed (95%: 5.6) |
| air                          | 2.5 ms                | 0.2 to 1.9 ms             |
| sun shadows                  | 2 ms                  | 1.4 to 1.8 ms             |
| lighting                     | 1.2 ms                | 0.6 ms                    |
| exposure                     | 0.2 ms                | 0.1 ms                    |
| glare                        | 0.5 ms                | 0.3 ms                    |
| Memory: shadow maps          | 101 MB                | 101 MB                    |

The time of "air" depends on what runs beside it. The GPU does it together with the vertices of the
scene, and its clock runs on while it waits; alone it takes 0.3 ms.

## What is checked

- `sky_agrees_with_brute_force`: light of the sky on the ground against a path tracer
  without tables, for the sun from 90 to -4 degrees. They agree within 6 percent.
- `all_presets_agree`: brightness at noon, morning, dusk and night, the same in all presets to a
  third of a stop; no preset leaks memory, not even when switched while running.
- `shadow_maps_move_in_whole_texels` and `shadow_maps_reach_the_ground`.
- `environment_test.odin`: position of the sun within 0.02 degrees of NREL's reference.

## Limits

- Nights are black. Without a moon, stars and airglow there is nothing to see by.
- Ground and hills send no light to each other; only the ground under the air does, as an average.
- When time runs hundreds of times faster than real, wide shadow maps lag some frames behind the sun.
- Where sunlight only grazes a slope, small specks of false shadow remain in `Sun_Visible`. There is
  hardly any light in them to miss.

## Where later features attach

- **Clouds, fog volumes:** the air pass writes light and transmittance per froxel; a medium
  is added in `medium_at`, clouds are composited between the sky and the air in the lighting pass.
- **Cloud shadows:** one more factor in the sun visibility texture.
- **Moon, stars:** a second light uses the same tables with its own direction; stars belong in `sky_radiance`.
- **Global illumination, ray tracing:** replace the ambient term or the sun visibility texture; nothing else reads them.
- **Water, glass:** draw after lighting, using `lighting_common.slang` and `aerial.slang`.
