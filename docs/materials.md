# Materials

A material is a graph of nodes in a file. The engine turns it into Slang, that into Metal, and draws things and members of a crowd with
it. Everything here lives in `engine/material` (which knows nothing about the GPU), `engine/render/materials.odin` (which does),
`engine/overlay/materials.odin` (the editor) and `shaders/material_*.slang`. What is done, tested and measured is in
[MATERIAL_SYSTEM_STATUS.md](../MATERIAL_SYSTEM_STATUS.md).

    ./build/oxygen --scene=Gallery          # a ball of every material; also Cliff, Vegetation, Wet, Decals and Stress
    ./build/oxygen --scene=Gallery --only=marble,leather
    ./build/oxygen --scene=Gallery --show-materials     # with the editor, F8

## What was there before, and what it decided

The engine lights a picture after all surfaces are drawn. Between the two lies a small G-buffer: colour and occlusion (RGBA8), normal,
roughness and two bits for what kind of surface it is (RGB10A2). Ground, plants, things and crowds all write it, mirrors and probes read a
smaller version of it, and weather wets and snows on whatever it finds in it. Bindings are plain slots; there is no table of all textures.

So a material here is code that fills this G-buffer. It replaces the fragment stage of things and crowds, and nothing after it has to know
about it. What does not fit goes a way of its own:

| What | Way |
|---|---|
| Colour, metal, roughness, normal, occlusion, leaves, holes, bending | the G-buffer that was there |
| Varnish, brushed metal, cloth, skin and wax, light of its own, other specular | drawn last, with two more targets that exist only while such a thing is seen; a second version of the lighting reads them |
| Glass | after the light, far to near, over a copy of the picture |
| Decals | boxes drawn over the finished G-buffer, before the light |

Terrain and plants keep their own shaders. They do not use graphs yet.

## From a file to the GPU

    file -> graph -> values -> Slang -> slangc -> Metal -> pipeline
            graph.odin  ir.odin  slang.odin  compile.odin   gpu

* **Graph**: nodes with typed pins, read from JSON. Mistakes name the node and the pin.
* **Values**: the graph as a list of typed operations. The same operation on the same inputs exists once, constants are worked out, and
  what no output needs is gone. Types are Number, Vec2 to Vec4, Bool, Bump, Look and Surface. A *Bump* is the gradient of the surface, not
  a normal, because gradients can be added and mixed. A *Look* is up to three places in a picture with weights; hexagons, boxes, scattered
  cells and parallax all make one, so every way to look works with every picture.
* **Slang**: up to three functions, for where points move, for holes, and for the surface. Shadows of a solid material that does not bend use
  the plain shader; a pass for holes only has what the holes need.
* **slangc** runs as a program of its own on worker threads, and Metal finishes the pipeline there as well. The frame never waits.

A shader is stored in `build/materials` under a hash of its text, all files it includes, the options and the version of slangc. So a change
in a shared file reaches those that include it and nobody else, and the second start compiles nothing.

While a new version is being made, the last one that worked is drawn. A mistake in a graph, a function or a shared file leaves it on the
screen and is told in the editor, at its node where that is known.

### What makes a new shader, and what does not

| Change | New shader |
|---|---|
| A parameter, for a master or an instance | no: numbers in a buffer |
| Where a node lies, its frame, its name (unless it names a parameter) | no: the text stays the same |
| A picture | no: a layer in an array |
| A wire, a setting, a number typed into a pin | yes |
| A static switch | one for each setting in use |
| A shared function or library file | only for materials that use it |

### Variants

