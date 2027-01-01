#!/usr/bin/env bash
# A dylib from nix is referenced by its absolute /nix/store path,
# which does not exist on a user's Mac, so every non-system library
# in the closure is copied into the bundle and each reference to it
# repointed at @executable_path. Only dependency lines are indented.
# The heading can itself be a store path followed by a colon.
store_deps() {
    otool -L "$@" | awk '/^[[:space:]]+\/nix\/store\// {print $1}'
}
# A native build also records the nix library directories as search paths.
# Every reference is executable-relative by now, so none of them is needed.
drop_rpaths() {
    local file path
    for file in "$@"; do
        while path=$(otool -l "$file" | awk '/LC_RPATH/ {found++} found == 1 && $1 == "path" {print $2; found++}') && [ -n "$path" ]; do
            install_name_tool -delete_rpath "$path" "$file"
        done
    done
}
bundle_dylibs() {
    local app="$1" dep base lib next queue copied remaining
    mkdir -p "$app/Frameworks"
    queue=$(store_deps "$app/MacOS/"*)
    copied=""
    while [ -n "$queue" ]; do
        next=""
        for dep in $queue; do
            case " $copied " in *" $dep "*) continue;; esac
            base=$(basename "$dep")
            cp -f "$dep" "$app/Frameworks/$base"
            chmod u+w "$app/Frameworks/$base"
            install_name_tool -id "@executable_path/../Frameworks/$base" "$app/Frameworks/$base"
            copied="$copied $dep"
            next="$next $(store_deps "$dep")"
        done
        queue="$next"
    done
    for dep in $copied; do
        base=$(basename "$dep")
        for lib in "$app/MacOS/"* "$app/Frameworks"/*.dylib; do
            install_name_tool -change "$dep" "@executable_path/../Frameworks/$base" "$lib"
        done
    done
    drop_rpaths "$app/MacOS/"* "$app/Frameworks"/*.dylib
    # Nothing may still point into the store, or it works here and
    # nowhere else.
    remaining=$(store_deps "$app/MacOS/"* "$app/Frameworks"/*.dylib)
    if [ -n "$remaining" ]; then
        echo "Unbundled libraries: $remaining" >&2
        exit 1
    fi
}

package_macos() {
    local dir=$1 app="$1/wstudio.app/Contents" version iconset lib
    version=$(sed -nE 's/^pub const version = "([0-9.]+).*";$/\1/p' src/root.zig)
    [[ -n $version ]]
    iconset=$(mktemp -d)/wstudio.iconset
    mkdir -p "$app/MacOS" "$app/Resources" "$iconset"
    cp zig-out/bin/wstudio{,-plugin-bridge} "$app/MacOS/"
    bundle_dylibs "$app"
    sed -e "s/@VERSION@/$version/g" -e "s/@BUILD_VERSION@/$version/g" \
        assets/macos/Info.plist > "$app/Info.plist"
    cp assets/icon/hicolor/16x16/apps/wstudio.png "$iconset/icon_16x16.png"
    cp assets/icon/hicolor/32x32/apps/wstudio.png "$iconset/icon_16x16@2x.png"
    cp assets/icon/hicolor/32x32/apps/wstudio.png "$iconset/icon_32x32.png"
    cp assets/icon/hicolor/64x64/apps/wstudio.png "$iconset/icon_32x32@2x.png"
    cp assets/icon/hicolor/128x128/apps/wstudio.png "$iconset/icon_128x128.png"
    cp assets/icon/hicolor/256x256/apps/wstudio.png "$iconset/icon_128x128@2x.png"
    cp assets/icon/hicolor/256x256/apps/wstudio.png "$iconset/icon_256x256.png"
    cp assets/icon/hicolor/512x512/apps/wstudio.png "$iconset/icon_256x256@2x.png"
    cp assets/icon/hicolor/512x512/apps/wstudio.png "$iconset/icon_512x512.png"
    cp assets/icon/wstudio-1024.png "$iconset/icon_512x512@2x.png"
    iconutil -c icns "$iconset" -o "$app/Resources/wstudio.icns"
    ln -s wstudio.app/Contents/MacOS/wstudio "$dir/wstudio"
    plutil -lint "$app/Info.plist"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist")" = "$version"
    # install_name_tool changes signed bytes. Sign nested code before the app.
    for lib in "$app/Frameworks/"*.dylib "$app/MacOS/wstudio-plugin-bridge"; do
        codesign --force --sign - "$lib"
    done
    codesign --force --sign - "$dir/wstudio.app"
    codesign --verify --deep --strict "$dir/wstudio.app"
}
