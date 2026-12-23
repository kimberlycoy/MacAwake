#!/bin/bash
# Builds and runs the alert and history tests.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$DIR/build"
swiftc -swift-version 5 -o "$DIR/build/tests" \
    "$DIR"/Sources/{AlertPolicy,History,Log,PowerControl,RollingFile,Sensors}.swift "$DIR/Tests/main.swift"
"$DIR/build/tests"
