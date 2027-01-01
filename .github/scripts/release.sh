#!/usr/bin/env bash
# Called inside the corresponding dev shell, except for the publish step.
set -euo pipefail

case "$GITHUB_REF" in
    refs/heads/master) tag=rolling ;;
    refs/tags/v*) tag=${GITHUB_REF#refs/tags/} ;;
    *) exit 1 ;;
esac
sha=$(git rev-parse HEAD)
date=$(git log -1 --format=%cs)
format=$(sed -nE 's/^pub const file_version: u32 = ([0-9]+);$/\1/p' src/persist/types.zig)
[[ $format =~ ^[0-9]+$ ]]
stamp="${tag#v} $date ${sha:0:12}"
banner="wstudio $stamp (format $format)"
if [[ $1 == publish ]]; then
    exec python3 .github/scripts/publish.py "$tag" "$sha" "$format" "$banner"
fi

sources="$RUNNER_TEMP/wstudio-sources"
name="wstudio-$1"
dir="dist/$name"
flags=(-j3 -Doptimize=ReleaseSafe -Dportable "-Dbuild-stamp=$stamp")
case "$1" in
    linux-x86_64)   flags+=(-Dtarget=x86_64-linux-gnu.2.31) ;;
    windows-x86_64) flags+=(-Dtarget=x86_64-windows-gnu); objdump=objdump ;;
    windows-arm64)  flags+=(-Dtarget=aarch64-windows-gnu); objdump=aarch64-w64-mingw32-objdump ;;
    macos-arm64)    ;;
    macos-x86_64)   flags+=(-Dtarget=x86_64-macos) ;;
    *) exit 1 ;;
esac
if [[ $1 != macos-* ]]; then flags+=("-Drubberband-source=$sources/rubberband"); fi
zig build "${flags[@]}"

# LLVM also prints the exported library's own name as "DLL name:".
# Only "DLL Name:" rows describe imports, including ogg.dll on Arm64.
dll_imports() {
    "$objdump" -p "$@" | sed -n 's/^[[:space:]]*DLL Name: //p'
}

# Follow the codec imports of both executables and every DLL copied so far.
bundle_dlls() {
    local queue dll src
    queue=$(dll_imports "$dir"/*.exe)
    while [[ -n $queue ]]; do
        local next=""
        for dll in $queue; do
            [[ ! -f $dir/$dll ]] || continue
            src="$WSTUDIO_TARGET_PREFIX/bin/$dll"
            [[ -f $src ]] || src="$WSTUDIO_TARGET_PREFIX/bin/lib$dll"
            if [[ ! -f $src ]]; then
                case "$dll" in
                    lib*.dll|*sndfile*.dll|*ogg*.dll|*opus*.dll|*FLAC*.dll|*vorbis*.dll)
                        echo "Missing imported library $dll" >&2; exit 1 ;;
                esac
                continue
            fi
            if [[ $objdump == aarch64-* ]]; then
                # The Arm64 codec DLLs include DWARF paths to the build headers.
                aarch64-w64-mingw32-strip --strip-debug -o "$dir/$dll" "$src"
            else
                cp "$src" "$dir/$dll"
            fi
            next+=" $(dll_imports "$src")"
        done
        queue=$next
    done
}

mkdir -p dist
mkdir "$dir"
lib=share/wstudio
if [[ $1 == macos-* ]]; then lib="wstudio.app/Contents/$lib"; fi
mkdir -p "$dir/$lib/fonts" "$dir/examples"
cp -R zig-out/share/wstudio/{library,licenses} "$dir/$lib/"
cp "$sources/licenses/"* "$dir/$lib/licenses/"
zig_lib=$(zig env | sed -n 's/.*\.lib_dir = "\(.*\)",/\1/p')
for component in libcxx libcxxabi libunwind; do
    cp "$zig_lib/$component/LICENSE.TXT" "$dir/$lib/licenses/$component"
done
cp src/assets/fonts/{wstudio-icons.ttf,*LICENSE} "$dir/$lib/fonts/"
cp LICENSE THIRD_PARTY_LICENSES.md CHANGELOG.md CONTRIBUTING.md FORMAT.md "$dir/"
cp -R docs demos "$dir/"
cp examples/init.lua "$dir/examples/"
for doc in README.md demos/*.md; do
    sed "s|src/assets/library|$lib/library|g; s|src/assets/fonts|$lib/fonts|g" "$doc" > "$dir/$doc"
done
printf '%s\ncommit %s\n' "$banner" "$sha" > "$dir/BUILD.txt"

case "$1" in
    windows-*)
        cp zig-out/bin/wstudio{,-plugin-bridge}.exe "$dir/"
        bundle_dlls
        if [[ $1 == windows-arm64 ]]; then
            aarch64-w64-mingw32-strip --strip-debug "$dir"/*.exe
        else
            test -f "$dir/libsndfile-1.dll"
        fi
        ;;
    linux-*)
        cp zig-out/bin/wstudio{,-plugin-bridge} "$dir/"
        ;;
    macos-*)
        # shellcheck source=.github/scripts/macos.sh
        source .github/scripts/macos.sh
        package_macos "$dir"
        ;;
esac

test -s "$dir/$lib/library/vcsl/Grand Piano, K.sfz"
test -s "$dir/docs/lua-api.md"
test -s "$dir/demos/night-ferry.wsj"
if LC_ALL=C grep -raFl -e "$PWD/" -e "$RUNNER_TEMP/" -e '/nix/store/' \
    -e "${PWD//\//\\}\\" -e "${RUNNER_TEMP//\//\\}\\" -e "\\nix\\store\\" "$dir"; then
    echo "Found build-machine paths in $name" >&2
    LC_ALL=C grep -raohE '/(nix/store|Users/runner|home/runner)/[[:graph:]]{0,120}' "$dir" | sort | uniq -c | sort -rn | head -n 20 >&2 || true
    exit 1
fi
(
    cd "$dir"
    find . -type f ! -path ./SHA256SUMS -exec shasum -a 256 {} + | LC_ALL=C sort -k 2 > SHA256SUMS
    shasum -a 256 -c --quiet SHA256SUMS
)

check=$(mktemp -d)
trap 'rm -rf "$check"' EXIT
if [[ $1 == windows-* ]]; then
    (cd dist && zip -q -1 -r "$name.zip" "$name")
    unzip -q "dist/$name.zip" -d "$check"
else
    export COPYFILE_DISABLE=1
    tar -C dist -cf - "$name" | gzip -1 > "dist/$name.tar.gz"
    tar -C "$check" -xzf "dist/$name.tar.gz"
fi
(cd "$check/$name" && shasum -a 256 -c --quiet SHA256SUMS)

if [[ $1 == linux-* || $1 == macos-arm64 ]]; then
    if [[ $1 == linux-* ]]; then
        # The runner has the libraries through Nix, without installing them globally.
        export LD_LIBRARY_PATH
        LD_LIBRARY_PATH="$(pkg-config --variable=libdir alsa):$(pkg-config --variable=libdir sndfile)"
    fi
    mkdir "$check/home" "$check/empty"
    export HOME="$check/home"
    cd "$check/empty"
    "$check/$name/wstudio" --version | grep -Fx "$banner"
    "$check/$name/wstudio" render "$check/$name/demos/night-ferry.wsj" master.wav
    file master.wav | grep -F "stereo 48000 Hz"
fi
