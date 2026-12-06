#!/system/bin/sh
# Install and start in one su invocation so every step sees the same stage.
set -eu

STAGE="/data/local/tmp/z9_stage"
CACHE="$1"
AUTORETURN="$2"
WIPE="$3"
EXPECTED_SHA="${4:-}"

case "$AUTORETURN" in 0|600|1800|3600) ;; *) exit 2 ;; esac
case "$WIPE" in 0|1) ;; *) exit 2 ;; esac

if ! result=$(sh "$CACHE/scripts/apk_install_payload.sh" "$CACHE" 2>&1); then
    echo "$result" >&2
    exit 3
fi

if ! cmp -s "$CACHE/image_profiles.list" "$STAGE/image_profiles.list"; then
    echo "Список профилей в stage отличается от списка в установленном APK." >&2
    exit 4
fi
profile=$(sh "$CACHE/scripts/apk_image_profile.sh" launch "$EXPECTED_SHA")

if [ "$WIPE" = 1 ]; then
    sh "$STAGE/apk_wipe_data.sh"
fi

cd "$STAGE"
command -v setsid >/dev/null
AUTO_RETURN_SEC="$AUTORETURN" setsid sh start_bg.sh </dev/null >/dev/null 2>&1 &
printf 'LAUNCH_OK: %s\n' "${profile##*/}"
