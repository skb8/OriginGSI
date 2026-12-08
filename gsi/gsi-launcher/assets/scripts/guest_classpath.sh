#!/system/bin/sh
# Translates Android init's classpath exports without evaluating shell code.
set -eu

fail() {
    echo "$*" >&2
    exit 1
}

check_jars() {
    local jars="$1" root="$2" jar
    [ -n "$jars" ] || return 0
    while :; do
        jar="${jars%%:*}"
        case "$jar" in
            /system/*.jar|/apex/*.jar|/system_ext/*.jar|/product/*.jar) ;;
            *) fail "Некорректный путь в classpath: $jar" ;;
        esac
        case "$jar" in
            *[!A-Za-z0-9._/@+-]*|*/../*|*/./*|*//*)
                fail "Некорректный путь в classpath: $jar"
                ;;
        esac
        [ -f "$root$jar" ] && [ -r "$root$jar" ] || fail "В госте отсутствует JAR: $jar"
        [ "$jars" != "$jar" ] || break
        jars="${jars#*:}"
    done
}

load_classpaths() {
    local config="$1" root="$2" action key value extra seen=' '
    unset BOOTCLASSPATH DEX2OATBOOTCLASSPATH SYSTEMSERVERCLASSPATH STANDALONE_SYSTEMSERVER_JARS
    while IFS=' ' read -r action key value extra; do
        [ "$action" = export ] && [ -z "$extra" ] || fail "Некорректная запись classpath"
        case "$key" in
            BOOTCLASSPATH|DEX2OATBOOTCLASSPATH|SYSTEMSERVERCLASSPATH|STANDALONE_SYSTEMSERVER_JARS) ;;
            *) fail "Неизвестная переменная classpath: $key" ;;
        esac
        case "$seen" in *" $key "*) fail "Повторная запись classpath: $key" ;; esac
        check_jars "$value" "$root"
        export "$key=$value"
        seen="$seen$key "
    done < "$config"
    [ -n "${BOOTCLASSPATH:-}" ] && [ -n "${DEX2OATBOOTCLASSPATH:-}" ] &&
        [ -n "${SYSTEMSERVERCLASSPATH:-}" ] || fail "Не все обязательные classpath получены"
}

if [ "${1:-}" = --validate ]; then
    [ "$#" = 3 ] || fail "Использование: guest_classpath.sh --validate EXPORTS ROOTFS"
    load_classpaths "$2" "${3%/}"
    echo "Classpath проверен"
    exit 0
fi

[ "$#" -ge 2 ] || fail "Использование: guest_classpath.sh SDK ZYGOTE [ARGS...]"
sdk="$1"
shift
case "$sdk" in ""|*[!0-9]*) fail "Некорректная версия SDK: $sdk" ;; esac

# An exact-image profile can supply exports derived offline from its own APEX.
exports="${0%/*}/classpath.exports"
if [ -s "$exports" ]; then
    load_classpaths "$exports" ""
    exec "$@"
fi

# This mode runs inside the prepared guest root after its APEX mounts.
derive=/apex/com.android.sdkext/bin/derive_classpath
[ -x "$derive" ] || fail "В гостевом APEX sdkext отсутствует derive_classpath"
work=$(mktemp -d /data/local/tmp/gsi-classpath.XXXXXX)
cleanup() {
    rm -f "$work/classpath" "$work/classpath.tmp"
    rmdir "$work"
}
trap cleanup EXIT
"$derive" --override-device-sdk-version="$sdk" --override-device-codename=REL "$work/classpath"
load_classpaths "$work/classpath" ""
cleanup
trap - EXIT
exec "$@"
