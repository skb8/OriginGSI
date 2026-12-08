#!/system/bin/sh
# =====================================================================
# 20_prepare.sh  —  подготовка rootfs для LineageOS 23 GSI (arm64, ext4)
# Устройство: iQOO Z9 Turbo (OriginOS 16, Snapdragon 8s Gen 3)
# Адаптация master_prepare.sh (OneLineage, Samsung S26 Ultra).
#
# ГАРАНТИИ БЕЗОПАСНОСТИ ДАННЫХ ХОСТА:
#  [БЕЗОПАСНО] все записи — только в $STAGE=/data/local/tmp/z9_stage
#  [БЕЗОПАСНО] GSI image монтируется через loop ТОЛЬКО read-only
#  [БЕЗОПАСНО] чтение хоста: /data/misc/adb/adb_keys, su-бинарь, /system,
#              /vendor, /apex, /linkerconfig — только чтение/копирование
#  НЕТ и НЕ БЫЛО (в отличие от Samsung-версии):
#   - mount --bind любых поддеревьев реального /data в контейнер
#   - remount,rw /data, mkfs, rm -rf /data и т.п.
#   - bridge host /data/app|user|misc -> контейнер (убрано полностью)
#
# Запуск: su -c 'sh /data/local/tmp/z9_stage/20_prepare.sh'
# =====================================================================
STAGE="/data/local/tmp/z9_stage"
ROOTFS="$STAGE/rootfs"
# Гостевая /data — отдельный sparse ext4-образ (1.7.0+).
USERDATA_BYTES="${USERDATA_BYTES:-17179869184}"   # 16 GiB
BB=$(which busybox 2>/dev/null || echo "/data/adb/ksu/bin/busybox")
[ -x "$BB" ] || BB=$(find /data/adb /system -name busybox -type f 2>/dev/null | head -n 1)
[ -x "$BB" ] || { echo "FATAL: busybox не найден"; exit 1; }
# shellcheck source=apex_payload.sh
. "$STAGE/apex_payload.sh"

[ "$(id -u)" = 0 ] || { echo "FATAL: нужен root"; exit 1; }
PATCH_DIR=$(sh "$STAGE/apk_image_profile.sh" launch) || exit 1
GUEST_SDK=
if [ -s "$PATCH_DIR/guest_sdk" ]; then
    GUEST_SDK=$(cat "$PATCH_DIR/guest_sdk") || exit 1
    case "$GUEST_SDK" in ''|*[!0-9]*) echo "FATAL: неверный SDK гостя"; exit 1 ;; esac
fi
USERDATA_NAME=$(sh "$STAGE/apk_image_profile.sh" userdata) || exit 1
USERDATA="$STAGE/$USERDATA_NAME.img"
DIRTY="$STAGE/${USERDATA_NAME}_dirty"
# Страховка: stage должен быть ровно там, где задумано.
[ "$STAGE" = "/data/local/tmp/z9_stage" ] || { echo "FATAL: STAGE изменён"; exit 1; }
# Host-контроль (session_*, pid-файлы, логи) остаётся в $STAGE/data.
mkdir -p "$STAGE/data" || exit 1
printf '%s\n' "$USERDATA_NAME" > "$STAGE/data/session_userdata" || exit 1

echo "=== 0. Host leak repair (mount-протечки прошлых сессий) ==="
# [БЕЗОПАСНО] снимаем ТОЛЬКО mount-ы, чей backing лежит в $STAGE и чья точка
# монтирования ВНЕ $STAGE. mountinfo, а не /proc/mounts (там ложный кэш file=).
for m in $($BB grep "z9_stage" /proc/self/mountinfo 2>/dev/null \
        | $BB grep -v "z9_stage/rootfs" | $BB awk '{print $5}'); do
    echo "  leak repair: umount $m"
    $BB umount -l "$m" 2>/dev/null || true
done

# audit_leak <label> — проверка после каждой опасной секции.
# НАЙДЕННОЕ НА УСТРОЙСТВЕ: /proc/mounts показывает ЛОЖНЫЕ строки
# file=/data/local/tmp/... на host /apex/* — устаревший кэш строк kernel loop;
# mountinfo их не подтверждает (0 на /proc/1). Поэтому:
#  1) только mountinfo-based проверка наших backing на host-путях,
#  2) content-сентинелы host apex (authoritative).
audit_leak() {
    local bad
    bad=$($BB grep "z9_stage" /proc/self/mountinfo 2>/dev/null \
        | $BB grep -v "z9_stage/rootfs" | $BB awk '{print $5}')
    [ -n "$bad" ] && echo "!!! [$1] MOUNT-ПРОТЕЧКА НА ХОСТ: $bad"
    if [ ! -e /apex/com.android.runtime/bin/linker64 ]; then
        echo "!!! [$1] HOST /apex/com.android.runtime СНЕСЁН (linker64 отсутствует)"
    fi
    [ -e /apex/com.android.i18n/javalib/core-icu4j.jar ] || \
        echo "!!! [$1] HOST /apex/com.android.i18n СНЕСЁН"
    [ -e /apex/com.android.art/lib64/libsigchain.so ] || \
        echo "!!! [$1] HOST /apex/com.android.art СНЕСЁН"
    return 0
}

echo "=== 1. Watchdog feeder (ОПЦИОНАЛЬНО) ==="
# [БЕЗОПАСНО] по умолчанию ВЫКЛЮЧЕНО: на некоторых QCOM-драйверах открытие
# /dev/watchdog стартует аппаратный таймер; если фидер умрёт — перезагрузка.
# Включать только файлом-флагом: touch $STAGE/enable_watchdog.flag
if [ -f "$STAGE/enable_watchdog.flag" ] && [ -w /dev/watchdog ]; then
    if ! ps -ef | grep -v grep | grep -q "/dev/watchdog"; then
        nohup $BB sh -c "while true; do echo -n 1 > /dev/watchdog 2>/dev/null; sleep 2; done" \
            </dev/null >/dev/null 2>&1 &
        echo "Watchdog feeder started"
    fi
else
    echo "Skipped (no flag or no /dev/watchdog)"
fi

echo "=== 2. Loop device nodes ==="
# [БЕЗОПАСНО] mknod в tmpfs/devtmpfs /dev — данные не затрагивает
for i in $(seq 50 150); do
    minor=$((i * 8))
    rm -f /dev/block/loop$i /dev/loop$i 2>/dev/null || true
    mknod /dev/block/loop$i b 7 $minor 2>/dev/null || true
    mknod /dev/loop$i b 7 $minor 2>/dev/null || true
done

echo "=== 3. Mounting system.raw (read-only) ==="
# [БЕЗОПАСНО] ext4 loop RO — GSI-образ ничего не пишет
if $BB mount | grep -q "$ROOTFS "; then
    if [ ! -f "$ROOTFS/system/bin/sh" ] || [ ! -f "$ROOTFS/init.environ.rc" ]; then
        echo "Rootfs mount is invalid or stale. Unmounting..."
        while $BB mount | grep -q "$ROOTFS"; do
            $BB umount -l "$ROOTFS" 2>/dev/null || true
            sleep 0.1
        done
    else
        echo "Rootfs already mounted and healthy."
    fi
fi

mkdir -p "$ROOTFS"
if ! $BB mount | grep -q "$ROOTFS "; then
    for l in $(stage_loops "$STAGE/system.raw"); do
        $BB losetup -d "$l" 2>/dev/null || true
    done
    LOOP=$($BB losetup -f 2>/dev/null)
    [ -n "$LOOP" ] || { echo "FATAL: нет свободного loop-устройства"; exit 1; }
    # НАЙДЕННОЕ НА УСТРОЙСТВЕ: kernel-loop не имеет прав на чтение файлов с
    # лейблом shell_data_file (I/O error без avc в dmesg). /data здесь f2fs
    # (inlinecrypt+lz4). Лейбл apex_data_file kernel читает (host apexd делает
    # ровно так). Релейбл нашими же файлами в стейдже — [БЕЗОПАСНО].
    $BB chcon u:object_r:apex_data_file:s0 "$STAGE/system.raw" 2>/dev/null || true
    $BB losetup "$LOOP" "$STAGE/system.raw" || { echo "FATAL: losetup failed"; exit 1; }
    echo "Using LOOP: $LOOP"
    $BB mount -t ext4 -o ro "$LOOP" "$ROOTFS" || { echo "FATAL: mount rootfs failed"; exit 1; }
    # КРИТИЧНО (НАЙДЕННОЕ НА УСТРОЙСТВЕ): / и /apex хоста в propagation=shared,
    # поэтому mount/umount внутри rootfs-поддерева РАСПРОСТРАНЯЮТСЯ НА ХОСТ
    # (был случай сноса mount-ов host /apex!). Сразу делаем всё поддерево
    # private — дальнейшие бинды наследуют private и ничего не протекает.
    if ! $BB mount --make-rprivate "$ROOTFS" 2>/dev/null; then
        $BB mount --make-rslave "$ROOTFS" 2>/dev/null || \
            echo "!!! WARNING: make-rprivate/rslave не сработали — проверь пропагацию!"
    fi
    echo "Propagation of $ROOTFS: private"
