#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build hpv1-x86 (arm64) into build/v1-emu/hpv1-x86, with Unicorn 2.1.4 and
# our patch, built once into build/v1-emu/unicorn.  Needs macOS with Xcode's
# command line tools and cmake.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
B=$ROOT/build/v1-emu
mkdir -p "$B"
UC=${UC_PREFIX:-$B/unicorn}
UC_TAG=${UC_TAG:-2.1.4}
if [ ! -f "$UC/lib/libunicorn.a" ]; then
    rm -rf "$B/uc-src" "$B/uc-build"
    git clone -q --depth 1 --branch "$UC_TAG" https://github.com/unicorn-engine/unicorn.git "$B/uc-src"
    # faster memory access: written pages go clean, and no exit check after every load and store
    git -C "$B/uc-src" apply "$ROOT/v1/emu/unicorn-fast-writes.patch"
    cmake -S "$B/uc-src" -B "$B/uc-build" -DCMAKE_BUILD_TYPE=Release -DUNICORN_ARCH=x86 \
        -DUNICORN_BUILD_TESTS=OFF -DCMAKE_INSTALL_PREFIX="$UC" > "$B/uc-cmake.log"
    cmake --build "$B/uc-build" -j "$(sysctl -n hw.ncpu)" > "$B/uc-build.log"
    cmake --install "$B/uc-build" > /dev/null
fi
# __PAGEZERO up to 0x180000000 (WINDOW_END in x86emu.c): the kernel can't put us (it put us
# at 0x100000000 plus a random slide) or anything of ours where old Intel programs must appear
cc -arch arm64 -O2 -g -Wall -Wextra -Wno-unused-parameter -I"$UC/include" -Wl,-pagezero_size,0x180000000 -o "$B/hpv1-x86" \
    v1/emu/x86emu.c "$UC/lib/libunicorn.a" -lpthread -lm
echo "built $B/hpv1-x86"
