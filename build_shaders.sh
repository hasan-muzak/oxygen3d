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
compile scatter scatter_holes -DHOLES=1 -DSHADOW=0
compile scatter scatter_shadow -DHOLES=1 -DSHADOW=1
compile scatter scatter -DHOLES=0 -DSHADOW=0
# Air, sky and light.
compile atmosphere_tables atmosphere_tables
compile sky_light sky_light
compile air_volume air_volume -DSHAFTS=0
compile air_volume air_volume_shafts -DSHAFTS=1
compile sun_shadows sun_shadows
compile lighting lighting -DUNLIT=0 -DDEBUG=0
compile lighting lighting_debug -DUNLIT=0 -DDEBUG=1
compile lighting lighting_unlit -DUNLIT=1 -DDEBUG=0
compile exposure exposure
compile test_reflection test_reflection
compile glare glare
compile motion motion
compile temporal temporal
# Without temporal filtering the picture arrives as it is; the filter compresses it.
for glare in "" _glare; do
	share=$([ -n "$glare" ] && echo 1 || echo 0)
	compile post "post$glare" -DCOMPRESSED=0 -DGLARE="$share" -DGLARE_SHARE=0.06
	compile post "post_compressed$glare" -DCOMPRESSED=1 -DGLARE="$share" -DGLARE_SHARE=0.06
done
for p in $pids; do wait "$p"; done
