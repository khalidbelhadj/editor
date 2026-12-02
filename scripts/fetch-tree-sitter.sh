#!/usr/bin/env bash
# Fetches tree-sitter's core library into deps/tree-sitter, which build.zig compiles into
# the core (it's plain C, so there's nothing to build separately). It parses files into
# syntax trees, reparses them as they're edited, and runs queries over them.
#
# Grammars (one per language) aren't fetched here: the editor downloads and builds them
# when you ask (M-x install-grammar), like Neovim's :TSInstall. See src/editor/grammars.zig.
#
# MIT licensed. Needs git. Run it again after changing the version below.

set -euo pipefail

TREE_SITTER_VERSION=v0.27.2

cd "$(dirname "$0")/.."
mkdir -p deps

fetch() {
    local url=$1 version=$2 directory=$3
    if [ -d "$directory/.git" ] && [ "$(git -C "$directory" describe --tags 2>/dev/null)" = "$version" ]; then
        echo "$directory is already at $version"
        return
    fi
    rm -rf "$directory"
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$version" "$url" "$directory"
    echo "Fetched $directory at $version"
}

fetch https://github.com/tree-sitter/tree-sitter "$TREE_SITTER_VERSION" deps/tree-sitter
