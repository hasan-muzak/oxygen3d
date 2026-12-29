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
compile terrain_gen terrain_gen
compile terrain_gen terrain_gen_maps -DMAPS=1
compile terrain_gen terrain_gen_sea -DSEA=1
compile terrain_gen terrain_gen_water -DWATER=1
compile terrain_gen terrain_gen_maps_water -DMAPS=1 -DWATER=1
compile terrain_gen terrain_gen_sea_water -DSEA=1 -DWATER=1
compile waves waves
compile atmosphere_static atmosphere_static
compile overlay overlay
compile atmosphere_view atmosphere_view
# Features that can be off get their own variant, so they cost nothing when off.
compile terrain_shadow terrain_shadow
compile shadow_range shadow_range
for a in 0 1; do for s in 0 1; do
	compile terrain "terrain_a${a}_s$s" -DATMOSPHERE=$a -DSHADOWS=$s
	compile water "water_a${a}_s$s" -DATMOSPHERE=$a -DSHADOWS=$s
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
# Slang's Metal output leaves out that the second color only filters the target.
for f in build/shaders/water_*.metal; do
	sed 's/\[\[color(1)\]\]/[[color(0), index(1)]]/' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
done