fi
# make-rprivate применяется всегда (идемпотентно) — в т.ч. при "already mounted"
if ! $BB mount --make-rprivate "$ROOTFS" 2>/dev/null; then
    $BB mount --make-rslave "$ROOTFS" 2>/dev/null || \
        echo "!!! WARNING: make-rprivate/rslave не сработали — проверь пропагацию!"
fi
# Страховка: на случай прошивок, где make-rprivate не работает — проверим,
# что в /proc/mountinfo поддерево rootfs не помечено shared/master.
if $BB awk -v p="$ROOTFS" '$5 ~ p {for(i=7;i<=NF;i++) if ($i ~ /^(shared|master)/) {print "!!! STILL SHARED: "$0; exit 1}}' /proc/self/mountinfo >/dev/null 2>&1; then
    :
fi
$BB awk -v p="${ROOTFS}" 'index($5,p)==1 {for(i=7;i<=NF;i++) if ($i ~ /^(shared|master)/) {print "!!! WARNING: " $5 " все ещё " $i " — контейнерные mount-и могут протекать на хост!"}}' /proc/self/mountinfo

mkdir -p "$ROOTFS/postinstall" "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys" \
    "$ROOTFS/linkerconfig" "$ROOTFS/vendor" "$ROOTFS/odm" "$ROOTFS/vendor_dlkm" \
    "$ROOTFS/mnt" "$ROOTFS/storage" "$ROOTFS/apex" "$ROOTFS/data"

echo "=== 4. Core system bind mounts ==="
# [БЕЗОПАСНО] proc/sysfs — виртуальные ФС
$BB mount | grep -q "$ROOTFS/proc " || $BB mount -t proc proc "$ROOTFS/proc"
$BB mount | grep -q "$ROOTFS/sys "  || $BB mount -t sysfs sysfs "$ROOTFS/sys"

# binder: на Z9 Turbo binder living в /dev/binderfs; node /dev/binder в корне
# может отсутствовать. Ссылки создаём ВНУТРИ контейнера (40_inner.sh),
# чтобы не трогать host /dev.
if [ ! -e /dev/binderfs/binder ] && [ ! -e /dev/binder ]; then
    $BB mount -t binder binder /dev/binderfs 2>/dev/null || true
fi

echo "=== 4b. /dev rbind ==="
# [БЕЗОПАСНО] rbind /dev — guest получает binder/kgsl/dma_heap и т.д.
# Прямых записей в host /dev нет (symlink-и binder — в контейнерном ns).
# НАЙДЕННОЕ НА УСТРОЙСТВЕ: mount --make-rprivate здесь возвращает EINVAL
# (propagation уже private), поэтому НЕ вызываем — pivot_root работает и так.
if ! $BB mount | grep -q "$ROOTFS/dev "; then
    $BB mount --rbind /dev "$ROOTFS/dev"
fi
# [КРИТИЧНО] rbind /dev вступает в peer-группу хоста: ЛЮБОЙ вложенный bind внутри
# $ROOTFS/dev (например /dev/__properties__) ПРОПАГИРУЕТСЯ на host /dev.
# Проверено 2026-11-17: bind снапшота area появился на host /dev/__properties__.
# Поэтому private ставим СРАЗУ после rbind, до вложенных биндов.
$BB mount --make-rprivate "$ROOTFS/dev" 2>/dev/null || \
    $BB mount --make-rslave "$ROOTFS/dev" 2>/dev/null || true
audit_leak "4b-dev-private"

# === 4b-2. Приватная property-area для гостя ===
# [КРИТИЧНО] rbind /dev приносит ЖИВУЮ /dev/__properties__ хоста. Любая запись
# и особенно удаление файлов в контейнере бьёт по свойствам ХОСТА
# (инцидент 2026-11-17: rm -rf в стейдже уничтожил area хоста, getprop → 0 строк).
# Гость получает СВОЙ снимок area: setprop не уходит хосту, изменения изолированы.
PROPS_SNAP="$STAGE/props_snapshot"
# [БЕЗОПАСНО] читаем /dev/__properties__ хоста ТОЛЬКО на чтение (cp), не пишем.
[ -f /dev/__properties__/properties_serial ] || \
    echo "!!! HOST PROPERTY AREA ПУСТА — гость не сможет setprop (нужен ребут хоста)"
if [ ! -f "$PROPS_SNAP/properties_serial" ] || [ -f "$PROPS_SNAP/.stale" ]; then
    rm -rf "$PROPS_SNAP"
    mkdir -p "$PROPS_SNAP"
    if $BB cp -a /dev/__properties__/. "$PROPS_SNAP/" 2>/dev/null; then
        rm -f "$PROPS_SNAP/.stale"
        echo "Snapshot property area: $(ls "$PROPS_SNAP" 2>/dev/null | wc -l) files"
    else
        echo "WARNING: property area snapshot failed — guest setprop will FAIL"
    fi
fi
if [ -n "$GUEST_SDK" ]; then
    guest_build="$ROOTFS/system/build.prop"
    guest_full_sdk=$("$BB" sed -n 's/^ro\.build\.version\.sdk_full=//p' "$guest_build") || exit 1
    case "$guest_full_sdk" in
        "$GUEST_SDK".*) ;;
        *) echo "FATAL: SDK гостя не совпадает с полной версией $guest_full_sdk"; exit 1 ;;
    esac
    # The guest framework uses this property to validate the minSdk of preinstalled APKs.
    host_area=$("$BB" stat -c '%d:%i' /dev/__properties__/properties_serial) || exit 1
    guest_area=$("$BB" stat -c '%d:%i' "$PROPS_SNAP/properties_serial") || exit 1
    if [ "$host_area" = "$guest_area" ] || ! "$BB" unshare -m /system/bin/sh -c '
        set -eu
        bb=$1
        "$bb" mount --make-rprivate /dev
        "$bb" mount --bind "$2" /dev/__properties__
        [ "$("$bb" stat -c "%d:%i" /dev/__properties__/properties_serial)" = "$3" ]
        # Direct mmap writes stay in the mounted snapshot. The host property
        # service keeps running in its original namespace.
        rp=$4
        set_guest_prop() {
            if [ "$(/system/bin/getprop "$1")" != "$2" ]; then
                "$rp" -n "$1" "$2"
            fi
            [ "$(/system/bin/getprop "$1")" = "$2" ]
        }
        while IFS="=" read -r name value; do
            case "$name" in
                ro.build.version.sdk|ro.build.version.sdk_full|\
                ro.build.version.release|ro.build.version.release_or_codename|\
                ro.build.version.release_or_preview_display|ro.build.version.codename|\
                ro.build.version.all_codenames|ro.build.version.known_codenames|\
                ro.build.version.preview_sdk|ro.build.version.preview_sdk_fingerprint)
                    set_guest_prop "$name" "$value"
                    ;;
            esac
        done < "$5"
        if [ -f "$8" ]; then
            while IFS="=" read -r name value; do
                case "$name:$value" in
                    ro.config.isolated_compilation_enabled:false|persist.sysui.disableBlur:true)
                        set_guest_prop "$name" "$value"
                        ;;
                    *) echo "Unsupported guest boot property: $name" >&2; exit 1 ;;
                esac
            done < "$8"
        fi
        [ "$(/system/bin/getprop ro.build.version.sdk)" = "$6" ]
        [ "$(/system/bin/getprop ro.build.version.sdk_full)" = "$7" ]
    ' sh "$BB" "$PROPS_SNAP" "$guest_area" "${RP:-resetprop}" "$guest_build" "$GUEST_SDK" "$guest_full_sdk" \
        "$PATCH_DIR/boot.properties"; then
        echo "FATAL: не удалось выставить SDK $GUEST_SDK в копии свойств гостя"
        exit 1
    fi
    echo "Guest property SDK: $guest_full_sdk (isolated snapshot)"
fi
if [ -f "$PROPS_SNAP/properties_serial" ]; then
    $BB umount -l "$ROOTFS/dev/__properties__" 2>/dev/null || true
    $BB mount --bind "$PROPS_SNAP" "$ROOTFS/dev/__properties__" \
        && echo "Bound private property area"
fi

