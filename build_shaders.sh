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
# Models on the ground: where they stand, what is in view, and the drawing.
compile scatter_plant scatter_plant
compile scatter_plant scatter_plant_maps -DMAPS=1
compile scatter_select scatter_select
compile scatter scatter_holes -DHOLES=1
compile scatter scatter -DHOLES=0
compile motion motion
compile temporal temporal
# Without temporal filtering one pass does everything; with it, it is split in two.
compile post post -DTONEMAP=1 -DPREEXPOSED=0 -DCOMPRESSED=0
compile post composite -DTONEMAP=0 -DPREEXPOSED=0 -DCOMPRESSED=0
compile post tonemap -DTONEMAP=1 -DPREEXPOSED=1 -DCOMPRESSED=0
compile post tonemap_compressed -DTONEMAP=1 -DPREEXPOSED=1 -DCOMPRESSED=1
for p in $pids; do wait "$p"; done
