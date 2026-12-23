#!/bin/bash
# Builds and runs the AlertPolicy tests.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$DIR/build"
swiftc -swift-version 5 -o "$DIR/build/tests" \
    "$DIR/Sources/AlertPolicy.swift" "$DIR/Sources/Sensors.swift" "$DIR/Tests/main.swift"
"$DIR/build/tests"