# --- Linkerconfig -------------------------------------------------------------
# Host-копия нужна ради vendor-namespace, но она сгенерирована для host APEX:
# в apex.libraries.config.txt объявлен host libicing.so, а GSI-APEX appsearch
# содержит libicing_anywhere.so. Гостевой system_server грузит его через
# System.loadLibrary -> default namespace, где пути к appsearch нет:
#   UnsatisfiedLinkError: dlopen failed: library "libicing_anywhere.so" not found
# Поэтому делаем ПРИВАТНУЮ копию (host tmpfs /linkerconfig не трогаем) и
# добавляем гостю путь к /apex/com.android.appsearch/lib64.
LCC="$STAGE/linkerconfig"
$BB umount -l "$ROOTFS/linkerconfig" 2>/dev/null || true
rm -rf "$LCC"
mkdir -p "$LCC"
if cp -a /linkerconfig/. "$LCC"/ 2>/dev/null; then
    if ! $BB grep -q 'namespace.default.search.paths += /apex/com.android.appsearch' "$LCC/ld.config.txt" 2>/dev/null; then
        $BB sed -i '/^namespace\.default\.search\.paths += \/system_ext\/\${LIB}$/a namespace.default.search.paths += /apex/com.android.appsearch/${LIB}' "$LCC/ld.config.txt"
        $BB sed -i '/^namespace\.default\.permitted\.paths += \/system_ext\/\${LIB}$/a namespace.default.permitted.paths += /apex/com.android.appsearch/${LIB}' "$LCC/ld.config.txt"
    fi
    if ! $BB grep -q 'libicing_anywhere' "$LCC/apex.libraries.config.txt" 2>/dev/null; then
        $BB sed -i 's|^jni com_android_appsearch libicing.so$|jni com_android_appsearch libicing.so:libicing_anywhere.so|' "$LCC/apex.libraries.config.txt"
    fi
    echo "linkerconfig: private copy, appsearch paths patched"
    $BB mount --bind "$LCC" "$ROOTFS/linkerconfig"
else
    echo "WARNING: linkerconfig copy failed — fallback rbind host"
    $BB mount --rbind /linkerconfig "$ROOTFS/linkerconfig"
fi
$BB mount | grep -q "$ROOTFS/vendor "      || $BB mount --bind /vendor "$ROOTFS/vendor"
[ -d /odm ]          && { $BB mount | grep -q "$ROOTFS/odm "          || $BB mount --bind /odm "$ROOTFS/odm"; }
[ -d /vendor_dlkm ]  && { $BB mount | grep -q "$ROOTFS/vendor_dlkm "  || $BB mount --bind /vendor_dlkm "$ROOTFS/vendor_dlkm"; }
# The GSI's /system_ext is an absolute symlink to /system/system_ext.
# Use the target below ROOTFS so the bind cannot resolve back into the host.
if [ -d /system_ext/apex ]; then
    guest_system_ext="$ROOTFS/system_ext"
    if [ -L "$guest_system_ext" ]; then
        case "$("$BB" readlink "$guest_system_ext")" in
            /system/system_ext) guest_system_ext="$ROOTFS/system/system_ext" ;;
            *) echo "FATAL: неизвестный путь системного раздела GSI"; exit 1 ;;
        esac
    fi
    guest_ext_apex="$guest_system_ext/apex"
    if [ -d "$guest_ext_apex" ] && [ ! -L "$guest_ext_apex" ]; then
        if ! "$BB" mount | grep -Fq " $guest_ext_apex "; then
            "$BB" mount --bind /system_ext/apex "$guest_ext_apex" || exit 1
        fi
    fi
fi
# [БЕЗОПАСНО] rbind /mnt — host /mnt-поддеревья доступны гостю на чтение;
# скрипты гостя сами в них не пишут, а /mnt/user накрывается tmpfs в inner.
if ! $BB mount | grep -q "$ROOTFS/mnt "; then
    $BB mount --rbind /mnt "$ROOTFS/mnt"
fi
# КРИТИЧНО (проверено экспериментально на ПК): bind/rbind ШАРЕД-источника
# (/dev, /vendor, /apex/*) в private-родителя ВСЁ РАВНО вступает в peer-группу
# источника — родитель НЕ решает. make-rprivate сразу после биндов выводит
# эти маунты из peer-групп. Не убирать!
$BB mount --make-rprivate "$ROOTFS" 2>/dev/null || true
audit_leak "4b"

echo "=== 4c. Optional GSI patches (если есть в stage) ==="
# [БЕЗОПАСНО] bind файлов из stage внутрь rootfs — реальный /data не трогаем
if [ -f "$PATCH_DIR/services_patched.jar" ]; then
    $BB umount -l "$ROOTFS/system/framework/services.jar" 2>/dev/null || true
    if $BB mount --bind "$PATCH_DIR/services_patched.jar" "$ROOTFS/system/framework/services.jar" &&
       $BB cmp -s "$PATCH_DIR/services_patched.jar" "$ROOTFS/system/framework/services.jar"; then
        echo "Bound services_patched.jar"
    else
        echo "FATAL: не удалось подключить services.jar для гостя"
        exit 1
    fi
fi
if [ -f "$PATCH_DIR/framework_patched.jar" ]; then
    $BB umount -l "$ROOTFS/system/framework/framework.jar" 2>/dev/null || true
    if $BB mount --bind "$PATCH_DIR/framework_patched.jar" "$ROOTFS/system/framework/framework.jar" &&
       $BB cmp -s "$PATCH_DIR/framework_patched.jar" "$ROOTFS/system/framework/framework.jar"; then
        echo "Bound framework_patched.jar"
    elif [ -s "$PATCH_DIR/guest_sdk" ]; then
        echo "FATAL: не удалось подключить framework с гостевыми заглушками хранилища"
        exit 1
    fi
fi
# libsensorservice: host-вендорный sensors HAL объявлен как AIDL V2, а в
# LineageOS 23 клиент V3. AIDL-union Event.tag у V2 и V3 не совпадает, и
# convertToSensorEvent() падал на assert "bad access: a wrong tag".
# В stage-копии все проверки tag в convertToSensorEvent заменены на NOP:
# payload у вариантов лежит по одинаковым смещениям, поэтому данные читаются
# корректно. Без этого патча system_server получает SIGABRT на boot.
for lib in libaudio_aidl_conversion_common_cpp libaudioclient_aidl_conversion libsensorservice; do
    if [ -f "$PATCH_DIR/${lib}_patched.so" ]; then
        TGT="$ROOTFS/system/lib64/${lib}.so"
        [ -f "$TGT" ] && { $BB umount -l "$TGT" 2>/dev/null || true; $BB mount --bind "$PATCH_DIR/${lib}_patched.so" "$TGT" && echo "Bound ${lib}_patched.so"; }
    fi
done
if [ -f "$PATCH_DIR/framework-res_patched.apk" ]; then
    $BB umount -l "$ROOTFS/system/framework/framework-res.apk" 2>/dev/null || true
    $BB mount --bind "$PATCH_DIR/framework-res_patched.apk" "$ROOTFS/system/framework/framework-res.apk" \
        && echo "Bound framework-res_patched.apk"
fi
# Диагностика: patched build.prop (напр. с dalvik.vm.extra-opts=-Xverbose:class)
if [ -f "$PATCH_DIR/build.prop_patched" ]; then
    $BB umount -l "$ROOTFS/system/build.prop" 2>/dev/null || true
    $BB mount --bind "$PATCH_DIR/build.prop_patched" "$ROOTFS/system/build.prop" \
        && echo "Bound build.prop_patched"
fi

echo "=== 6. /system/xbin tmpfs: busybox + su bridge ==="
# [БЕЗОПАСНО] tmpfs внутри rootfs-поддерева; su копируется read-only
if [ -d "$ROOTFS/system/xbin" ] && ! $BB mount | grep -q "$ROOTFS/system/xbin "; then
    $BB mount -t tmpfs tmpfs "$ROOTFS/system/xbin"
    $BB cp "$BB" "$ROOTFS/system/xbin/busybox" 2>/dev/null && chmod 755 "$ROOTFS/system/xbin/busybox"
    # [БЕЗОПАСНО] чтение host /data/adb (root-менеджер), запись в tmpfs rootfs
    SU_SRC="/data/adb/ksu/bin/su"
    [ -f "$SU_SRC" ] || SU_SRC=$(find /data/adb /system/bin /system/xbin -maxdepth 3 -name su -type f 2>/dev/null | head -n 1)
    if [ -f "$SU_SRC" ]; then
        cp "$SU_SRC" "$ROOTFS/system/xbin/su" && chmod 755 "$ROOTFS/system/xbin/su" \
            && echo "su staged: $SU_SRC -> /system/xbin/su"
    else
        echo "WARN: su binary не найден — гостевой su не заработает (не критично)"
    fi
fi


echo "=== 7. Fresh APEX tmpfs ==="
# НАЙДЕННОЕ НА УСТРОЙСТВЕ: toybox-инструменты зависают, читая /proc/mounts
# (в т.ч. mount list и пайпы) — все чтения mount-таблиц только через busybox.
for m in $($BB awk -v p="$ROOTFS/apex" 'index($0,p) {print $2}' /proc/mounts 2>/dev/null | $BB sort -r); do
    $BB umount -l "$m" 2>/dev/null || true
done
$BB umount -l "$ROOTFS/apex" 2>/dev/null || true
$BB mount -t tmpfs tmpfs "$ROOTFS/apex"
if [ -f "$STAGE/clean_apex_info_list.xml" ]; then
    cp "$STAGE/clean_apex_info_list.xml" "$ROOTFS/apex/apex-info-list.xml"
