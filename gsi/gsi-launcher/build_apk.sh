#!/usr/bin/env bash
# =====================================================================
# build_apk.sh — сборка OriginGSI без Gradle.
# aapt2 -> javac -> d8 -> zipalign -> apksigner (как OneLineage).
#
# Использование:
#   ./build_apk.sh
# Переменные: SDK=/path/to/android-sdk (по умолчанию tools/sdk).
# =====================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"

SDK="${SDK:-${ANDROID_HOME:-$HERE/../tools/sdk}}"
BT="$SDK/build-tools/35.0.0"
PLATFORM="$SDK/platforms/android-34/android.jar"

command -v sha256sum >/dev/null || { echo "нет sha256sum"; exit 1; }
command -v zip >/dev/null || { echo "нет zip"; exit 1; }

[ -x "$BT/aapt2" ] || { echo "нет aapt2: $BT/aapt2"; exit 1; }
[ -f "$PLATFORM" ] || { echo "нет android.jar: $PLATFORM"; exit 1; }

# ---------------------------------------------------------------- payload
echo "=== payload.list ==="
: > assets/payload.list
while IFS='|' read -r dest asset mode; do
    [ -n "${dest:-}" ] || continue
    case "$dest" in \#*) continue ;; esac
    [ -f "assets/$asset" ] || { echo "нет assets/$asset"; exit 1; }
    sha=$(sha256sum "assets/$asset" | cut -d' ' -f1)
    printf '%s|%s|%s|%s\n' "$dest" "$asset" "$sha" "$mode" >> assets/payload.list
done < payload.map

# ---------------------------------------------------------------- build dir
rm -rf build
mkdir -p build/gen build/classes build/dex
rm -f dist/*.apk 2>/dev/null || true
mkdir -p dist

echo "=== aapt2 compile ==="
"$BT/aapt2" compile --dir res -o build/res.zip

echo "=== aapt2 link ==="
"$BT/aapt2" link \
    -o build/app.unaligned.apk \
    -I "$PLATFORM" \
    --manifest AndroidManifest.xml \
    -A assets \
    --java build/gen \
    --min-sdk-version 26 \
    --target-sdk-version 34 \
    build/res.zip

echo "=== javac ==="
find src build/gen -name '*.java' > build/sources.txt
javac -source 1.8 -target 1.8 -encoding UTF-8 \
    -classpath "$PLATFORM" \
    -d build/classes \
    @build/sources.txt

echo "=== d8 ==="
find build/classes -name '*.class' > build/classes.txt
"$BT/d8" --release --min-api 26 --lib "$PLATFORM" \
    --output build/dex \
    @build/classes.txt

echo "=== package ==="
(cd build && zip -q -j app.unaligned.apk dex/classes.dex)

echo "=== zipalign ==="
"$BT/zipalign" -f -p 4 build/app.unaligned.apk build/app.aligned.apk

echo "=== sign ==="
KS="$HERE/.debug.keystore"
if [ ! -f "$KS" ]; then
    keytool -genkeypair -keystore "$KS" -storepass android -keypass android \
        -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1
fi
"$BT/apksigner" sign \
    --ks "$KS" --ks-pass pass:android --key-pass pass:android \
    --ks-key-alias androiddebugkey \
    --out dist/z9-gsi-launcher.apk \
    build/app.aligned.apk

"$BT/apksigner" verify --print-certs dist/z9-gsi-launcher.apk | head -5

echo
echo "=== ГОТОВО ==="
ls -lh dist/z9-gsi-launcher.apk
(cd dist && sha256sum z9-gsi-launcher.apk > z9-gsi-launcher.apk.sha256)
cat dist/z9-gsi-launcher.apk.sha256
echo "payload файлов: $(wc -l < assets/payload.list)"
echo "APK: $HERE/dist/z9-gsi-launcher.apk"
