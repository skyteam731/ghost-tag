#!/bin/bash
# Compile the native source in a temporary SwiftPM library without its App entry point.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
probe=$(mktemp -d "$PWD/.build/logic.XXXXXXXX")
trap 'rm -rf -- "$probe"' EXIT
mkdir -p "$probe/Sources/PlayerLogicProbe" "$probe/Tests/PlayerLogicProbeTests"
cp Sources/GhostTag/*.swift "$probe/Sources/PlayerLogicProbe/"
sed '/^@main$/d' Sources/GhostTag/GhostTagApp.swift > "$probe/Sources/PlayerLogicProbe/GhostTagApp.swift"
cp Tests/*Tests.swift "$probe/Tests/PlayerLogicProbeTests/"
cat > "$probe/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "PlayerLogicProbe",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "PlayerLogicProbe"),
        .testTarget(name: "PlayerLogicProbeTests", dependencies: ["PlayerLogicProbe"])
    ])
SWIFT
xcrun swiftc Sources/GhostTag/Models.swift Tests/TaskReviews.swift -o "$probe/TaskReviews"
"$probe/TaskReviews"
xcrun swift test --package-path "$probe" --disable-automatic-resolution