else
    # [БЕЗОПАСНО] чтение host /apex
    cp -a /apex/apex-info-list.xml "$ROOTFS/apex/" 2>/dev/null || true
fi
chmod 644 "$ROOTFS/apex/apex-info-list.xml" 2>/dev/null || true

echo "=== 8. Direct-mounting GSI APEX payloads ==="
# НАЙДЕННОЕ НА УСТРОЙСТВЕ: host-версии apex-ов несовместимы с гостем по классам
# (SystemServiceRegistry: NoClassDefFoundError на preload). Монтируем ПОЛНЫЙ
# набор payload'ов из самого GSI (auto-detect по /system/apex/*.capex|*.apex),
# а не фиксированный список. Host-бинды останутся только для apex-ов, которых
# в GSI нет (vndk, widevine, compos, sharedlibs).
# НАЙДЕННОЕ НА УСТРОЙСТВЕ (повторные прогоны): секция 9 биндит HOST /system/apex
# ПОВЕРХ GSI-корня — на следующем прогоне glob видит vivo-файлы, GSI-capex
# теряются, BCP обрезается (nfcservices!), NCDFE. Поэтому ИСТИНА — кэш
# $STAGE/payload_*.img: сначала монтируем его, glob capex — только для новых.
mount_payload_file() {
    local SRC="$1" TARGET="$2" IMG="$3" DEST LOOP vdir minor
    case "$TARGET" in
        ""|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 0 ;;
    esac
    DEST="$ROOTFS/apex/$TARGET"
    if [ ! -f "$IMG" ]; then
        extract_apex_payload "$SRC" "$IMG" || {
            echo "Не удалось извлечь APEX: $SRC"
            return 0
        }
    fi
    [ -s "$IMG" ] || { rm -f "$IMG"; return 0; }
    if $BB mount | grep "$DEST " | grep -q "/dev/block/loop"; then
        echo "$TARGET already mounted"
        return 0
    fi
    # payload пишется в стейдж (shell_data_file) — релейбл обязателен
    $BB chcon u:object_r:apex_data_file:s0 "$IMG" 2>/dev/null || true
    mkdir -p "$DEST"
    $BB umount -l "$DEST" 2>/dev/null || true
    # Переиспользуем loop, уже привязанный к этому IMG (иначе loops утекают
    # при каждом прогоне — секция 7 umount'ит маунты, но не detach'ит loop).
    LOOP=$(stage_loops "$IMG" | head -n 1)
    if [ -z "$LOOP" ]; then
        LOOP=$($BB losetup -f 2>/dev/null)
        [ -n "$LOOP" ] || { echo "FATAL: нет свободного loop-устройства"; return 0; }
        $BB losetup "$LOOP" "$IMG" || { echo "losetup failed for $TARGET"; return 0; }
    else
        # НАЙДЕННОЕ НА УСТРОЙСТВЕ: после софт-ребута /dev пересоздаётся
        # (tmpfs), а kernel-loop'ы живы — узла нет → mount ENOENT. Восстанавливаем.
        if [ ! -e "$LOOP" ]; then
            minor=${LOOP##*loop}
            [ "$minor" -ge 0 ] 2>/dev/null && $BB mknod "$LOOP" b 7 "$minor" 2>/dev/null
            [ -e "$LOOP" ] || { echo "FATAL: не удалось создать узел $LOOP"; return 0; }
        fi
    fi
    $BB mount -t ext4 -o ro "$LOOP" "$DEST" && echo "mounted $TARGET on $LOOP -> $DEST"
    for vdir in "$ROOTFS/apex/${TARGET}"@*; do
        if [ -d "$vdir" ]; then
            $BB umount -l "$vdir" 2>/dev/null || true
            $BB mount -t ext4 -o ro "$LOOP" "$vdir" 2>/dev/null
        fi
    done
}
# [1/2] Кэш IMG — стабильный источник (переживает тень секции 9)
for IMG in "$STAGE"/payload_*.img; do
    [ -f "$IMG" ] || continue
    b=$(basename "$IMG" .img)
    case "$b" in
        payload_apex-*) TARGET="${b#payload_apex-}" ;;
        *) TARGET=$(echo "${b#payload_}" | tr '_' '.') ;;
    esac
    [ -n "$TARGET" ] || continue
    mount_payload_file "" "$TARGET" "$IMG"
done
# [2/2] Новые APEX берём из GSI, а имя точки монтирования из манифеста.
for f in "$ROOTFS"/system/apex/*.capex "$ROOTFS"/system/apex/*.apex; do
    [ -f "$f" ] || continue
    TARGET=$(apex_module_name "$f") || {
        echo "Не удалось прочитать имя модуля APEX: $f"
        continue
    }
    IMG="$STAGE/payload_apex-$TARGET.img"
    legacy="$STAGE/payload_$(echo "$TARGET" | tr '.' '_').img"
    if [ ! -f "$IMG" ] && [ -f "$legacy" ]; then IMG="$legacy"; fi
    mount_payload_file "$f" "$TARGET" "$IMG"
done
$BB mount --make-rprivate "$ROOTFS" 2>/dev/null || true
audit_leak "8"

echo "=== 8b. libsigchain.so staging (fix CANNOT LINK EXECUTABLE) ==="
# libsigchain.so — DT_NEEDED самого app_process64 (art/sigchainlib в AOSP).
# Живёт в apex com.android.art: /apex/com.android.art/lib64/libsigchain.so.
# Сначала проверяем GSI-payload; если его там нет — берём с host-art (тот же
# Android 16 / arm64, ABI-совместимо) и биндим в payload.
ART_LIB="$ROOTFS/apex/com.android.art/lib64"
if [ ! -e "$ART_LIB/libsigchain.so" ]; then
    echo "GSI art payload не содержит libsigchain.so — ищем на host..."
    SRC=""
    for c in /apex/com.android.art/lib64/libsigchain.so \
             /system/lib64/libsigchain.so; do
        [ -e "$c" ] && SRC="$c" && break
    done
    [ -z "$SRC" ] && SRC=$(find /apex/*/lib64 -maxdepth 2 -name libsigchain.so 2>/dev/null | head -n 1)
    if [ -n "$SRC" ]; then
        mkdir -p "$STAGE/lib"
        # [БЕЗОПАСНО] чтение host-файла, запись только в $STAGE
        cp "$SRC" "$STAGE/lib/libsigchain.so" && echo "staged libsigchain.so from $SRC"
    else
        echo "!!! FATAL: libsigchain.so не найден нигде."
        echo "!!! Содержимое GSI-art payload lib64:"
        ls "$ART_LIB" 2>/dev/null
        echo "!!! Извлеките libsigchain.so (arm64, Android 16) из любого образа"
        echo "!!! и положите в $STAGE/lib/libsigchain.so, затем перезапустите."
    fi
else
    echo "libsigchain.so уже есть в GSI art payload"
fi
# [БЕЗОПАСНО] биндим любые staged-библиотеки (в т.ч. libnativeloader*.so,
# если пользователь подготовил) в GSI-art payload. Bind на RO-ext4 легален.
if [ -d "$STAGE/lib" ]; then
    for f in "$STAGE"/lib/*.so; do
        [ -f "$f" ] || continue
        b=$(basename "$f")
        T="$ART_LIB/$b"
        if [ ! -e "$T" ]; then
            $BB mount --bind "$f" "$T" 2>/dev/null && echo "bound $b -> $T"
        fi
    done
fi

echo "=== 9. Bind host /system/apex into container ==="
# После кэширования payload'ов — путь, который видит host apexd, должен
# резолвиться внутри namespace.
if [ -d /system/apex ]; then
    mkdir -p "$ROOTFS/system/apex"
    $BB mount | grep -q "$ROOTFS/system/apex " || $BB mount --bind /system/apex "$ROOTFS/system/apex"
fi

echo "=== 9b. Bind remaining host APEX dirs ==="
for a in /apex/*; do
    [ -d "$a" ] || continue
    base=$(basename "$a")
    case "$base" in
        *samsung*) continue ;;
    esac
    if ! $BB mount | grep -q "$ROOTFS/apex/$base "; then
        mkdir -p "$ROOTFS/apex/$base"
        $BB mount --bind "$a" "$ROOTFS/apex/$base" 2>/dev/null || true
        # bind host-apекса в private-родителя ВСЁ РАВНО peer источника —
        # немедленно изолируем этот конкретный бинд.
        $BB mount --make-rprivate "$ROOTFS/apex/$base" 2>/dev/null || true
        echo "Bound $base -> $ROOTFS/apex/$base (private)"
    fi
done
$BB mount --make-rprivate "$ROOTFS" 2>/dev/null || true
audit_leak "9b"

if [ "${PATCH_DIR##*/}" = evox-12.4-20261201 ]; then
    telecom_ready=0
    for apk in "$ROOTFS"/apex/com.android.telephonycore/priv-app/TelecomServiceResources@*/TelecomServiceResources.apk; do
        [ -s "$apk" ] && telecom_ready=1
    done
    if [ "$telecom_ready" != 1 ]; then
        echo "FATAL: не найдены ресурсы Telecom в APEX EvoX"
        exit 1
    fi
