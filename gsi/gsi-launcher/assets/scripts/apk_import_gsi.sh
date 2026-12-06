#!/system/bin/sh
# Установка подготовленного ext4-образа из приватного каталога приложения.
set -eu

STAGE="/data/local/tmp/z9_stage"
SRC="$1"
EXPECTED_SIZE="$2"
PART="$STAGE/system.raw.part"
MARKER="$STAGE/.image_verified"
PENDING="$MARKER.part"

[ "$(id -u)" = 0 ] || exit 3
if grep -Fq " $STAGE/rootfs " /proc/self/mountinfo; then
    echo "Сначала завершите гостевую сессию"
    exit 4
fi
[ -f "$SRC" ] && [ "$(stat -c%s "$SRC")" = "$EXPECTED_SIZE" ] || exit 5

trap 'rm -f "$PART" "$PENDING"' EXIT
rm -f "$PART" "$PENDING"
mv -f "$SRC" "$PART"
chown 0:0 "$PART"
chmod 600 "$PART"
chcon u:object_r:apex_data_file:s0 "$PART" 2>/dev/null || true
echo "Вычисление SHA-256 образа"
SUM=$(sha256sum "$PART")
HASH="${SUM%% *}"
# APEX-кэш берётся из образа и должен быть пересобран при замене.
rm -f "$STAGE"/payload_*.img "$STAGE/temp_payload.apex"
mv -f "$PART" "$STAGE/system.raw"
STAMP=$(TZ=UTC stat -c 'local:%i:%s:%y:%z' "$STAGE/system.raw")
printf '%s|%s\n' "$STAMP" "$HASH" > "$PENDING"
mv -f "$PENDING" "$MARKER"
echo "SHA-256: $HASH"
echo "IMPORT_OK"
