#!/bin/sh
# Builds shaders and runs the tests.
set -eu
cd "$(dirname "$0")"
./build_shaders.sh
odin test tools/rivers -out:build/rivers_tests -vet -o:speed -define:ODIN_TEST_THREADS=1 & rivers=$!
odin test tests -out:build/tests -vet -o:speed -define:ODIN_TEST_THREADS=1
wait $rivers