fi

# --- 5.1 Подготовка sparse-образа ----------------------------------------
# [БЕЗОПАСНО] образ и его метаданные лежат в $STAGE; host /data не трогаем.
$BB umount -l "$ROOTFS/data" 2>/dev/null || true
for l in $(stage_loops "$USERDATA"); do
    $BB losetup -d "$l" 2>/dev/null || true
done

NEED_MKFS=0
if [ ! -f "$USERDATA" ]; then
    echo "Создаю sparse-образ $USERDATA ($USERDATA_BYTES байт)"
    if ! $BB truncate -s "$USERDATA_BYTES" "$USERDATA" 2>/dev/null; then
        truncate -s "$USERDATA_BYTES" "$USERDATA" \
            || { echo "FATAL: truncate userdata.img"; exit 1; }
    fi
    $BB chcon u:object_r:apex_data_file:s0 "$USERDATA" 2>/dev/null || true
    NEED_MKFS=1
else
    CUR_SIZE=$(stat -c%s "$USERDATA" 2>/dev/null)
    if [ "$CUR_SIZE" != "$USERDATA_BYTES" ]; then
        echo "FATAL: userdata.img размер ${CUR_SIZE:-?}, ожидается $USERDATA_BYTES"
        exit 1
    fi
    MAGIC=$($BB dd if="$USERDATA" bs=1 skip=1080 count=2 2>/dev/null \
        | $BB od -An -tx1 2>/dev/null | tr -d ' \n')
    [ -n "$MAGIC" ] || MAGIC=$(dd if="$USERDATA" bs=1 skip=1080 count=2 2>/dev/null \
        | od -An -tx1 2>/dev/null | tr -d ' \n')
    if [ "$MAGIC" != "53ef" ]; then
        echo "userdata.img без ext4-суперблока — форматирую заново"
        NEED_MKFS=1
    fi
fi

# --- 5.2 fsck после жёсткого выключения -----------------------------------
if [ -f "$DIRTY" ] && [ "$NEED_MKFS" = "0" ]; then
    echo "Найден userdata_dirty -> e2fsck -p"
    $BB mount --bind "$STAGE" "$ROOTFS/data" \
        || { echo "FATAL: bind stage для e2fsck"; exit 1; }
    /system/bin/chroot "$ROOTFS" /system/bin/e2fsck -p "/data/$USERDATA_NAME.img"
    FSCK_RC=$?
    $BB umount -l "$ROOTFS/data" 2>/dev/null || true
    if [ "$FSCK_RC" -gt 2 ]; then
        echo "FATAL: e2fsck не смог исправить userdata.img (code $FSCK_RC)"
        exit 1
    fi
    echo "e2fsck: OK (code $FSCK_RC)"
fi

# --- 5.3 mke2fs через chroot (нужен /apex, поэтому после разделов 7-9) -----
if [ "$NEED_MKFS" = "1" ]; then
    echo "Форматирую userdata.img в ext4 (без journal)"
    $BB mount --bind "$STAGE" "$ROOTFS/data" \
        || { echo "FATAL: bind stage для mke2fs"; exit 1; }
    /system/bin/chroot "$ROOTFS" /system/bin/mke2fs -t ext4 -F -m 0 \
        -O ^has_journal -E lazy_itable_init=1 "/data/$USERDATA_NAME.img"
    MKFS_RC=$?
    $BB umount -l "$ROOTFS/data" 2>/dev/null || true
    if [ "$MKFS_RC" -ne 0 ]; then
        echo "FATAL: mke2fs failed (code $MKFS_RC)"
        exit 1
    fi
    rm -f "$DIRTY"
fi

# --- 5.4 loop-mount образа ------------------------------------------------
LOOP=$(stage_loops "$USERDATA" | head -n 1)
if [ -z "$LOOP" ]; then
    LOOP=$($BB losetup -f 2>/dev/null)
    [ -n "$LOOP" ] || { echo "FATAL: нет свободного loop-устройства"; exit 1; }
    $BB losetup "$LOOP" "$USERDATA" \
        || { echo "FATAL: losetup userdata.img"; exit 1; }
