#!/bin/sh
# Isolates network contract tests from the existing package's macOS 14/Metal availability issue.
set -eu
AI_REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
AI_TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/LumoraAIClientTests.XXXXXX")
trap 'rm -rf "$AI_TEST_ROOT"' EXIT
mkdir -p "$AI_TEST_ROOT/Sources/LumoraCore" "$AI_TEST_ROOT/Tests/LumoraCoreTests"
cp "$AI_REPO_ROOT"/Lumora/AI/*.swift "$AI_TEST_ROOT/Sources/LumoraCore/"
cp "$AI_REPO_ROOT/Validation/Tests/LumoraCoreTests/AIImageClientTests.swift" "$AI_TEST_ROOT/Tests/LumoraCoreTests/"
cat > "$AI_TEST_ROOT/Package.swift" <<'EOF'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "LumoraAIClientTests", platforms: [.macOS(.v15)], targets: [.target(name: "LumoraCore"), .testTarget(name: "LumoraCoreTests", dependencies: ["LumoraCore"])])
EOF
swift test --package-path "$AI_TEST_ROOT"
