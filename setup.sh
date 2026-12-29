#!/bin/sh
# Fetches the pinned Slang shader compiler into tools/slang. Needs the GitHub CLI.
set -eu
cd "$(dirname "$0")"
VERSION=2026.24.2
FILE="slang-$VERSION-macos-aarch64.tar.gz"
SHA=e32ec16326f23a1fe707d8006c185497f74e85075645ecf87c628d7d7b1f362f
mkdir -p tools/dl tools/slang
gh release download "v$VERSION" --repo shader-slang/slang --pattern "$FILE" --dir tools/dl --clobber
echo "$SHA  tools/dl/$FILE" | shasum -a 256 -c -
tar -xzf "tools/dl/$FILE" -C tools/slang
