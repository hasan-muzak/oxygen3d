#!/bin/sh
# Compiles every entry-point shader in shaders/ to Metal source in build/shaders/.
set -eu
cd "$(dirname "$0")"
mkdir -p build/shaders build/shaders_before
# One build at a time in this folder: two would write over each other.
lock=build/shaders.lock
while ! mkdir "$lock" 2>/dev/null; do
	other=$(cat "$lock/pid" 2>/dev/null || true)
	if [ -n "$other" ] && ! kill -0 "$other" 2>/dev/null; then rm -rf "$lock"; else sleep 1; fi
done
echo $$ > "$lock/pid"
trap 'rm -rf "$lock"' EXIT
trap 'exit 1' INT TERM
# So many compilers at once. Each takes about 150 MB, and all of them together stop a computer with 16 GB.
JOBS=${JOBS:-6}
# What comes out the same as before keeps its time, so it is not compiled again below.
find build/shaders -name "*.metal" -exec mv {} build/shaders_before/ \;
jobs=build/shaders.jobs
: > "$jobs"
# compile <source> <output> [defines]
compile() {
	src=$1; out=$2; shift 2
	echo "shaders/$src.slang -target metal -matrix-layout-column-major -O2 $* -o build/shaders/$out.metal" >> "$jobs"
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
# Grass around the camera.
compile grass_make grass_make
compile grass grass -DMOVING=0
compile grass grass_moving -DMOVING=1
compile test_material_models test_material_models
for side in "" _side; do
	x=$([ -n "$side" ] && echo 1 || echo 0)
	compile terrain "terrain$side" -DLAYERS=0 -DSIDE="$x"
	compile terrain "terrain_layers$side" -DLAYERS=1 -DSIDE="$x"
	compile terrain "terrain_pages$side" -DLAYERS=1 -DPAGES=1 -DSIDE="$x"
	# Models on the ground, and things that move by themselves.
	compile scatter "scatter_holes$side" -DHOLES=1 -DSHADOW=0 -DMOVING=0 -DSIDE="$x"
	compile scatter "scatter$side" -DHOLES=0 -DSHADOW=0 -DMOVING=0 -DSIDE="$x"
	compile things "things$side" -DCROWD=0 -DFADE=0 -DSHADOW=0 -DMOVING=0 -DSIDE="$x"
	compile things "crowd$side" -DCROWD=1 -DFADE=0 -DSHADOW=0 -DMOVING=0 -DSIDE="$x"
done
compile terrain terrain_views -DLAYERS=1 -DPAGES=1 -DSIDE=0 -DVIEWS=1
compile terrain terrain_ground -DLAYERS=1 -DPAGES=1 -DSIDE=0 -DGROUND=1
compile terrain terrain_ground_wish -DLAYERS=1 -DPAGES=1 -DSIDE=0 -DGROUND=1 -DWISH=1
compile terrain terrain_bake -DLAYERS=1 -DPAGES=1 -DSIDE=0 -DBAKE=1
compile ground_pack ground_pack
compile terrain terrain_wish -DLAYERS=1 -DPAGES=1 -DSIDE=0 -DWISH=1
compile terrain_shadow terrain_shadow
# Models on the ground: where they stand, what is in view, and the drawing.
compile scatter_plant scatter_plant
compile scatter_plant scatter_plant_maps -DMAPS=1
compile scatter_select scatter_select
compile scatter scatter_shadow -DHOLES=1 -DSHADOW=1 -DMOVING=0 -DSIDE=0
compile scatter scatter_moving -DHOLES=0 -DSHADOW=0 -DMOVING=1 -DSIDE=0
compile things things_moving -DCROWD=0 -DFADE=0 -DSHADOW=0 -DMOVING=1 -DSIDE=0
compile things things_shadow -DCROWD=0 -DFADE=0 -DSHADOW=1 -DMOVING=0 -DSIDE=0
# Many stiff things: what is seen of them, and the drawing.
compile crowd_apply crowd_apply
compile crowd_tell crowd_tell
compile crowd_select crowd_select -DLATE=0
compile crowd_select crowd_select_late -DLATE=1
compile farthest farthest
compile things crowd_shadow -DCROWD=1 -DFADE=0 -DSHADOW=1 -DMOVING=0 -DSIDE=0
compile things crowd_fade -DCROWD=1 -DFADE=1 -DSHADOW=0 -DMOVING=0 -DSIDE=0
compile things crowd_moving -DCROWD=1 -DFADE=0 -DSHADOW=0 -DMOVING=1 -DSIDE=0
compile things crowd_moving_fade -DCROWD=1 -DFADE=1 -DSHADOW=0 -DMOVING=1 -DSIDE=0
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
			for local in "" _local _models; do
				l=$([ -n "$local" ] && echo 1 || echo 0)
				m=$([ "$local" = _models ] && echo 1 || echo 0)
				compile lighting "lighting$weather$indirect$occlusion$local" -DUNLIT=0 -DDEBUG=0 -DWEATHER="$w" -DINDIRECT="$i" -DOCCLUSION="$o" -DLOCAL="$l" -DMODELS="$m"
				compile lighting "lighting_debug$weather$indirect$occlusion$local" -DUNLIT=0 -DDEBUG=1 -DWEATHER="$w" -DINDIRECT="$i" -DOCCLUSION="$o" -DLOCAL="$l" -DMODELS="$m"
			done
		done
		compile side_light "side_light_planar$weather$indirect" -DPLANAR=1 -DWEATHER="$w" -DINDIRECT="$i"
		compile side_light "side_light$weather$indirect" -DPLANAR=0 -DWEATHER="$w" -DINDIRECT="$i"
	done
	compile indirect "indirect_light$weather" -DPROBES=0 -DWEATHER="$w"
	compile motion "motion$weather" -DWEATHER="$w" -DMOVING=0
	compile motion "motion_moving$weather" -DWEATHER="$w" -DMOVING=1
done
compile lighting lighting_unlit -DUNLIT=1 -DDEBUG=0 -DWEATHER=0 -DINDIRECT=0 -DOCCLUSION=0 -DLOCAL=0
compile probe_blur probe_blur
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
compile preview preview
compile smaa smaa_edges -DEDGES=1 -DWEIGHTS=0 -DMIX=0
compile smaa smaa_weights -DEDGES=0 -DWEIGHTS=1 -DMIX=0
compile smaa smaa_mix -DEDGES=0 -DWEIGHTS=0 -DMIX=1
for extra in "" _extra; do for glare in "" _glare; do
	compile post "post$extra$glare" -DEXTRA="$([ -n "$extra" ] && echo 1 || echo 0)" -DGLARE="$([ -n "$glare" ] && echo 1 || echo 0)"
done; done
xargs -L 1 -P "$JOBS" tools/slang/bin/slangc < "$jobs"
# Both passes over the models must find the same depth to the last bit. Slang has no word for that.
for out in scatter scatter_moving scatter_holes scatter_side scatter_holes_side; do
	sed '/^    float4 position_[0-9]* \[\[position\]\];/s/\[\[position\]\]/[[position, invariant]]/' "build/shaders/$out.metal" > "build/shaders/$out.tmp"
	grep -q "position, invariant" "build/shaders/$out.tmp"
	mv "build/shaders/$out.tmp" "build/shaders/$out.metal"
done
# Slang (2026) knows clip distances but writes them without their name, and hands them to the fragments, where Metal has none.
for out in terrain_side terrain_layers_side terrain_pages_side things_side crowd_side scatter_side scatter_holes_side; do
	sed -e 's/^\(    float clip_[0-9]*\) \[\[\]\];/\1 [[clip_distance]];/' -e '/^\[\[fragment\]\]/s/ float clip_[0-9]*,//' "build/shaders/$out.metal" > "build/shaders/$out.tmp"
	grep -q "clip_distance" "build/shaders/$out.tmp"
	mv "build/shaders/$out.tmp" "build/shaders/$out.metal"
done
for f in build/shaders/*.metal; do
	was="build/shaders_before/${f##*/}"
	if [ -f "$was" ] && cmp -s "$was" "$f"; then mv "$was" "$f"; fi
done
rm -rf build/shaders_before
# Compiled ahead, the program starts seconds sooner the first time. Without Xcode's Metal compiler it reads the source instead.
for lib in build/shaders/*.metallib; do
	if [ -f "$lib" ] && [ ! -f "${lib%lib}" ]; then rm "$lib"; fi
done
if xcrun -f metal >/dev/null 2>&1; then
	for f in build/shaders/*.metal; do
		if [ ! "${f}lib" -nt "$f" ]; then echo "$f"; fi
	done | xargs -P "$JOBS" -I {} sh -c '
		exact=""; if grep -q "position, invariant" "$1"; then exact="-fpreserve-invariance"; fi
		# shellcheck disable=SC2086
		xcrun metal -w $exact -o "$1lib" "$1" || { rm -f "$1lib"; exit 1; }' _ {}
fi
