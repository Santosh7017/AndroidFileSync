#!/bin/bash
# Builds the storage helper APK into ../AndroidFileSync/Resources/afs-helper.apk.
# Needs the Android SDK (ANDROID_HOME or ~/Library/Android/sdk) and a JDK 11+.
# The APK is committed, so only rerun this after changing the helper's sources.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/../AndroidFileSync/Resources/afs-helper.apk"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
BUILD_TOOLS="${BUILD_TOOLS:-$(ls -d "$SDK"/build-tools/*/ | sort -V | tail -1)}"
PLATFORM_JAR="$SDK/platforms/android-30/android.jar"
MIN_API=21

if [ ! -x "${JAVA_HOME:-/nonexistent}/bin/javac" ]; then
    JAVA_HOME=""
    for candidate in "/Applications/Android Studio.app/Contents/jbr/Contents/Home" \
                     "$HOME/Applications/Android Studio.app/Contents/jbr/Contents/Home"; do
        [ -x "$candidate/bin/javac" ] && { JAVA_HOME="$candidate"; break; }
    done
    export JAVA_HOME
fi
JAVA_BIN="${JAVA_HOME:+$JAVA_HOME/bin/}"

[ -f "$PLATFORM_JAR" ] || { echo "Missing $PLATFORM_JAR (install SDK platform 30)" >&2; exit 1; }

# A local signing key: the helper is only ever installed by AndroidFileSync over adb,
# which reinstalls it after a signature change, so the key is not shared or committed.
KEYSTORE="${AFS_HELPER_KEYSTORE:-$HERE/keystore/afs-helper.jks}"
if [ ! -f "$KEYSTORE" ]; then
    mkdir -p "$(dirname "$KEYSTORE")"
    "${JAVA_BIN}keytool" -genkeypair -keystore "$KEYSTORE" -storepass android -keypass android \
        -alias afs-helper -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=AndroidFileSync Helper" >/dev/null
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"${JAVA_BIN}javac" --release 8 -nowarn -encoding UTF-8 -classpath "$PLATFORM_JAR" \
    -d "$WORK/classes" $(find "$HERE/src" -name '*.java' ! -name '._*')
"$BUILD_TOOLS/d8" --release --min-api "$MIN_API" --lib "$PLATFORM_JAR" --output "$WORK" \
    $(find "$WORK/classes" -name '*.class' ! -name '._*')
"$BUILD_TOOLS/aapt2" link -o "$WORK/unsigned.apk" -I "$PLATFORM_JAR" \
    --manifest "$HERE/AndroidManifest.xml" --min-sdk-version "$MIN_API" --target-sdk-version 30
(cd "$WORK" && zip -q -j unsigned.apk classes.dex)
"$BUILD_TOOLS/zipalign" -f -p 4 "$WORK/unsigned.apk" "$WORK/aligned.apk"
"$BUILD_TOOLS/apksigner" sign --ks "$KEYSTORE" --ks-pass pass:android --key-pass pass:android \
    --out "$OUT" "$WORK/aligned.apk"
rm -f "$OUT.idsig"
echo "Built $OUT"