One material can need these, and only those that something asks for are made:
two levels (*near*, and *far* for what covers under 6 % of the picture's height) times the ways to draw it: solid, moving, seen in mirrors,
shadow, preview, and the same for crowds, there also fading. There is no variant for quality unless the graph has a *Quality_Switch*. All
instances with the same static switches share one shader.

## Numbers and pictures on the GPU

Parameters of all materials lie in one buffer of 16384 registers of four numbers. A material owns a run of them, packed so that no vector
crosses a register; the first 16 belong to `shared.json`. There is a copy for each frame on its way, and only what changed is written. A body
says where its registers begin. A member of a crowd says which material it has, and a table at the end of the buffer says where that begins,
because registers move when shaders are swapped and nobody wants to touch a million members then.

Pictures lie in memory in pages, as far as they are seen; see [textures.md](textures.md). Colours are kept as their square roots. A folder with
`color`, `normal`, `arm` and `height` is read with two reads per place, and grey stands for what is missing. `Picture` and `Pictures` with a
*Name* are parameters: every instance can have files of its own. Three nodes are about pages and the world:

| Node | Use |
|---|---|
| `Coarser_Look` | reads so many mips coarser, for what need not be sharp; that saves pages |
| `Picture_State` | how much coarser than it should be a picture is right now, and whether it is there at all, to fade something in |
| `World_UV` | places by where something stands in the world, so that pictures go on from body to body |

## Shading models

| Model | Formula |
|---|---|
| Standard, Leaf | those of the engine: GGX with what bounces inside, light through leaves |
| Clear_Coat | a layer with its own roughness and the normal of the mesh; what is below loses what the layer mirrors, both ways |
| Anisotropic | GGX with two widths (Burley 2012; masking of Heitz 2014) |
| Cloth | the sheen of Estevez and Kulla 2017, scaled so that it never gives back more than it got |
| Subsurface | light that reaches around the edge of the shadow and through thin parts. It is not blurred across the surface |
| Unlit | only its own light |
| Glass | bends twice as if it were a ball, takes the colour out by thickness (Beer and Lambert), and gets rough |

Metal is one bit in the G-buffer. Values between take one or the other by chance, which the filter over time averages.

Limits of glass: it sees the picture without other glass, only what is inside the picture (beyond its edge, the sky), it throws no
shadow, and is missing in mirrors and in crowds.

## Decals

A material with the model *Decal* has no surface of its own. `Things.decals` holds boxes that wear it, and whatever lies in one gets its
colour, roughness, normal, occlusion and metal, as far as its opacity says: ground, plants, things and crowds. Wet, snow, shadows and every
model of light then work on the result.

    append(&things.decals, render.make_decal(place, render.decal_turn(normal, up), {2, 1, 0.5}, number))

The pass reads the G-buffer at its own pixel while it writes it, so decals lie over each other in their `order`. Metal does this with the
memory of its tiles, Vulkan would with input attachments; DX12 has no such thing and would need a copy. Not there: light of their own,
decals in mirrors and on glass, and decals that leave out some things or follow a moving one by themselves (move them along).

## What it costs

    ./build/oxygen --scene=Cliff --size=1080p --scale=1 --weather=Broken --time=10 --bench=100          # with --bare: plain colours

Apple M4, native size with the temporal filter, High, still camera, 100 frames for each run (*Wet* in heavy rain). *Bare* is the same scene in plain
colours and without decals. Every pair was measured twice; the table has the mean of both medians, which were at most 5 % apart. The scenes are synthetic.

| Scene | Size | GPU ms | Bare | Materials | CPU ms, with / bare | Memory MB, with / bare |
|---|---|---|---|---|---|---|
| Gallery | 1080p | 12.0 | 9.3 | +2.6 | 0.21 / 0.17 | 1006 / 949 |
| Gallery | 1440p | 19.8 | 15.4 | +4.4 | 0.22 / 0.18 | 1168 / 1068 |
| Gallery | 4K | 41.7 | 32.5 | +9.2 | 0.23 / 0.18 | 1625 / 1400 |
| Cliff | 1080p | 12.6 | 9.9 | +2.6 | 0.19 / 0.18 | 949 / 949 |
| Cliff | 1440p | 20.6 | 16.5 | +4.1 | 0.19 / 0.18 | 1068 / 1068 |
| Cliff | 4K | 44.1 | 35.2 | +8.9 | 0.19 / 0.18 | 1400 / 1400 |
| Vegetation | 1080p | 10.7 | 9.7 | +1.0 | 0.33 / 0.29 | 949 / 949 |
| Vegetation | 1440p | 17.5 | 15.8 | +1.7 | 0.33 / 0.28 | 1068 / 1068 |
| Vegetation | 4K | 36.6 | 32.9 | +3.6 | 0.34 / 0.29 | 1400 / 1400 |
| Wet | 1080p | 10.4 | 8.7 | +1.7 | 0.19 / 0.18 | 983 / 949 |
| Wet | 1440p | 16.8 | 13.9 | +2.9 | 0.19 / 0.18 | 1127 / 1068 |
| Wet | 4K | 34.8 | 28.3 | +6.5 | 0.20 / 0.19 | 1535 / 1400 |
| Decals | 1080p | 9.6 | 9.1 | +0.5 | 0.18 / 0.18 | 949 / 949 |
| Decals | 1440p | 16.1 | 14.9 | +1.2 | 0.18 / 0.18 | 1068 / 1068 |
| Decals | 4K | 34.3 | 31.5 | +2.8 | 0.19 / 0.18 | 1400 / 1400 |
| Stress | 1080p | 16.1 | 9.4 | +6.7 | 1.04 / 0.51 | 1006 / 949 |
| Stress | 1440p | 25.0 | 14.6 | +10.4 | 1.03 / 0.51 | 1168 / 1068 |
| Stress | 4K | 50.5 | 29.2 | +21.3 | 1.05 / 0.52 | 1625 / 1400 |

* Only whole frames can be compared: passes overlap on this GPU, so their times do not add up.
* *Bare* draws glass as something solid, so its difference in *Gallery* and *Stress* is not only the price of shaders.
* One special surface anywhere in the picture makes the light for the whole picture dearer: in *Gallery*, that pass takes 2.6 ms instead of 1.5
  at 1080p, and 10.2 instead of 6.1 at 4K. Lighting only the tiles that have some would be the first thing to improve. The two targets take 34 MB at 1080p, 135 MB at 4K.
* 60 frames per second (16.7 ms) at native size: all scenes at 1080p. At 1440p only *Decals*, with *Wet* just missing it, while all are fast enough
  bare. At 4K none is, with or without materials. The engine normally draws at 67 % and scales up, which was not measured here.
* Large terrain is not in the table, because the ground does not use materials.

## Files

`assets/materials/<name>.json` is a master or an instance, `functions/<name>.json` a graph to use inside others, `shared.json` numbers for all.

    {"version": 1, "parent": "rocky_cliff", "parameters": {"Size": 2}, "switches": {"Mossy": true}}

Both kinds are read again when they change while the program runs. To add a kind of node, add one entry to `DEFS` in
`engine/material/nodes.odin`; the editor finds it by itself, and `every_node_compiles` tests it.

In code:

    render.open_materials(&materials, "assets/materials")
    settings.materials = &materials
    body.material, problem = render.use_material(&materials, "marble")
    material.change_parameter(&materials.set, body.material - 1, "Roughness", {0.2, 0, 0, 0})

For a crowd, set `Member_Desc.material`. The first member with a material decides the shader of its shape; others may have any
instance of the same graph with the same switches.

## The 25 materials, and two for decals

They are made for tests and as a start, from noise and patterns. None is a scan of the real thing. Nine of them (dry soil, wet mud, grass,
sandy beach, wet sand, rocky cliff, mossy rock, weathered stone, snowy rock) also use the CC0 pictures that `assets/ground/fetch.py` fetches; without those they are grey.

## The editor (F8)

Pull a wire from an output to an input; pull its end off to take it away. Shift adds to what is chosen, or pulls a frame around nodes. The
wheel zooms, pulling the empty canvas moves it, Home shows all of it. Delete, Cmd+D for a twin, Cmd+Z and Shift+Cmd+Z. *Save* writes the
material and its master. A node can show its own picture. On the right: numbers, what the graph became, every shader with the time it
took, where the numbers lie, and the Slang, with the lines of the chosen node in yellow.

*Picture reads* are counted in the code. *Work* is a guess from it, not a measurement. The GPU only measures whole passes, so there is no
time for a single material.

Functions can be used but not opened in the editor; change their files.
