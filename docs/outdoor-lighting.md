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
60 km the tables stop paying off and pixels are marched directly.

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

## Budgets

M1 Pro, 2560 x 1440 at 67%, preset High.

| Pass                         | GPU budget            |
|------------------------------|-----------------------|
| atmosphere tables            | 5 ms, once            |
| sky view + sky light         | 0.5 ms while changing |
| shadow maps                  | 0 still, 3 ms moving  |
| air                          | 0.4 ms                |
| sun shadows                  | 1.5 ms                |
| lighting                     | 1.2 ms                |
| exposure                     | 0.2 ms                |
| glare                        | 0.5 ms                |
| Memory: shadow maps          | 101 MB                |
| Memory: everything else here | 40 MB                 |

## Where later features attach

- **Clouds, fog volumes:** the air pass writes light and transmittance per froxel; a medium
  is added in `medium_at`, clouds are composited between the sky and the air in the lighting pass.
- **Cloud shadows:** one more factor in the sun visibility texture.
- **Moon, stars:** a second light uses the same tables with its own direction; stars belong in `sky_radiance`.
- **Global illumination, ray tracing:** replace the ambient term or the sun visibility texture; nothing else reads them.
- **Water, glass:** draw after lighting, using `lighting_common.slang` and `aerial.slang`.
