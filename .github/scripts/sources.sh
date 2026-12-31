#!/usr/bin/env bash
# Use the same source pins as the dev shells, including the codec notices.
set -euo pipefail

root="$RUNNER_TEMP/wstudio-sources"
mkdir -p "$root/licenses"
for name in rubberband speexdsp libsndfile flac libogg libvorbis libopus lame mpg123; do
    src=$(nix build --no-link --print-out-paths --inputs-from . "nixpkgs#$name.src")
    if [[ -f $src ]]; then
        mkdir -p "$root/$name"
        tar -xf "$src" --strip-components=1 -C "$root/$name"
        src="$root/$name"
    fi
    notice=COPYING
    if [[ $name == flac ]]; then notice=COPYING.Xiph; fi
    cp "$src/$notice" "$root/licenses/$name"
    if [[ $name == lame ]]; then cp "$src/LICENSE" "$root/licenses/lame-LICENSE"; fi
    if [[ $name == rubberband ]]; then cp "$src/README.md" "$root/licenses/rubberband-README.md"; fi
done
