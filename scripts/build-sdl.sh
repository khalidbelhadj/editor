#!/usr/bin/env bash
# Builds SDL from source into deps/sdl, which build.zig uses by default.
#
# Why not Homebrew's SDL? We need a fix that's only on SDL's main branch so far:
# during a window resize on macOS, each frame is shown in the same screen update as the
# new window size, so nothing lags or jumps (commit a31530e, "Present with the core
# animation transaction during live resize on macOS"). Once a released SDL includes it,
# switch back with `zig build -Dsdl-prefix=/opt/homebrew` (or change the default).
#
# Needs git, cmake and ninja (brew install cmake ninja). Takes a few minutes.

set -euo pipefail

# The SDL commit to build: main as of 2026-11-25, which includes the fix above.
SDL_COMMIT=3ebae2a704f945edd51e204d96a059d3946cb58e

# Use Xcode's compiler and SDK when Xcode is installed. The standalone Command Line Tools
# can be out of step with their own SDK (an older linker that can't read a newer SDK).
if [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
C_COMPILER="$(xcrun --sdk macosx -f clang)"
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT="$MACOS_SDK"

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE_DIR="$PROJECT_ROOT/deps/SDL-source"
BUILD_DIR="$PROJECT_ROOT/deps/SDL-build"
INSTALL_DIR="$PROJECT_ROOT/deps/sdl"

# 1. Download just that one commit (no history), into deps/SDL-source.
if [ ! -d "$SOURCE_DIR/.git" ]; then
    mkdir -p "$SOURCE_DIR"
    git -C "$SOURCE_DIR" init --quiet
    git -C "$SOURCE_DIR" remote add origin https://github.com/libsdl-org/SDL.git
fi
git -C "$SOURCE_DIR" fetch --quiet --depth 1 origin "$SDL_COMMIT"
git -C "$SOURCE_DIR" checkout --quiet --detach FETCH_HEAD

# 2. Build it: release mode, shared library only, no tests or examples.
cmake -S "$SOURCE_DIR" -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$C_COMPILER" \
    -DCMAKE_OSX_SYSROOT="$MACOS_SDK" \
    -DCMAKE_INSTALL_PREFIX="$INSTALL_DIR" \
    -DSDL_SHARED=ON -DSDL_STATIC=OFF \
    -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF
cmake --build "$BUILD_DIR"

# 3. Install headers and library into deps/sdl/include and deps/sdl/lib.
cmake --install "$BUILD_DIR"
echo "SDL installed in $INSTALL_DIR"