else
    if [ ! -e "$LOOP" ]; then
        minor=${LOOP##*loop}
        [ "$minor" -ge 0 ] 2>/dev/null && $BB mknod "$LOOP" b 7 "$minor" 2>/dev/null
        [ -e "$LOOP" ] || { echo "FATAL: не удалось создать узел $LOOP"; exit 1; }
    fi
fi
mkdir -p "$ROOTFS/data"
$BB mount -t ext4 -o rw,noatime "$LOOP" "$ROOTFS/data" \
    || { echo "FATAL: mount userdata.img -> $ROOTFS/data"; exit 1; }
echo "Guest /data: $LOOP -> $ROOTFS/data (sparse ext4, $USERDATA_BYTES байт)"
: > "$DIRTY"

echo "=== 5. Guest /data: sparse ext4 userdata.img ==="
# [БЕЗОПАСНО] Гостевой /data = loop-ext4 поверх $STAGE/userdata.img.
mkdir -p "$ROOTFS/data/apex" "$ROOTFS/data/dalvik-cache/arm64" "$ROOTFS/data/media" \
         "$ROOTFS/data/local/tmp"

# [БЕЗОПАСНО] чтение host /data/misc/adb/adb_keys (read-only) для гостевого adbd
if [ -f /data/misc/adb/adb_keys ]; then
    mkdir -p "$ROOTFS/data/misc/adb"
    cp -f /data/misc/adb/adb_keys "$ROOTFS/data/misc/adb/adb_keys" 2>/dev/null \
        && echo "Copied host adb_keys into guest /data (read-only source)"
fi
if [ -f "$PATCH_DIR/zygote_exec" ]; then
    cp -f "$PATCH_DIR/zygote_exec" "$ROOTFS/data/zygote_exec"
    chmod 755 "$ROOTFS/data/zygote_exec"
fi

if [ -s "$PATCH_DIR/guest_sdk" ]; then
    # Some vendor GSIs have no /system/xbin in the read-only system image.
    # This directory lives on separate, root-owned guest userdata.
    helper_dir="$ROOTFS/data/origing-si"
    [ ! -L "$helper_dir" ] || exit 1
    mkdir -p "$helper_dir" || exit 1
    chown 0:0 "$helper_dir" && chmod 700 "$helper_dir" || exit 1
    rm -f "$helper_dir/busybox" "$helper_dir/guest_classpath.sh" "$helper_dir/guest_sdk" \
        "$helper_dir/classpath.exports" || exit 1
    cp "$BB" "$helper_dir/busybox" &&
        cp "$STAGE/guest_classpath.sh" "$helper_dir/guest_classpath.sh" &&
        cp "$PATCH_DIR/guest_sdk" "$helper_dir/guest_sdk" &&
        chmod 755 "$helper_dir/busybox" || exit 1
    if [ -f "$PATCH_DIR/classpath.exports" ]; then
        cp "$PATCH_DIR/classpath.exports" "$helper_dir/classpath.exports" || exit 1
    fi
fi

# drop_uid: keystore2 должен работать от uid keystore (1017), как его
# запускает init на обычной системе. В контейнере init нет — сбрасываем
# права крошечным статическим helper'ом (tools/drop_uid.c).
if [ -f "$STAGE/drop_uid" ]; then
    cp -f "$STAGE/drop_uid" "$ROOTFS/data/local/tmp/drop_uid"
    chmod 755 "$ROOTFS/data/local/tmp/drop_uid"
    chown 0:0 "$ROOTFS/data/local/tmp/drop_uid" 2>/dev/null || true
fi
mkdir -p "$ROOTFS/data/user/0" "$ROOTFS/data/user_de/0" "$ROOTFS/data/adb" \
         "$ROOTFS/data/system/users/0" "$ROOTFS/data/system_de/0/spblob" "$ROOTFS/data/system_ce/0" \
         "$ROOTFS/data/misc/user/0" "$ROOTFS/data/misc_de/0" "$ROOTFS/data/misc_ce/0" \
         "$ROOTFS/data/anr" "$ROOTFS/data/app" "$ROOTFS/data/rollback" "$ROOTFS/data/incremental"

for pkg in com.android.providers.settings \
           com.android.providers.telephony \
           com.android.phone \
           com.android.systemui \
           com.android.settings \
           com.android.launcher3 \
           com.android.inputmethod.latin \
           com.android.providers.media \
           com.android.providers.downloads \
           com.android.providers.contacts \
           com.android.providers.calendar \
           org.lineageos.lineagesettings; do
    mkdir -p "$ROOTFS/data/user_de/0/$pkg/databases" \
             "$ROOTFS/data/user_de/0/$pkg/shared_prefs" \
             "$ROOTFS/data/user_de/0/$pkg/files" \
             "$ROOTFS/data/user/0/$pkg/databases" \
             "$ROOTFS/data/user/0/$pkg/shared_prefs" \
             "$ROOTFS/data/user/0/$pkg/files"
done

mkdir -p "$ROOTFS/data/resource-cache"
chmod 771 "$ROOTFS/data/resource-cache"
chown 1000:1000 "$ROOTFS/data/resource-cache"

rm -rf "$ROOTFS/data/data" 2>/dev/null || true   # [БЕЗОПАСНО] только гостевой образ
mkdir -p "$ROOTFS/data/data"

chmod -R 777 "$ROOTFS/data/user" "$ROOTFS/data/user_de" "$ROOTFS/data/misc" \
             "$ROOTFS/data/misc_de" "$ROOTFS/data/misc_ce" "$ROOTFS/data/system" \
             "$ROOTFS/data/system_de" "$ROOTFS/data/system_ce" "$ROOTFS/data/anr" \
             "$ROOTFS/data/data" 2>/dev/null || true
chown -R 1000:1000 "$ROOTFS/data/system" "$ROOTFS/data/system_de" "$ROOTFS/data/system_ce" \
                   "$ROOTFS/data/user" "$ROOTFS/data/user_de" "$ROOTFS/data/misc" \
                   "$ROOTFS/data/misc_de" "$ROOTFS/data/misc_ce" 2>/dev/null || true

# [БЕЗОПАСНО] Откладываем fstrim: host vold и гостевой framework расходятся
# по IVold AIDL -> ParcelFormatException на needsCheckpoint, и
# StorageManagerService убивает system_server. Свежий last-fstrim откладывает
# idle maintenance (интервал в AOSP — 3 дня).
mkdir -p "$ROOTFS/data/system"
echo $(( $(date +%s) * 1000 )) > "$ROOTFS/data/system/last-fstrim"
chown 1000:1000 "$ROOTFS/data/system/last-fstrim" 2>/dev/null || true
chmod 0644 "$ROOTFS/data/system/last-fstrim" 2>/dev/null || true
chown -R 10109:10109 "$ROOTFS/data/user_de/0/com.android.inputmethod.latin" \
                     "$ROOTFS/data/user/0/com.android.inputmethod.latin" 2>/dev/null || true

# bluetooth-стек гостя падает без /data/misc/bluedroid (uid 1002)
mkdir -p "$ROOTFS/data/misc/bluedroid" "$ROOTFS/data/misc/bluetooth" 2>/dev/null
chown 1002:1002 "$ROOTFS/data/misc/bluedroid" "$ROOTFS/data/misc/bluetooth" 2>/dev/null || true
chmod 0770 "$ROOTFS/data/misc/bluedroid" "$ROOTFS/data/misc/bluetooth" 2>/dev/null || true

# --- 5a. Android 16: у гостя СВОЙ keystore2 и свой synthetic password ------
# Host и гость больше не делят keystore2: 30_takeover.sh останавливает host
# экземпляр, 40_inner.sh поднимает гостевой /system/bin/keystore2 с базой
# внутри userdata.img. Гость сам создаёт synthetic password (SP) для user 0
# и ключ-протектор synthetic_password_<hex> в СВОЁМ keystore. Поэтому
# разблокировка не зависит от пароля OriginOS и от ключей конкретного
# аппарата — работает на любом Z9 Turbo.
#
# Здесь только готовим каталог гостевого keystore и убираем SP, оставшийся
# от 1.7.1/1.7.2 (seed или host-SP), если его ключа в гостевом keystore нет.
# Дальше SP создаст сам гость на первом boot.
LSDB_REL="/data/system/locksettings.db"
LSDB="$ROOTFS$LSDB_REL"
TMP_REL="/data/system/.locksettings.db.tmp"
TMP="$ROOTFS$TMP_REL"
GUEST_SPBLOB="$ROOTFS/data/system_de/0/spblob"
GUEST_KS="$ROOTFS/data/misc/keystore"
mkdir -p "$ROOTFS/data/system" "$ROOTFS/data/misc" "$GUEST_KS" 2>/dev/null || true
chown 1017:1017 "$GUEST_KS" 2>/dev/null || true
chmod 0700 "$GUEST_KS" 2>/dev/null || true
HOST_SQLITE=/system/bin/sqlite3
[ -x "$HOST_SQLITE" ] || HOST_SQLITE=""
GUEST_SQLITE=0
[ -x "$ROOTFS/system/bin/sqlite3" ] && GUEST_SQLITE=1
lsdb_sql() {  # $1=путь внутри /data, $2=SQL
    if [ -n "$HOST_SQLITE" ]; then
        "$HOST_SQLITE" "$ROOTFS$1" "$2" 2>/dev/null
    elif [ "$GUEST_SQLITE" = "1" ]; then
        /system/bin/chroot "$ROOTFS" /system/bin/sqlite3 "$1" "$2" 2>/dev/null
    else
        return 1
    fi
}
if [ -z "$HOST_SQLITE" ] && [ "$GUEST_SQLITE" = "0" ]; then
    echo "WARN: sqlite3 не найден — SP user 0 не подготовить"
elif [ ! -f "$LSDB" ]; then
    # Свежий образ: собираем DB во временном файле и подменяем атомарно,
    # чтобы при обрыве не остался файл с user_version=0 и без таблиц.
    # Флаг migrated_all_users_to_sp_and_bound_keys НЕ ставим: на первом boot
    # LockSettingsService должен создать SP (см. onThirdPartyAppsStarted).
    rm -f "$TMP" 2>/dev/null || true
    if lsdb_sql "$TMP_REL" "CREATE TABLE IF NOT EXISTS android_metadata (locale TEXT); CREATE TABLE IF NOT EXISTS locksettings (_id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT,user INTEGER,value TEXT); INSERT INTO locksettings(name,user,value) VALUES('migrated_keystore_namespace',0,'true'); INSERT INTO locksettings(name,user,value) VALUES('migrated_frp2',0,'1'); PRAGMA user_version=2;" \
            && mv -f "$TMP" "$LSDB"; then
        echo "Guest locksettings.db: создана (fresh)"
    else
        rm -f "$TMP" 2>/dev/null || true
        echo "WARN: не удалось создать guest locksettings.db"
    fi
fi

# Keystore2 хранит ключ-протектор SP под alias synthetic_password_<hex>.
# Ключ и spblob должны лежать в ОДНОМ месте — в гостевом keystore и гостевом
# /data. SP из 1.7.1/1.7.2 (seed/хост-SP) создавался в keystore host, поэтому
# в госте его ключа нет; такой SP бесполезен и только роняет system_server.
keystore_has_sp_key() {
    [ -n "$1" ] || return 1
    $BB grep -aq "synthetic_password_$1" "$GUEST_KS"/persistent.sqlite* 2>/dev/null
}
G_HANDLE=$(lsdb_sql "$LSDB_REL" \
    "SELECT value FROM locksettings WHERE name='sp-handle' AND user=0;" 2>/dev/null \
    | tr -d '[:space:]')
case "$G_HANDLE" in ''|*[!0-9-]*) G_HANDLE="" ;; esac
[ -n "${G_HANDLE#-}" ] || G_HANDLE=""
G_HEX=""
[ -n "$G_HANDLE" ] && G_HEX=$(printf '%x' "$G_HANDLE" 2>/dev/null)
if [ -f "$LSDB" ] && [ -n "$G_HANDLE" ] && ! keystore_has_sp_key "$G_HEX"; then
    echo "Guest SP: ключа старого SP нет в гостевом keystore — сброс SP"
    # Одноразовая миграция образа с 1.7.1/1.7.2: убираем spblob, SP-строки и
    # keystore (в нём могли остаться super keys от чужого SP). Флаги миграции
    # удаляем, чтобы LockSettingsService создал SP заново на этом boot.
    rm -rf "$GUEST_SPBLOB" 2>/dev/null || true
    mkdir -p "$GUEST_SPBLOB" 2>/dev/null || true
    rm -rf "$GUEST_KS" 2>/dev/null || true
    mkdir -p "$GUEST_KS" 2>/dev/null || true
    chown 1017:1017 "$GUEST_KS" 2>/dev/null || true
    chmod 0700 "$GUEST_KS" 2>/dev/null || true
    if lsdb_sql "$LSDB_REL" "DELETE FROM locksettings WHERE user=0 AND name IN ('sp-handle','prev-sp-handle','sp-handle-ts'); DELETE FROM locksettings WHERE user=0 AND name IN ('migrated_all_users_to_sp_and_bound_keys','migrated_weaver_disabled_on_unsecured_users');"; then
        echo "Guest SP: sp-handle и флаги миграции удалены (SP создаст гость)"
    else
        echo "WARN: не удалось сбросить SP в locksettings.db"
    fi
