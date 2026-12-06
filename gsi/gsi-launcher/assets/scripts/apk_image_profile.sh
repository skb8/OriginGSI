#!/system/bin/sh
# Выбирает набор патчей по SHA-256 распакованного образа.
set -eu

STAGE="/data/local/tmp/z9_stage"
IMAGE="$STAGE/system.raw"
MARKER="$STAGE/.image_verified"
PROFILES="$STAGE/image_profiles.list"
MODE="${1:-status}"

fingerprint() {
    TZ=UTC stat -c 'local:%i:%s:%y:%z' "$IMAGE" 2>/dev/null
}

stamp=$(fingerprint || true)
hash=
if [ -n "$stamp" ] && [ -f "$MARKER" ]; then
    IFS='|' read -r saved_stamp saved_hash < "$MARKER" || true
    if [ "$stamp" = "${saved_stamp:-}" ]; then
        case "${saved_hash:-}" in
            ""|*[!0-9a-f]*) ;;
            *)
                if [ "${#saved_hash}" = 64 ]; then hash="$saved_hash"; fi
                ;;
        esac
    fi
fi

if { [ "$MODE" = launch ] || [ "$MODE" = wipe ]; } && [ -z "$hash" ]; then
    [ -s "$IMAGE" ] || { echo "Образ не установлен" >&2; exit 2; }
    sum=$(sha256sum "$IMAGE")
    hash="${sum%% *}"
    if [ "$stamp" != "$(fingerprint)" ]; then
        echo "Образ изменился во время проверки SHA-256" >&2
        exit 3
    fi
    pending=$(mktemp "$MARKER.XXXXXX")
    trap 'rm -f "$pending"' EXIT
    printf '%s|%s\n' "$stamp" "$hash" > "$pending"
    mv -f "$pending" "$MARKER"
fi

profile=
label=
if [ -n "$hash" ] && [ -f "$PROFILES" ]; then
    entry=$(awk -F '|' -v hash="$hash" '$1 == hash { print $2 "|" $3; exit }' "$PROFILES")
    if [ -n "$entry" ]; then
        profile="${entry%%|*}"
        label="${entry#*|}"
    fi
fi

profile_dir=
case "$profile" in
    ""|-|.|..|*[!a-zA-Z0-9._-]*) ;;
    *)
        candidate="$STAGE/profiles/$profile"
        if [ -s "$candidate/framework_patched.jar" ] &&
           [ -x "$candidate/zygote_exec" ] &&
           { [ -s "$candidate/libsensorservice_patched.so" ] || [ -s "$candidate/guest_sdk" ]; }; then
            profile_dir="$candidate"
        fi
        ;;
esac

userdata=userdata
if [ "$profile" = xgsi-s948b ]; then userdata=userdata-xgsi; fi

case "$MODE" in
    userdata) printf '%s\n' "$userdata" ;;
    wipe)
        [ -n "$profile_dir" ] || exit 4
        printf '%s\n' "$userdata"
        ;;
    launch)
        if [ -z "$profile_dir" ]; then
            if [ -n "$profile" ] && [ "$profile" != "-" ]; then
                echo "Набор патчей для $label не установлен полностью." >&2
            else
                echo "Для выбранного образа нет профиля запуска." >&2
            fi
            echo "SHA-256: $hash" >&2
            exit 4
        fi
        printf '%s\n' "$profile_dir"
        ;;
    status)
        if [ -n "$hash" ]; then
            echo "image_ready=1"
            echo "image_sha256=$hash"
            echo "image_profile_name=$label"
            if [ -n "$profile_dir" ]; then
                echo "image_profile=supported"
                if [ -s "$profile_dir/guest_sdk" ]; then echo "image_experimental=1"; fi
            else
                echo "image_profile=unsupported"
            fi
        fi
        ;;
    *) exit 2 ;;
esac
