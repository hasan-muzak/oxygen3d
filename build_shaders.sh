#!/bin/sh
# Compiles every entry-point shader in shaders/ to Metal source in build/shaders/.
set -eu
cd "$(dirname "$0")"
mkdir -p build/shaders
pids=""
for name in terrain_gen terrain atmosphere_static atmosphere_view post; do
	tools/slang/bin/slangc "shaders/$name.slang" -target metal -matrix-layout-column-major -O2 \
		-o "build/shaders/$name.metal" &
	pids="$pids $!"
done
for p in $pids; do wait "$p"; done