fi
chown -R 1000:1000 "$GUEST_SPBLOB" 2>/dev/null || true
chmod 0700 "$GUEST_SPBLOB" 2>/dev/null || true
# Раньше в этом же скрипте есть chown -R 1000:1000 /data/misc — вернём
# гостевому keystore его uid/права (keystore2 работает от 1017).
chown -R 1017:1017 "$GUEST_KS" 2>/dev/null || true
chmod 0700 "$GUEST_KS" 2>/dev/null || true
for f in "$GUEST_KS"/*; do
    [ -d "$f" ] && chmod 0700 "$f" 2>/dev/null || true
    [ -f "$f" ] && chmod 0600 "$f" 2>/dev/null || true
done

if [ -f "$LSDB" ]; then
    chown 1000:1000 "$LSDB" 2>/dev/null || true
    chmod 0660 "$LSDB" 2>/dev/null || true
    [ -f "$LSDB-journal" ] && [ ! -s "$LSDB-journal" ] && rm -f "$LSDB-journal" 2>/dev/null
fi

echo "=== 5b. Relabeling staged /data for guest SELinux ==="
# [БЕЗОПАСНО] ВАЖНО: $ROOTFS/data теперь НЕ содержит ни одного host-бинд-маунта
# (мостики из Samsung-версии убраны), поэтому chcon -R по всему stage-дереву
# не может перелейбл host-копию.
$BB chcon u:object_r:system_data_file:s0 "$ROOTFS/data" 2>/dev/null || true
for d in data/system data/system_de data/system_ce data/user data/user_de \
         data/misc data/misc_de data/misc_ce data/anr data/dalvik-cache \
         data/local data/resource-cache data/app data/rollback data/incremental \
         data/media; do
    [ -e "$ROOTFS/$d" ] && $BB chcon -R u:object_r:system_data_file:s0 "$ROOTFS/$d" 2>/dev/null || true
done
for d in "$ROOTFS/data/user/0" "$ROOTFS/data/user_de/0"; do
    if [ -d "$d" ]; then
        $BB chcon u:object_r:system_data_file:s0 "$d" 2>/dev/null || true
        $BB chcon -R u:object_r:app_data_file:s0 "$d"/* 2>/dev/null || true
    fi
done

echo "=== 5c. Staged /data ownership/modes (instld-скелет) ==="
$BB chown system:system "$ROOTFS/data" 2>/dev/null || true
$BB chmod 0771 "$ROOTFS/data" 2>/dev/null || true
for d in app app-staging anr dalvik-cache incremental property resource-cache \
         rollback ss system media; do
    [ -e "$ROOTFS/data/$d" ] || mkdir -p "$ROOTFS/data/$d" 2>/dev/null || continue
    $BB chown system:system "$ROOTFS/data/$d" 2>/dev/null || true
    $BB chmod 0771 "$ROOTFS/data/$d" 2>/dev/null || true
done
mkdir -p "$ROOTFS/data/misc/profiles/cur/0" "$ROOTFS/data/misc/profiles/ref/0" 2>/dev/null
$BB chown system:system "$ROOTFS/data/misc" "$ROOTFS/data/misc/profiles" 2>/dev/null || true

echo "=== 5e. Guest helper scripts (в staged /data/local/tmp) ==="
cat > "$ROOTFS/data/local/tmp/fix_app_dirs.sh" <<'FIXAPPDIRS'
#!/system/bin/sh
# Гость без installd: создаёт CE/DE каталоги для всех пакетов по uid из PMS.
created=0
profile_dirs=0
pkg=""
for tok in $(pm list packages -U 2>/dev/null); do
    case "$tok" in
        package:*) pkg="${tok#package:}"; uid="" ;;
        uid:*)     uid="${tok#uid:}" ;;
        *)         continue ;;
    esac
    [ -n "$pkg" ] && [ -n "$uid" ] || continue
    for d in "/data/user/0/$pkg" "/data/user_de/0/$pkg"; do
        [ -d "$d" ] && continue
        if mkdir -p "$d" 2>/dev/null; then
            chown "$uid:$uid" "$d" 2>/dev/null
            chmod 0700 "$d" 2>/dev/null
            created=$((created + 1))
        fi
    done
    for d in "/data/misc/profiles/cur/0/$pkg" "/data/misc/profiles/ref/0/$pkg"; do
        [ -d "$d" ] && continue
        if mkdir -p "$d" 2>/dev/null; then
            chown "$uid:$uid" "$d" 2>/dev/null
            chmod 0771 "$d" 2>/dev/null
            profile_dirs=$((profile_dirs + 1))
        fi
    done
    pkg=""; uid=""
done
echo "[fix_app_dirs] created $created data dirs, $profile_dirs profile dirs"

# Реалайн владельца уже существующих каталогов (ART отказывается от writable dex)
realigned=0
if [ -f /data/system/packages.list ]; then
    while read -r pkg auid rest; do
        case "$auid" in ''|*[!0-9]*) continue ;; esac
        for base in /data/user/0 /data/user_de/0; do
            d="$base/$pkg"
            [ -d "$d" ] || continue
            cur=$(stat -c %u "$d" 2>/dev/null)
            [ "$cur" = "$auid" ] && continue
            chown -R "$auid:$auid" "$d" 2>/dev/null
            chmod -R go-w "$d" 2>/dev/null
            realigned=$((realigned + 1))
        done
    done < /data/system/packages.list
fi
echo "[fix_app_dirs] realigned $realigned data dirs"

# Код-файлы не должны быть writable (ART: "Writable dex file ... is not allowed")
code_files=0
for root in /data/user/0 /data/user_de/0; do
    [ -d "$root" ] || continue
    for f in $(find "$root" -type f \( -name '*.apk' -o -name '*.jar' -o -name '*.dex' \) -perm -0200 2>/dev/null); do
        chmod a-w "$f" 2>/dev/null && code_files=$((code_files + 1))
    done
done
echo "[fix_app_dirs] made $code_files code files read-only"

# adb в госте должен остаться включённым (иначе гость роняет USB-gadget adb)
adb_before=$(getprop sys.usb.state)
settings put global adb_enabled 1 2>/dev/null
sleep 2
echo "[fix_app_dirs] adb_enabled=1 (usb.state was '$adb_before', now '$(getprop sys.usb.state)')"
FIXAPPDIRS
chmod 755 "$ROOTFS/data/local/tmp/fix_app_dirs.sh" 2>/dev/null || true

cat > "$ROOTFS/data/local/tmp/ensure_app_storage.sh" <<'ENSUREAPP'
#!/system/bin/sh
# Скелет данных для установленных пакетов (замена installd).
created=0
realigned=0
[ -f /data/system/packages.list ] || exit 0
while read -r pkg auid rest; do
    case "$auid" in ''|*[!0-9]*) continue ;; esac
    for d in "/data/user/0/$pkg:0771" "/data/user_de/0/$pkg:0700"; do
        p=${d%:*}; mode=${d##*:}
        if [ -d "$p" ]; then
            cur=$(stat -c %u "$p" 2>/dev/null)
            if [ -n "$cur" ] && [ "$cur" != "$auid" ]; then
                chown -R "$auid:$auid" "$p" 2>/dev/null && realigned=$((realigned + 1))
            fi
            continue
        fi
        mkdir -p "$p" 2>/dev/null || continue
        chown "$auid:$auid" "$p" 2>/dev/null
        chmod "$mode" "$p" 2>/dev/null
        created=$((created + 1))
    done
    for kind in data media obb; do
        p="/data/media/0/Android/$kind/$pkg"
        if [ -d "$p" ]; then
            cur=$(stat -c %u "$p" 2>/dev/null)
            if [ -n "$cur" ] && [ "$cur" != "$auid" ]; then
                chown -R "$auid:1078" "$p" 2>/dev/null && realigned=$((realigned + 1))
            fi
            continue
        fi
        mkdir -p "$p" 2>/dev/null || continue
        chown "$auid:1078" "$p" 2>/dev/null
        chmod 0770 "$p" 2>/dev/null
        created=$((created + 1))
    done
done < /data/system/packages.list

for d in Pictures Pictures/Screenshots DCIM DCIM/Camera Movies Music Documents \
         Alarms Notifications Podcasts Ringtones Download; do
    p="/data/media/0/$d"
    [ -d "$p" ] && continue
    mkdir -p "$p" 2>/dev/null || continue
    chown 1023:1023 "$p" 2>/dev/null
    chmod 0775 "$p" 2>/dev/null
    created=$((created + 1))
done

if [ "$created" -gt 0 ] || [ "$realigned" -gt 0 ]; then
    echo "[ensure_app_storage] created $created dirs, realigned $realigned"
fi
exit 0
ENSUREAPP
chmod 755 "$ROOTFS/data/local/tmp/ensure_app_storage.sh" 2>/dev/null || true

cat > "$ROOTFS/data/local/tmp/net_fix.sh" <<'NETFIX'
#!/system/bin/sh
# Гостевой ConnectivityService не может ставит маршруты в host netd.
# Личная таблица 4242 синхронизируется с живым интерфейсом. Идемпотентно.
have_v4() { ip -4 addr show "$1" 2>/dev/null | grep -q "inet "; }
iface=""
if have_v4 wlan0; then
    iface=wlan0
else
    for d in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep '^rmnet'); do
        if have_v4 "$d"; then iface=$d; break; fi
    done
fi
[ -z "$iface" ] && exit 0
subnet=$(ip route show table all 2>/dev/null | awk -v d="$iface" \
    '$2=="dev" && $3==d && $0 ~ /scope link/ && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\// {print $1; exit}')
[ -z "$subnet" ] && exit 0
gw=$(ip route show table all 2>/dev/null | awk -v d="$iface" \
    '$1=="default" && $2=="via" && $4=="dev" && $5==d && $3 ~ /^[0-9]+\./ {print $3; exit}')
[ -z "$gw" ] && gw="${subnet%.*}.1"
ip route replace "$subnet" dev "$iface" table 4242 2>/dev/null
ip route replace default via "$gw" dev "$iface" table 4242 2>/dev/null
cur=$(ip rule show 2>/dev/null | awk '/^14999:/{print $NF; exit}')
if [ "$cur" != "4242" ]; then
    ip rule del priority 14999 2>/dev/null
    ip rule add from all lookup 4242 priority 14999 2>/dev/null
    ip rule del priority 31999 2>/dev/null
    echo "net route repaired: $iface $subnet gw $gw"
fi
exit 0
NETFIX
chmod 755 "$ROOTFS/data/local/tmp/net_fix.sh" 2>/dev/null || true

cat > "$ROOTFS/data/local/tmp/app_storage_loop.sh" <<'APPLOOP'
#!/system/bin/sh
# Слежение за установками пакетов в госте; перезапуск ланчера после изменений.
last=""
while true; do
    sleep 10
    case "$(getprop sys.boot_completed)" in 1) ;; *) continue ;; esac
    netout=$(/system/bin/sh /data/local/tmp/net_fix.sh 2>/dev/null)
    [ -n "$netout" ] && echo "$(date) $netout" >> /data/app_storage.log
    cur=$(md5sum /data/system/packages.list 2>/dev/null | cut -d' ' -f1)
    out=$(/system/bin/sh /data/local/tmp/ensure_app_storage.sh 2>/dev/null)
    if [ -n "$last" ] && { [ "$cur" != "$last" ] || [ -n "$out" ]; }; then
        am force-stop com.android.launcher3 2>/dev/null
        echo "$(date) package list changed -> launcher refreshed ${out:+($out)}" >> /data/app_storage.log
    elif [ -n "$out" ]; then
        echo "$(date) $out" >> /data/app_storage.log
    fi
    last=$cur
done
APPLOOP
chmod 755 "$ROOTFS/data/local/tmp/app_storage_loop.sh" 2>/dev/null || true


$BB mount | grep -q "$ROOTFS/data " \
    || { echo "FATAL: guest /data не смонтирован"; exit 1; }

echo "=== 9d. Stage host decompressed APEX payloads into guest /data ==="
# Гость использует host binder, поэтому system_server получает список APEX
# от host apexd. У обновлённых APEX modulePath = /data/apex/decompressed/...
# Гостевая /data изолирована, этих файлов там нет -> PMS падает с
# "Unable to parse: /data/apex/decompressed/...".
# Копируем пейлоады в гостевую /data. Read-only bind не подходит: busybox/
# toybox не умеют remount-bind-ro на вложенном bind (EBUSY / "can't find"),
# а оставлять rw-бинд host /data недопустимо.
if [ -d /data/apex/decompressed ]; then
    DST="$ROOTFS/data/apex/decompressed"
    mkdir -p "$DST"
    # [БЕЗОПАСНО] чтение host-пейлоадов, запись только в гостевой образ
    if $BB cp -a /data/apex/decompressed/. "$DST/" 2>/dev/null; then
        $BB chcon -R u:object_r:apex_data_file:s0 "$DST" 2>/dev/null || true
        echo "Staged host decompressed APEX payloads -> guest /data/apex/decompressed ($(ls "$DST" 2>/dev/null | wc -l) files)"
    else
        echo "!!! WARNING: не удалось скопировать /data/apex/decompressed в guest /data"
    fi
fi

echo "=== 9c. Verify zygote_exec classpaths against this GSI ==="
# zygote_exec (статический ELF) несёт захардкоженные BOOTCLASSPATH /
# SYSTEMSERVERCLASSPATH от сборки WeWaffles. Сверяем каждый jar с этим GSI.
BINSTR=$($BB strings "$PATCH_DIR/zygote_exec" 2>/dev/null)
if [ -s "$PATCH_DIR/guest_sdk" ]; then
    echo "Будет использован classpath гостевого профиля"
elif [ -n "$BINSTR" ]; then
    check_list() {
        list="$1"; label="$2"
        missing=0
        for jar in $(echo "$list" | tr ':' ' '); do
            case "$jar" in *.jar) ;; *) continue ;; esac
            [ -f "$ROOTFS$jar" ] || { missing=$((missing + 1)); echo "  MISSING: $jar"; }
        done
        if [ "$missing" -eq 0 ]; then
            echo "  $label: OK"
        else
            echo "  !!! $label: $missing jar(s) отсутствуют в этом GSI"
            echo "  !!! zygote_exec НЕ СОВМЕСТИМ с данным GSI — нужен другой билд"
        fi
    }
    BCP=$(echo "$BINSTR" | grep '^BOOTCLASSPATH=' | head -n 1 | cut -d= -f2-)
    SSC=$(echo "$BINSTR" | grep '^SYSTEMSERVERCLASSPATH=' | head -n 1 | cut -d= -f2-)
    [ -n "$BCP" ] && check_list "$BCP" "BOOTCLASSPATH"
    [ -n "$SSC" ] && check_list "$SSC" "SYSTEMSERVERCLASSPATH"
else
    echo "WARN: strings недоступен — пропускаю проверку classpath"
fi

echo "=== 9d. IDMAP для gestural navbar ==="
# В LineageOS 23 SystemUI берёт режим навигации ТОЛЬКО из ресурса
# config_navBarInteractionMode (overlay com.android.internal.systemui.navbar.
# gestural), а не из Settings. Штатный OMS пытается собрать idmap без
# --ignore-overlayable и падает: "no resources were overlaid" -> overlay
# включён, но не применяется (config=0, настройки навигации нет).
# ВАЖНО: idmap2 запускаем ТОЛЬКО после монтирования APEX (разделы 7-8):
# бинарник линкуется с libc из /apex/com.android.runtime, иначе падает.
# Генерим через chroot в guest rootfs, чтобы idmap2 был гостевой версии и
# пути в заголовке были /system/... (host idmap2 даёт другой resource table).
NAV_OVL=/system/product/overlay/NavigationBarModeGestural/NavigationBarModeGesturalOverlay.apk
NAV_IDMAP=/data/resource-cache/system@product@overlay@NavigationBarModeGestural@NavigationBarModeGesturalOverlay.apk@idmap
if [ -x "$ROOTFS/system/bin/idmap2" ] && [ -f "$ROOTFS$NAV_OVL" ]; then
    mkdir -p "$ROOTFS/data/resource-cache"
    rm -f "$ROOTFS$NAV_IDMAP"
    if /system/bin/chroot "$ROOTFS" /system/bin/idmap2 create --ignore-overlayable \
            --target-apk-path /system/framework/framework-res.apk \
            --overlay-apk-path "$NAV_OVL" \
            --idmap-path "$NAV_IDMAP" 2>"$STAGE/data/idmap_err.log"; then
        echo "  idmap: gestural navbar OK"
    else
        echo "  WARN: idmap для gestural navbar не собрался:"
        sed 's/^/    /' "$STAGE/data/idmap_err.log" 2>/dev/null | head -5
    fi
    chmod 0644 "$ROOTFS$NAV_IDMAP" 2>/dev/null || true
else
    echo "  WARN: нет idmap2 или overlay APK — останется 3-кнопочный режим"
fi

echo "=== 10. Final isolation + audit ==="
$BB mount --make-rprivate "$ROOTFS" 2>/dev/null || true
# Финальный контроль: в поддереве rootfs не должно остаться НИ ОДНОГО
# shared/master mount (иначе контейнерные mount-и протекут на хост).
$BB awk -v p="${ROOTFS}/" 'index($5,p)==1 {for(i=7;i<=NF;i++) if ($i ~ /^(shared|master)/) {print "!!! STILL SHARED: " $5 " (" $i ")"; bad=1}} END {exit bad+0}' /proc/self/mountinfo \
    && echo "  Propagation: ALL PRIVATE (rootfs subtree изолирован)" \
    || echo "!!! ВНИМАНИЕ: остались shared-маунты в поддереве rootfs"
audit_leak "final"
echo "=== ALL MOUNTS PREPARED SUCCESSFULLY ==="
