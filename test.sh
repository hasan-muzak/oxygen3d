#!/bin/sh
# Builds shaders and runs the tests.
set -eu
cd "$(dirname "$0")"
./build_shaders.sh
odin test tests -out:build/tests -vet -o:speed -define:ODIN_TEST_THREADS=1
