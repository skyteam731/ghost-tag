#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
configuration="${CONFIGURATION:-Release}"
build_dir="$project_dir/.build/macos/$configuration"
app_path="$project_dir/.build/GhostTagGM.app"
if [[ "$configuration" == Debug ]]; then
    app_path="$project_dir/.build/GhostTagGM-Debug.app"
fi
architectures="${ARCHS:-$(uname -m)}"
if [[ "$configuration" != Release && "$configuration" != Debug ]]; then
    echo "CONFIGURATION 必须是 Release 或 Debug。" >&2
    exit 2
fi

mkdir -p "$build_dir" "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
options=(-O)
if [[ "$configuration" == Debug ]]; then
    options=(-Onone -g -D DEBUG)
fi

binaries=()
for architecture in $architectures; do
    case "$architecture" in
        arm64|x86_64) ;;
        *) echo "不支持的架构：$architecture" >&2; exit 2 ;;
    esac
    binary="$build_dir/GhostTagGM-$architecture"
    xcrun swiftc -swift-version 6 -sdk "${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}" -target "$architecture-apple-macosx13.0" \
        -module-cache-path "$build_dir/ModuleCache" "${options[@]}" \
        "$project_dir"/Sources/GhostTag/*.swift -o "$binary"
    binaries+=("$binary")
done

executable="$app_path/Contents/MacOS/GhostTagGM"
if [[ ${#binaries[@]} -gt 1 ]]; then
    xcrun lipo -create "${binaries[@]}" -output "$executable"
else
    cp "${binaries[0]}" "$executable"
fi

cp "$project_dir/Config/AppIcon.icns" "$app_path/Contents/Resources/AppIcon.icns"
cp "$project_dir/../server/catalog.json" "$project_dir/../server/portal/presets.json" "$app_path/Contents/Resources/"
cp "$project_dir/Config/macOS-Info.plist" "$app_path/Contents/Info.plist"
if [[ "$configuration" == Debug ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.zephyracle.ghosttag.gm.debug" "$app_path/Contents/Info.plist"
fi
codesign --force --sign - "$app_path"
codesign --verify --strict "$app_path"
printf '%s\n' "$app_path"
