#!/bin/bash
set -euo pipefail
AFS_TEST_ROOT=$(cd "$(dirname "$0")/.." && pwd)
AFS_TEST_BUILD=$(mktemp -d /private/tmp/afs-drag-tests.XXXXXX)
trap 'rm -rf "$AFS_TEST_BUILD"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -default-isolation MainActor \
    -module-cache-path "$AFS_TEST_BUILD/module-cache" \
    "$AFS_TEST_ROOT/AndroidFileSync/Utilities/AndroidFilePromiseDelegate.swift" \
    "$AFS_TEST_ROOT/tests/DragAndDropTests.swift" \
    -o "$AFS_TEST_BUILD/drag-and-drop-tests"
"$AFS_TEST_BUILD/drag-and-drop-tests"
