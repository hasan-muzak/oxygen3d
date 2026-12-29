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
for ground in "" "_maps -DMAPS=1" "_sea -DSEA=1"; do for water in "" "_water -DWATER=1"; do for layers in "" "_layers -DLAYERS=1"; do
	name=terrain_gen; defines=""
	for part in $ground $water $layers; do
		case $part in -D*) defines="$defines $part";; *) name=$name$part;; esac
	done
	# shellcheck disable=SC2086
	compile terrain_gen "$name" $defines
done; done; done
compile waves waves
compile current current -DMAPS=1
compile coarse_depth coarse_depth
compile atmosphere_static atmosphere_static
compile overlay overlay
compile atmosphere_view atmosphere_view
# Features that can be off get their own variant, so they cost nothing when off.
compile terrain_shadow terrain_shadow
compile shadow_range shadow_range
for a in 0 1; do for s in 0 1; do
	compile terrain "terrain_a${a}_s${s}_m0" -DATMOSPHERE=$a -DSHADOWS=$s -DLAYERS=0
	compile terrain "terrain_a${a}_s${s}_m1" -DATMOSPHERE=$a -DSHADOWS=$s -DLAYERS=1
	compile water "water_a${a}_s$s" -DATMOSPHERE=$a -DSHADOWS=$s
done; done
# Models on the ground: where they stand, what is in view, and the drawing.
compile scatter_plant scatter_plant
compile scatter_plant scatter_plant_maps -DMAPS=1
compile scatter_select scatter_select
compile scatter scatter_holes -DHOLES=1 -DCASTER=0 -DSHADOWS=0 -DATMOSPHERE=0
compile scatter scatter_shadow -DHOLES=1 -DCASTER=1 -DSHADOWS=0 -DATMOSPHERE=0
for a in 0 1; do for s in 0 1; do
	compile scatter "scatter_a${a}_s$s" -DHOLES=0 -DCASTER=0 -DATMOSPHERE=$a -DSHADOWS=$s
done; done
compile motion motion
compile temporal temporal
# Without temporal filtering one pass does everything; with it, it is split in two.
compile post post -DATMOSPHERE=1 -DTONEMAP=1 -DPREEXPOSED=0 -DCOMPRESSED=0
compile post post_plain -DATMOSPHERE=0 -DTONEMAP=1 -DPREEXPOSED=0 -DCOMPRESSED=0
compile post composite -DATMOSPHERE=1 -DTONEMAP=0 -DPREEXPOSED=0 -DCOMPRESSED=0
compile post composite_plain -DATMOSPHERE=0 -DTONEMAP=0 -DPREEXPOSED=0 -DCOMPRESSED=0
compile post tonemap -DATMOSPHERE=0 -DTONEMAP=1 -DPREEXPOSED=1 -DCOMPRESSED=0
compile post tonemap_compressed -DATMOSPHERE=0 -DTONEMAP=1 -DPREEXPOSED=1 -DCOMPRESSED=1
for p in $pids; do wait "$p"; done
