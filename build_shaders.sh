#!/bin/sh
# Compiles every entry-point shader in shaders/ to Metal source in build/shaders/.
set -eu
cd "$(dirname "$0")"
mkdir -p build/shaders
pids=""
# compile <source> <output> [defines]
compile() {
	src=$1; out=$2; shift 2
	tools/slang/bin/slangc "shaders/$src.slang" -target metal -matrix-layout-column-major -O2 "$@" \
		-o "build/shaders/$out.metal" &
	pids="$pids $!"
}
for ground in "" "_maps -DMAPS=1" "_flat -DFLAT=1"; do for layers in "" "_layers -DLAYERS=1"; do
	name=terrain_gen; defines=""
	for part in $ground $layers; do
		case $part in -D*) defines="$defines $part";; *) name=$name$part;; esac
	done
	# shellcheck disable=SC2086
	compile terrain_gen "$name" $defines
done; done
compile overlay overlay
compile terrain terrain -DLAYERS=0
compile terrain terrain_layers -DLAYERS=1
compile terrain_shadow terrain_shadow
# Models on the ground: where they stand, what is in view, and the drawing.
compile scatter_plant scatter_plant
compile scatter_plant scatter_plant_maps -DMAPS=1
compile scatter_select scatter_select
compile scatter scatter_holes -DHOLES=1 -DSHADOW=0 -DMOVING=0
compile scatter scatter_shadow -DHOLES=1 -DSHADOW=1 -DMOVING=0
compile scatter scatter -DHOLES=0 -DSHADOW=0 -DMOVING=0
compile scatter scatter_moving -DHOLES=0 -DSHADOW=0 -DMOVING=1
# Things that move by themselves.
compile things things -DSHADOW=0 -DMOVING=0
compile things things_moving -DSHADOW=0 -DMOVING=1
compile things things_shadow -DSHADOW=1 -DMOVING=0
# Air, sky and light.
compile atmosphere_tables atmosphere_tables
for weather in "" _weather; do
	w=$([ -n "$weather" ] && echo 1 || echo 0)
	compile sky_light "sky_light$weather" -DWEATHER="$w"
	compile air_volume "air_volume$weather" -DSHAFTS=0 -DWEATHER="$w"
	compile air_volume "air_volume_shafts$weather" -DSHAFTS=1 -DWEATHER="$w"
	compile sun_shadows "sun_shadows$weather" -DWEATHER="$w"
	for indirect in "" _indirect; do
		i=$([ -n "$indirect" ] && echo 1 || echo 0)
		for occlusion in "" _occlusion; do
			o=$([ -n "$occlusion" ] && echo 1 || echo 0)
			compile lighting "lighting$weather$indirect$occlusion" -DUNLIT=0 -DDEBUG=0 -DWEATHER="$w" -DINDIRECT="$i" -DOCCLUSION="$o"
			compile lighting "lighting_debug$weather$indirect$occlusion" -DUNLIT=0 -DDEBUG=1 -DWEATHER="$w" -DINDIRECT="$i" -DOCCLUSION="$o"
		done
	done
	compile indirect "indirect_light$weather" -DPROBES=0 -DWEATHER="$w"
	compile motion "motion$weather" -DWEATHER="$w" -DMOVING=0
	compile motion "motion_moving$weather" -DWEATHER="$w" -DMOVING=1
done
compile lighting lighting_unlit -DUNLIT=1 -DDEBUG=0 -DWEATHER=0 -DINDIRECT=0 -DOCCLUSION=0
compile occlusion occlusion
compile inspect inspect
compile relief relief
compile indirect indirect_probes -DPROBES=1 -DWEATHER=0
# Weather and clouds.
compile weather_map weather_map
compile cloud_noise cloud_noise
compile cloud_light cloud_light
compile clouds clouds_trace -DTRACE=1
compile clouds clouds_gather -DTRACE=0
compile fog fog_scatter -DSCATTER=1
compile precipitation precipitation -DSPLASHES=0
compile precipitation precipitation_splashes -DSPLASHES=1
compile lightning lightning
compile fog fog_sum -DSCATTER=0
compile exposure exposure
compile test_reflection test_reflection
compile glare glare
compile temporal temporal
# From light to the picture on the display.
compile grade grade
compile lens lens
compile areas areas
compile defocus defocus
compile motion_blur motion_blur
compile fxaa fxaa
compile show show
compile smaa smaa_edges -DEDGES=1 -DWEIGHTS=0 -DMIX=0
compile smaa smaa_weights -DEDGES=0 -DWEIGHTS=1 -DMIX=0
compile smaa smaa_mix -DEDGES=0 -DWEIGHTS=0 -DMIX=1
for extra in "" _extra; do for glare in "" _glare; do
	compile post "post$extra$glare" -DEXTRA="$([ -n "$extra" ] && echo 1 || echo 0)" -DGLARE="$([ -n "$glare" ] && echo 1 || echo 0)"
done; done
for p in $pids; do wait "$p"; done
# Both passes over the models must find the same depth to the last bit. Slang has no word for that.
for out in scatter scatter_moving scatter_holes; do
	sed '/^    float4 position_[0-9]* \[\[position\]\];/s/\[\[position\]\]/[[position, invariant]]/' "build/shaders/$out.metal" > "build/shaders/$out.tmp"
	grep -q "position, invariant" "build/shaders/$out.tmp"
	mv "build/shaders/$out.tmp" "build/shaders/$out.metal"
done
