#!/system/bin/sh
# =====================================================================
# apk_install_payload.sh — root-часть установки payload APK.
# Запускается приложением: su -c 'sh apk_install_payload.sh <cacheDir>'
#
# Берёт файлы из кэша приложения, раскладывает в /data/local/tmp/z9_stage
# и сверяет sha256 по списку payload.list (сгенерирован приложением).
# =====================================================================
STAGE="/data/local/tmp/z9_stage"
SRC="$1"

[ -n "$SRC" ] || { echo "FATAL: нет cacheDir"; exit 2; }
[ -d "$SRC" ] || { echo "FATAL: нет $SRC"; exit 2; }
[ "$(id -u)" = "0" ] || { echo "FATAL: нужен root"; exit 3; }
[ -f "$SRC/payload.list" ] || { echo "FATAL: нет payload.list"; exit 4; }

mkdir -p "$STAGE/data" "$STAGE/lib" || exit 5

while IFS='|' read -r dest src sha mode; do
    [ -n "$dest" ] || continue
    case "$dest" in
        /*|*..*) echo "FATAL: недопустимый путь: $dest"; exit 6 ;;
    esac
    [ -f "$SRC/$src" ] || { echo "FATAL: нет $src"; exit 7; }

    ddir=$(dirname "$STAGE/$dest")
    mkdir -p "$ddir" || exit 8
    cp -f "$SRC/$src" "$STAGE/$dest" || { echo "FATAL: cp $dest"; exit 9; }
    chmod "$mode" "$STAGE/$dest" || { echo "FATAL: chmod $dest"; exit 11; }

    got=$(sha256sum "$STAGE/$dest" 2>/dev/null | cut -d' ' -f1)
    if [ "$got" != "$sha" ]; then
        echo "FATAL: sha256 $dest: got=$got want=$sha"
        rm -f "$STAGE/$dest"
        exit 10
    fi
    echo "ok $dest"
done < "$SRC/payload.list"

echo "INSTALL_OK"
