#!/bin/bash
# Runs the storage-access regression tests, then the on-device storage helper test
# when AFS_DEVICE_SERIAL names a connected device (AFS_EXPECT_BLOCKED=1 for a
# Retroid Pocket 3 or other firmware that denies adb its storage).
set -euo pipefail

TESTS="$(cd "$(dirname "$0")" && pwd)"
APP="$TESTS/../AndroidFileSync"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT

swiftc -parse-as-library -swift-version 5 \
    "$APP/Managers/AndroidStorageAccess.swift" "$APP/Managers/AndroidStorageHelper.swift" \
    "$TESTS/AndroidStorageAccessTests.swift" -o "$BUILD/storage-tests"
"$BUILD/storage-tests"

swiftc -parse-as-library -swift-version 5 \
    "$APP/Managers/AndroidStorageAccess.swift" "$APP/Managers/AndroidStorageHelper.swift" \
    "$APP/Managers/StorageHelperTransfer.swift" "$APP/Utilities/CommandProcess.swift" \
    "$TESTS/StorageHelperDeviceTests.swift" -o "$BUILD/device-tests"
"$BUILD/device-tests"
