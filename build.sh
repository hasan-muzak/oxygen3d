#!/bin/sh
# Builds shaders and the viewer into build/. Pass "debug" for an unoptimised build.
set -eu
cd "$(dirname "$0")"
./build_shaders.sh
if [ "${1:-}" = debug ]; then
	odin build app -out:build/oxygen -debug -vet
else
	odin build app -out:build/oxygen -o:speed -vet
fi
