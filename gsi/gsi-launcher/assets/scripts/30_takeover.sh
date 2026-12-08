#!/system/bin/sh
# =====================================================================
# 30_takeover.sh  —  оркестратор запуска контейнера LineageOS 23
# Устройство: iQOO Z9 Turbo (OriginOS 16, locked BL, SukiSU temp-root)
#
# БЕЗОПАСНОСТЬ ДАННЫХ ХОСТА:
#  [БЕЗОПАСНО] ни одной записи в реальный /data вне $STAGE
#  [БЕЗОПАСНО] остановка host zygote/SF — runtime-операция UI, данные не
#              затрагиваются; восстановление — 50_return.sh или перезагрузка
#  [БЕЗОПАСНО] setenforce 0 — runtime-only, откатывается в 50_return.sh
#
# Запуск: su -c 'sh /data/local/tmp/z9_stage/30_takeover.sh'
# =====================================================================
STAGE="/data/local/tmp/z9_stage"
ROOTFS="$STAGE/rootfs"
PATCH_DIR=$(sh "$STAGE/apk_image_profile.sh" launch) || exit 1
BB=$(which busybox 2>/dev/null || echo "/data/adb/ksu/bin/busybox")
[ -x "$BB" ] || BB=$(find /data/adb /system -name busybox -type f 2>/dev/null | head -n 1)
RP=$(which resetprop 2>/dev/null)
[ -x "$RP" ] || for c in /data/adb/ksu/bin/resetprop /data/adb/magisk/resetprop; do
    [ -x "$c" ] && RP="$c" && break
done

export BB
export STAGE
export RP

set_prop() {
    if [ -n "$RP" ] && [ -x "$RP" ]; then
        "$RP" "$1" "$2" 2>/dev/null || true
    else
        setprop "$1" "$2" 2>/dev/null || true
    fi
}

echo "=== LINEAGEOS 23 GSI CONTAINER ON IQOO Z9 TURBO — STARTING ==="

# --- APK session bookkeeping ------------------------------------------------
# Метка нужна приложению, чтобы после возврата host показать длительность
# сессии. Причина возврата пишется watchdog/volpanic в session_reason.
mkdir -p "$STAGE/data" 2>/dev/null
date +%s > "$STAGE/data/session_start" 2>/dev/null
rm -f "$STAGE/data/session_end" "$STAGE/data/session_reason" 2>/dev/null

# --- Убрать артефакты старого fp_guard (был в 1.6.2) ------------------------
# guard каждую секунду гасил fingerprint/face HAL, из-за чего гостевой
# system_server зависал в AuthService.refreshVendorServices() и Watchdog
# убивал его (чёрный экран). В 1.6.3+ guard удалён; чистим хвосты.
if [ -e "$STAGE/data/fp_guard" ] || [ -e "$STAGE/data/fp_guard.pid" ]; then
    G=$(cat "$STAGE/data/fp_guard.pid" 2>/dev/null)
    rm -f "$STAGE/data/fp_guard" "$STAGE/data/fp_guard.pid" "$STAGE/data/fp_services_stopped"
    [ -n "$G" ] && kill -9 "$G" 2>/dev/null
fi
# HAL отпечатка/лица общие с host и нужны гостю; если их кто-то остановил — поднять.
for s in biometrics-fingerprint biometrics-face; do
    [ "$(getprop init.svc.$s)" = "stopped" ] && setprop ctl.start "$s" 2>/dev/null
done

# --- Reap stale guest processes (прошлый возврат не удался?) ----------------
# НЕЛЬЗЯ искать гостя по подстроке "z9_stage" в mountinfo: 20_prepare.sh
# монтирует rootfs/payload в HOST-namespace, поэтому такая строка есть у
# каждого host-процесса (в 1.7.3 это привело к kill -9 host vold и
# перезагрузке по reboot_on_failure). Точный признак контейнерного
# mount-namespace — /postinstall: pivot_root в 40_inner.sh оставляет там
# старый root; в host-namespace такой точки нет.
for _gpid in $($BB grep -l " /postinstall " /proc/[0-9]*/mountinfo 2>/dev/null \
        | $BB sed 's#^/proc/##; s#/mountinfo$##'); do
    [ "$_gpid" = "$$" ] && continue
    echo "stale guest process $_gpid: killing $(tr '\0' ' ' < "/proc/$_gpid/cmdline" 2>/dev/null | cut -c1-80)"
    kill -9 "$_gpid" 2>/dev/null || true
done
sleep 1

# --- Battery gate -----------------------------------------------------------
# Проверяем заряд ДО остановки host UI. Если батарея почти пустая, запуск
# отменяется без чёрного экрана и без рестарта SurfaceFlinger — host UI
# остаётся на месте. Health-watchdog (<5%) — вторая линия защиты.
BAT_GATE="${BAT_MIN:-10}"
BAT=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null | tr -d ' \r')
case "$BAT" in
    ''|*[!0-9]*) ;;
    *) if [ "$BAT" -lt "$BAT_GATE" ]; then
           echo "BATTERY LOW: ${BAT}% < ${BAT_GATE}% — запуск отменён, host UI не тронут."
           echo "battery ${BAT}% (launch refused)" > "$STAGE/data/session_reason" 2>/dev/null
           date +%s > "$STAGE/data/session_end" 2>/dev/null
           exit 3
       fi ;;
esac

# --- Блокировка suspend -----------------------------------------------------
# PMIC-watchdog этого ядра сбрасывает устройство, когда гость уходит в
# s2idle suspend (bootreason: PMIC_WATCHDOG_S2). Держим kernel-wakelock на
# весь сеанс; 50_return.sh снимает его. Перед захватом чистим возможный
# остаток от прошлого сбоя, чтобы не накапливать одинаковые имена.
WL="z9_gsi_session"
[ -w /sys/power/wake_unlock ] && echo "$WL" > /sys/power/wake_unlock 2>/dev/null
if [ -w /sys/power/wake_lock ]; then
    echo "$WL" > /sys/power/wake_lock 2>/dev/null && echo "suspend blocked: $WL"
else
    echo "WARN: /sys/power/wake_lock недоступен — suspend не заблокирован"
fi

# --- Отключение QCOM/Gunyah watchdog ---------------------------------------
# На этом ядре gh-watchdog (bootreason PMIC_WATCHDOG_S2) сбрасывает
# устройство примерно через минуту после выключения экрана в контейнере.
# На время сессии деактивируем его. Обратно включает только перезагрузка:
# запись 0 и rebind не работают (проверено).
GHW=/sys/bus/platform/drivers/gh-watchdog/hypervisor:qcom,gh-watchdog/disable
if [ -w "$GHW" ]; then
    echo 1 > "$GHW" 2>/dev/null && echo "gh-watchdog disabled for session"
else
    echo "WARN: gh-watchdog disable node not found ($GHW)"
fi

# --- SELinux ---------------------------------------------------------------
# [БЕЗОПАСНО для данных] Права на /dev/binder — MAC-запрет (не DAC):
# surfaceflinger гостя падает с "Binder driver could not be opened".
# Порядок: magiskpolicy/ksud (точечные правила) -> setenforce 0 (глобально).
# Запоминаем исходный режим: 50_return вернёт Enforcing после host UI.
if [ ! -f "$STAGE/data/orig_enforcing" ]; then
    [ "$(getenforce 2>/dev/null)" = "Enforcing" ] \
        && echo 1 > "$STAGE/data/orig_enforcing" 2>/dev/null || true
fi
selinux_prepare() {
    if [ "$(getenforce 2>/dev/null)" != "Enforcing" ]; then
        echo "SELinux: $(getenforce 2>/dev/null)"
        return 0
    fi
    for T in /data/adb/magisk/magiskpolicy /data/adb/ksu/bin/magiskpolicy \
             /data/adb/ap/bin/magiskpolicy; do
        if [ -x "$T" ]; then
            echo "Applying sepolicy via $T ..."
            "$T" --live "allow * * binder *" 2>/dev/null || true
            "$T" --live "allow * * binderfs *" 2>/dev/null || true
            "$T" --live "permissive *" 2>/dev/null || true
        fi
    done
    K=$(which ksud 2>/dev/null || echo /data/adb/ksu/bin/ksud)
    [ -x "$K" ] || K=/data/adb/ksud
    if [ -x "$K" ]; then
        echo "Applying sepolicy via $K ..."
        "$K" sepolicy patch "allow * * binder *" 2>/dev/null || true
        "$K" sepolicy patch "allow * * binderfs *" 2>/dev/null || true
        "$K" sepolicy patch "permissive *" 2>/dev/null || true
    fi
    if [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
        echo "setenforce 0 ... (runtime-only, откат в 50_return.sh)"
        setenforce 0 2>/dev/null || true
    fi
    echo "SELinux mode: $(getenforce 2>/dev/null || echo unknown)"
}
selinux_prepare

# --- IMS gate ---------------------------------------------------------------
# [БЕЗОПАСНО] имс-демон host (vivo imsd) держит регистрацию IMS модема —
# не убиваем, ждём регистрации перед pivot.
if ! pidof imsd >/dev/null 2>&1; then
    setprop ctl.start imsd 2>/dev/null || true
fi
ims_i=0
ims_st=1
while [ "$ims_i" -lt 15 ]; do
    if timeout 10 dumpsys telephony.registry 2>/dev/null | grep -q 'mVoiceRegState=0'; then
        ims_st=0
        break
    fi
    ims_i=$((ims_i + 1))
    sleep 2
done
echo "IMS gate: voiceRegState=$ims_st after $((ims_i * 2))s"

# --- ADB keepalive ----------------------------------------------------------
# Старый adb_watchdog удалён: он вслепую писал sys.usb.config="$cfg,adb" и
# ломал gadget (в логе 22:48:26: sys.usb.config=none -> "none,adb").
# Теперь adbd-keeper + TCP 5555 включаются ниже, после остановки host UI.

# --- Props -------------------------------------------------------------------
# [БЕЗОПАСНО] runtime-пропертизы
set_prop ro.control_privapp_permissions log
set_prop persist.sys.disable_rescue true
set_prop sys.rescue_boot_count 0
# RenderEngine: до старта guest surfaceflinger. Skia-бэкенд падает
# (SkiaGLRenderEngine::create SIGABRT) — форсим GLES и логируем причину.
set_prop debug.renderengine.backend gles
set_prop audio.offload.disable 1
set_prop audio.deep_buffer.media false
set_prop audio.offload.video false

# --- Verify stage -------------------------------------------------------------
echo "=== Verifying staging environment ==="
if [ ! -f "$STAGE/system.raw" ]; then
    echo "ERROR: $STAGE/system.raw not found! Залейте через 00_push.sh"
    exit 1
fi
if [ ! -f "$PATCH_DIR/zygote_exec" ]; then
    echo "ERROR: $PATCH_DIR/zygote_exec not found!"
    exit 1
fi
[ -f /system/bin/setsid ] || true

# Навигация: host выставляет qemu.hw.mainkeys=1 (у него есть аппаратные
# клавиши / собственный vivo-жест), из-за чего DisplayPolicy гостя считает,
# что navbar не нужен, и НЕ создаёт ни кнопок, ни зоны жестов. Из-за этого
# в настройках не было раздела навигации, а свайпы ничего не делали.
# ВАЖНО: 20_prepare.sh снимает снапшот /dev/__properties__ для гостя,
# поэтому 0 нужно выставить ДО вызова 20_prepare, иначе гость увидит 1.
# DisplayPolicy читает qemu.hw.mainkeys только при создании (boot SS).
if [ ! -f "$STAGE/data/orig_mainkeys" ]; then
    getprop qemu.hw.mainkeys > "$STAGE/data/orig_mainkeys" 2>/dev/null || true
fi
setprop qemu.hw.mainkeys 0 2>/dev/null || true

# bootanim: гость читает service.bootanim.exit из СВОЕГО снапшота property-area.
# Хост к этому моменту уже загружен и держит 1, поэтому снапшот отдавал гостю 1
# -> bootanimation выходил сразу (диагностика 1.6.7: service.bootanim.exit=1).
# Выставляем 0 ДО 20_prepare, иначе в снимок попадёт старое значение.
setprop service.bootanim.exit 0 2>/dev/null || true

# 20_prepare.sh кэширует снапшот property-area. Без этого гость получал
# старое значение mainkeys=1 из предыдущей сессии.
[ -d "$STAGE/props_snapshot" ] && touch "$STAGE/props_snapshot/.stale"
echo "qemu.hw.mainkeys=$(getprop qemu.hw.mainkeys) (гостю нужен navbar)"
echo "service.bootanim.exit=$(getprop service.bootanim.exit) (гостю нужна анимация)"

echo "=== [1/3] Mount hierarchy preparation ==="
/system/bin/sh "$STAGE/20_prepare.sh"
PREP_RET=$?
if [ $PREP_RET -ne 0 ]; then
    echo "ERROR: 20_prepare.sh failed (code $PREP_RET)!"
    exit 1
fi

if [ -s "$PATCH_DIR/guest_sdk" ]; then
    # Verify the guest's classpaths before host Zygote and UI are stopped.
    guest_sdk=$(cat "$PATCH_DIR/guest_sdk")
    full_sdk=$("$BB" sed -n 's/^ro\.build\.version\.sdk_full=//p' "$ROOTFS/system/build.prop")
    if [ "$(/system/bin/chroot "$ROOTFS" /system/bin/getprop ro.build.version.sdk)" != "$guest_sdk" ] ||
       [ "$(/system/bin/chroot "$ROOTFS" /system/bin/getprop ro.build.version.sdk_full)" != "$full_sdk" ]; then
        echo "ERROR: guest SDK property is not $guest_sdk"
        exit 1
    fi
    /system/bin/chroot "$ROOTFS" /system/bin/sh /data/origing-si/guest_classpath.sh \
        "$guest_sdk" /data/zygote_exec --check-classpath || {
        echo "ERROR: guest classpath preflight failed"
        exit 1
    }
fi

# --- TEST LINK MODE -----------------------------------------------------------
# Файл-флаг $STAGE/data/test_link_only: НЕ глушим host UI, только проверяем,
# линковку/preload и старт зиготы ЭТОГО GSI.
# [БЕЗОПАСНО] chroot в RO-rootfs, свой mnt-ns (unshare -m) — маунты исчезают
# при выходе; host /dev/socket не трогаем (в ns — приватный tmpfs).
if [ -f "$STAGE/data/test_link_only" ]; then
    echo "=== TEST LINK MODE (host UI остаётся живым) ==="
    $BB unshare -m $BB sh <<'TL' > "$STAGE/linktest_out.log" 2>&1
STAGE=/data/local/tmp/z9_stage
ROOTFS=$STAGE/rootfs
BB=$(which busybox || echo /data/adb/ksu/bin/busybox)
# КРИТИЧНО: unshare -m сам по себе НЕ изолирует — унаследованные маунты
# остаются в peer-группах хоста, и наши mount'ы протекают обратно (проверено:
# так был снесён host /dev/socket). Сразу делаем всё поддерево private.
$BB mount --make-rprivate / 2>/dev/null || true
cd "$ROOTFS" || exit 1
# Приватный /dev/socket: zygote_exec создаёт там свои сокеты (zygote,
# usap_pool_primary). В своём mnt-ns — host /dev/socket не затрагивается.
$BB umount -l dev/socket 2>/dev/null || true
$BB mount -t tmpfs -o mode=0755 tmpfs dev/socket || { echo "FATAL: tmpfs dev/socket"; exit 1; }
# В XGSI framework использует заглушки хранилища, поэтому сокеты
# installd и vold хоста не пробрасываем.
for s in logdw logd property_service netd mdns installd vold; do
    case "$s" in
        installd|vold) [ ! -s data/origing-si/guest_sdk ] || continue ;;
    esac
    [ -e "/dev/socket/$s" ] || continue
    : > "dev/socket/$s"
    $BB mount --bind "/dev/socket/$s" "dev/socket/$s" 2>/dev/null || true
done
# zygote_exec сам выставляет ANDROID_SOCKET_* и делает exec app_process64 с
# --zygote --start-system-server. stderr он пишет в /data/zygote_stderr.log.
rm -f data/zygote_stderr.log
setsid chroot . /system/bin/sh -c '
    if [ -s /data/origing-si/guest_sdk ]; then
        exec /system/bin/sh /data/origing-si/guest_classpath.sh "$(cat /data/origing-si/guest_sdk)" /data/zygote_exec
    fi
    exec /data/zygote_exec
' &
P=$!
sleep 240
kill -9 -"$P" 2>/dev/null || kill -9 "$P" 2>/dev/null
sleep 1
echo "=== guest /dev/socket ==="
chroot . /system/bin/sh -c 'ls -la /dev/socket/' 2>&1 | head -10
echo "=== zygote stderr ==="
cat data/zygote_stderr.log 2>/dev/null | head -40
TL
    echo "--- linktest output ---"
    cat "$STAGE/linktest_out.log" 2>/dev/null | head -60
    echo "--- конец linktest ---"
    echo "Если 'CANNOT LINK EXECUTABLE' нет — линковка ок. Иначе см. 20_prepare 8b."
    echo "Для полноценного запуска: rm $STAGE/data/test_link_only и повторный запуск."
    exit 0
fi

# --- [2/3] Stop host UI --------------------------------------------------------
# [БЕЗОПАСНО для данных] Убиваются только UI-процессы host (zygote/SF).
# НЕ ТРОГАЕМ: audioserver, vold, apexd, vendor HALs, RIL —
# гость живёт с ними через общий binder.
# ИСКЛЮЧЕНИЕ: cameraserver гасим (см. ниже) — без camera-provider он
# отдаёт NPE на ICameraService.addListener и роняет guest system_server.
echo "=== [2/3] Stopping host UI processes ==="
pkill -f "while true; do \[ \"\\\$(getprop init.svc.zygote)\"" 2>/dev/null || true
setprop ctl.stop zygote 2>/dev/null || true
setprop ctl.stop zygote_secondary 2>/dev/null || true
setprop ctl.stop surfaceflinger 2>/dev/null || true
kill -9 $(pidof surfaceflinger) 2>/dev/null || true
kill -9 $(pidof bootanimation) 2>/dev/null || true

# bootanim: гость читает ГЛОБАЛЬНОЕ свойство service.bootanim.exit (0 = играть).
# Ставим его здесь, ДО pivot. Если init отреагирует и поднимет host bootanim —
# сразу гасим, иначе гость останется без анимации (host SF всё равно остановлен).
setprop service.bootanim.exit 0 2>/dev/null || true
sleep 1
setprop ctl.stop bootanim 2>/dev/null || true
kill -9 $(pidof bootanimation) 2>/dev/null || true
kill -9 $(pidof app_process64) 2>/dev/null || true
kill -9 $(pidof zygote_exec) 2>/dev/null || true
kill -9 $(pidof zygote64) 2>/dev/null || true
kill -9 $(pidof system_server) 2>/dev/null || true
sleep 1

# --- keystore2: host-экземпляр -> гостевой ----------------------------------
# Гость создаёт СВОЙ synthetic password и ключ-протектор в
# /data/misc/keystore своего образа (40_inner.sh запускает гостевой
# /system/bin/keystore2). Host-экземпляр на время сессии освобождает имена
# android.security.* в servicemanager; данные host при этом не трогаются.
# 50_return.sh вернёт host keystore2 (маркер keystore_host_stopped).
: > "$STAGE/data/keystore_host_stopped"
setprop ctl.stop keystore2 2>/dev/null || true
sleep 1
kill -9 $(pidof keystore2) 2>/dev/null || true
# ВАЖНО: именно `service check`, а не `service list`. После смерти
# system_server `service list` пытается достучаться до каждого сервиса
# (interfaceDescriptor) и навсегда зависает на мёртвых binder'ах.
# `service check` делает один запрос к servicemanager и не трогает сервисы.
i=0
while [ "$i" -lt 40 ]; do
    service check android.security.maintenance >/dev/null 2>&1 || break
    i=$((i + 1))
    sleep 0.25
done
if service check android.security.maintenance >/dev/null 2>&1; then
    echo "WARN: host keystore2 всё ещё в servicemanager (гость перезапишет сервис)"
else
    echo "host keystore2 остановлен (имена android.security.* свободны)"
fi

# netd: host и гость используют ОДИН netd (host /dev/socket виден гостю).
# Host system_server убит выше, но его сети (netId 100/101/102) живут в
# netd, и гость получает EEXIST -> Wi-Fi без resolver-конфига (IP есть,
# DNS "unknown host"). Перезапускаем netd: init поднимет его заново
# (critical service), состояние сетей станет чистым. Это надёжнее
# ndc network destroy, который на этом ядре может зависнуть навсегда.
old_netd=$(pidof netd)
[ -z "$old_netd" ] || kill -9 $old_netd 2>/dev/null || true
for i in $(seq 1 12); do
    sleep 0.5
    new_netd=$(pidof netd)
    if [ -n "$new_netd" ] && [ "$new_netd" != "$old_netd" ] &&
       timeout 2 service check netd 2>/dev/null | grep -q '^Service netd: found$'; then
        break
    fi
done
echo "netd restarted: pid=$(pidof netd)"

# media.codec: несовпадение AIDL хэшей между host mediaserver и гостевой
# libmedia -> 2M-икловый спин в codec list lookup. Гасим только codecs.
setprop ctl.stop media.codec 2>/dev/null || true
setprop ctl.stop media.metrics 2>/dev/null || true
kill -9 $(pidof media.codec) $(pidof media.metrics) 2>/dev/null || true

# wificond: guest wificond стартует в inner и работает с тем же vendor HAL
setprop ctl.stop wificond 2>/dev/null || true
kill -9 $(pidof wificond) 2>/dev/null || true

# cameraserver: host-экземпляр без camera-provider'а отвечает NPE на
# ICameraService.addListener -> guest system_server падает в
# CameraManager.connectCameraServiceLocked (DisplayContent.<init>).
# Без сервиса media.camera CameraManager корректно откладывает коннект.
setprop ctl.stop cameraserver 2>/dev/null || true
kill -9 $(pidof cameraserver) 2>/dev/null || true

# sensors HAL: host-вендорный HAL объявлен в VINTF как AIDL V2
# (/vendor/etc/vintf/manifest/android.hardware.sensors-multihal.xml:
# <version>2</version>), а гостевой SensorService в LineageOS 23 — V3.
# V3-клиент падал на assert "bad access: a wrong tag" в
# convertToSensorEvent() -> SIGABRT system_server (SensorService).
# 20_prepare.sh подкладывает patched guest libsensorservice (проверки tag
# заменены на NOP), поэтому HAL оставляем РАБОТАЮЩИМ.
# (Если HAL погасить, SensorService зависает в waitForService и Watchdog
#  убивает system_server через 60 с.)

# (qemu.hw.mainkeys=0 выставляется выше, до 20_prepare — см. комментарий там.)

# Всё, что должно пережить обрыв ADB, запускаем через setsid: при падении
# adb-сессии её процесс-группа может получить SIGHUP/SIGKILL, и тогда
# сторож/авто-возврат умирают (именно так chord не сработал в прошлый раз).
SETSID=""
$BB setsid true 2>/dev/null && SETSID="$BB setsid"

# Чужие/старые сторожи не должны мешать (adb_watchdog писал невалидный
# sys.usb.config "none,adb").
pkill -9 -f adb_watchdog 2>/dev/null || true
pkill -9 -f "getevent -l" 2>/dev/null || true
pkill -9 -f "[u]sb_keeper_run.sh" 2>/dev/null || true
pkill -9 -f "[t]ouch_keeper_run.sh" 2>/dev/null || true

# Suppressor: гасим host zygote/SF пока жив контейнер (только ctl.stop,
# никаких pidof-киллов, чтобы не убить гостевые процессы с теми же именами!)
$SETSID $BB sh -c "while true; do \
    [ \"\$(getprop init.svc.zygote)\" = running ] && setprop ctl.stop zygote; \
    [ \"\$(getprop init.svc.zygote_secondary)\" = running ] && setprop ctl.stop zygote_secondary; \
    [ \"\$(getprop init.svc.surfaceflinger)\" = running ] && setprop ctl.stop surfaceflinger; \
    sleep 1; done" </dev/null >/dev/null 2>&1 &
echo $! > "$STAGE/data/suppressor.pid"

# --- USB-ADB keeper (проводной ADB) ----------------------------------------------
# [ВАЖНО] Свойства глобальные: гостевой system_server (UsbDeviceManager)
# пишет sys.usb.config=none, host-init разбирает gadget и проводной ADB
# пропадает. Wi-Fi при этом уходит к гостевым сервисам, поэтому TCP-ADB
# не спасает. Keeper (host ns) возвращает "adb" в пределах ~2 с.
cp -f "$STAGE/usb_keeper.sh" "$STAGE/data/usb_keeper_run.sh" 2>/dev/null || true
chmod 755 "$STAGE/data/usb_keeper_run.sh" 2>/dev/null || true
if [ -f "$STAGE/data/usb_keeper_run.sh" ]; then
    $SETSID $BB sh "$STAGE/data/usb_keeper_run.sh" </dev/null >/dev/null 2>&1 &
    echo $! > "$STAGE/data/usb_keeper.pid"
    echo "USB-ADB keeper запущен (держим sys.usb.config=adb)"
fi

# --- Touch keeper (vendor vivo_ts) ----------------------------------------------
# Host system_server останавливается, и vendor-драйвер тача остаётся с
# lcd_on=0 -> физические касания не попадают в evdev, гость видит пустой
# event5. Keeper держит lcd_on=1/force_normal=1, пока жив контейнер.
cp -f "$STAGE/touch_keeper.sh" "$STAGE/data/touch_keeper_run.sh" 2>/dev/null || true
chmod 755 "$STAGE/data/touch_keeper_run.sh" 2>/dev/null || true
if [ -f "$STAGE/data/touch_keeper_run.sh" ]; then
    $SETSID $BB sh "$STAGE/data/touch_keeper_run.sh" </dev/null >/dev/null 2>&1 &
    echo $! > "$STAGE/data/touch_keeper.pid"
    echo "Touch keeper запущен (vivo_ts: lcd_on=1)"
fi

# --- Аварийный выход по кнопкам громкости ---------------------------------------
# Volume Up + Volume Down, удержание 2 с -> 50_return.sh.
# Быстрее и надёжнее, чем ждать авто-возврат.
cp -f "$STAGE/volpanic.sh" "$STAGE/data/volpanic_run.sh" 2>/dev/null || true
chmod 755 "$STAGE/data/volpanic_run.sh" 2>/dev/null || true
if [ -f "$STAGE/data/volpanic_run.sh" ]; then
    $SETSID $BB sh "$STAGE/data/volpanic_run.sh" </dev/null >/dev/null 2>&1 &
    echo $! > "$STAGE/data/volpanic.pid"
    echo "Аварийный выход: зажать Vol Up + Vol Down на 2 секунды"
fi

# --- Авто-возврат ----------------------------------------------------------------
# Последняя страховка, если и кнопки, и ADB недоступны: через AUTO_RETURN_SEC
# (по умолчанию 300 с = 5 мин) вызвать 50_return.sh, если не создан
# $STAGE/data/keepalive.
AUTO_RETURN_SEC="${AUTO_RETURN_SEC:-300}"
rm -f "$STAGE/data/keepalive"
# AUTO_RETURN_SEC=0 — таймер не запускать (поведение APK по умолчанию:
# авто-возврата при здоровой сессии нет, работает только health-watchdog).
if [ "$AUTO_RETURN_SEC" != "0" ]; then
    $SETSID $BB sh -c "sleep $AUTO_RETURN_SEC; [ -f '$STAGE/data/keepalive' ] || { echo timeout > '$STAGE/data/session_reason'; sh '$STAGE/50_return.sh'; } > '$STAGE/data/auto_return.log' 2>&1" \
        </dev/null >/dev/null 2>&1 &
    echo $! > "$STAGE/data/auto_return.pid"
    echo "Авто-возврат через ${AUTO_RETURN_SEC}s"
else
    echo "Авто-возврат выключен (AUTO_RETURN_SEC=0)"
fi

# --- Health-watchdog ---------------------------------------------------------
# Срабатывает ТОЛЬКО при сбое: boot не завершён за 180 с, >=3 рестартов
# system_server за 2 мин, батарея < 5%. На здоровую сессию не влияет.
cp -f "$STAGE/health_watchdog.sh" "$STAGE/data/health_watchdog_run.sh" 2>/dev/null || true
chmod 755 "$STAGE/data/health_watchdog_run.sh" 2>/dev/null || true
if [ -f "$STAGE/data/health_watchdog_run.sh" ]; then
    $SETSID $BB sh "$STAGE/data/health_watchdog_run.sh" </dev/null >/dev/null 2>&1 &
    echo $! > "$STAGE/data/watchdog.pid"
    echo "Health-watchdog запущен"
fi

# --- kmsg-логгер: чтобы после перезагрузки понять, что случилось с USB ---
$SETSID $BB sh -c "cat /dev/kmsg > '$STAGE/data/kmsg.log' 2>/dev/null" </dev/null >/dev/null 2>&1 &

# --- Снимки состояния на 20-й и 60-й секунде ------------------------------------
# Нужны, чтобы понять, кто реально держит дисплей (host SF мог перезапуститься
# после обрыва adb-сессии) и какой mnt-ns у процессов.
cat > "$STAGE/data/diag.sh" <<'DIAG'
#!/system/bin/sh
echo "=== diag $(date) ==="
echo "-- ps --"
ps -A -o pid,ppid,name,args 2>/dev/null | grep -E "zygote|surfaceflinger|system_server|bootanimation|wificond" | grep -v grep
echo "-- mnt ns --"
for n in surfaceflinger zygote64 zygote_exec system_server bootanimation; do
    for p in $(pidof "$n" 2>/dev/null); do
        echo "$n pid=$p mnt=$(readlink /proc/$p/ns/mnt 2>/dev/null) cmd=$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)"
    done
done
echo "-- init.svc --"
for s in zygote zygote_secondary surfaceflinger bootanim adbd; do
    echo "$s=$(getprop init.svc.$s)"
done
echo "-- usb --"
echo "sys.usb.config=$(getprop sys.usb.config)"
DIAG
chmod 755 "$STAGE/data/diag.sh"
$SETSID $BB sh -c "sleep 20; sh '$STAGE/data/diag.sh' > '$STAGE/data/diag_20s.log' 2>&1; \
    sleep 40; sh '$STAGE/data/diag.sh' > '$STAGE/data/diag_60s.log' 2>&1" </dev/null >/dev/null 2>&1 &

# --- [3/3] Launch container ------------------------------------------------------
echo "=== [3/3] Launching container inner ==="
cp -f "$STAGE/40_inner.sh" "$STAGE/data/master_inner.sh"
chmod 755 "$STAGE/data/master_inner.sh"
cp -f "$PATCH_DIR/zygote_exec" "$ROOTFS/data/zygote_exec"
chmod 755 "$ROOTFS/data/zygote_exec"

# ВАЖНО: НЕ ставить setsid перед unshare! Внутри контейнера процесс станет
# лидером сессии, а ZygoteInit.main делает Os.setpgid(0,0) и на лидере сессии
# получает EPERM -> RuntimeException ДО try/catch (не логируется) -> app_main
# возвращается, процесс выходит с кодом 0. Именно это случилось 02.12:
# "Untracked pid ... exited with status 0" сразу после ART init.
# Защита от обрыва ADB обеспечивается тем, что сам 30_takeover.sh запускается
# через setsid (см. команду запуска) — дети не лидеры сессии.
if [ -s "$PATCH_DIR/guest_sdk" ]; then
    (
        "$BB" unshare -m "$BB" sh "$STAGE/data/master_inner.sh"
        result=$?
        if [ ! -f "$STAGE/data/session_end" ]; then
            echo "Guest Zygote exited (status $result)"
            echo "guest zygote exited ($result)" > "$STAGE/data/session_reason"
            sh "$STAGE/50_return.sh"
        fi
    ) </dev/null >"$STAGE/data/takeover.log" 2>&1 &
else
    $BB unshare -m $BB sh "$STAGE/data/master_inner.sh" </dev/null >"$STAGE/data/takeover.log" 2>&1 &
fi
TAKEOVER_PID=$!
echo "Takeover daemon PID: $TAKEOVER_PID"

# --- UI activator ----------------------------------------------------------------
# Ждём system_server гостя и доводим UI. bpftool — опционален (нет в stage ->
# пропускается bpf-часть; маршруты чинит net_fix.sh).
guest_root_dev=$("$BB" awk -v root="$ROOTFS" '$5 == root { print $3; exit }' /proc/self/mountinfo)
$SETSID $BB sh -c "
BB=\"$BB\"
[ -n \"\$BB\" ] || BB=\$(which busybox 2>/dev/null || echo /data/adb/ksu/bin/busybox)
guest_cmd() { \"\$BB\" nsenter -t \"\$PID\" -m -r -w \"\$@\"; }
while true; do
    sleep 2
    [ -f '$STAGE/data/session_end' ] && exit 0
    PID=\$(pidof system_server | awk '{print \$1}')
    if [ -n \"\$PID\" ] && \"\$BB\" awk -v dev='$guest_root_dev' \
            '\$5 == \"/\" && \$3 == dev { found=1 } END { exit !found }' \"/proc/\$PID/mountinfo\"; then
        if guest_cmd /system/bin/dumpsys -t 3 window 2>/dev/null | grep -q 'mStatusBar'; then
            echo '[UI Activator] WindowManager ready'
            setprop service.bootanim.exit 1
            kill -9 \$(pidof bootanimation) 2>/dev/null
            sleep 1
            guest_cmd /system/bin/svc power stayon true
            guest_cmd /system/bin/settings put secure navigation_mode 2 2>/dev/null
            guest_cmd /system/bin/cmd overlay enable-exclusive \
                --category com.android.internal.systemui.navbar.gestural 2>/dev/null
            guest_cmd /system/bin/input keyevent 224
            guest_cmd /system/bin/input keyevent 82
            guest_cmd /system/bin/am unlock-user 0
            guest_cmd /system/bin/am start -a android.intent.action.MAIN \
                -c android.intent.category.HOME
            echo '[UI Activator] Home activated'
            guest_cmd /system/bin/sh /data/local/tmp/fix_app_dirs.sh 2>/dev/null
            if [ -x /system/bin/bpftool ] || [ -x \"$STAGE/bpftool\" ]; then
                for uid in \$(guest_cmd /system/bin/pm list packages -U 2>/dev/null | grep -o 'uid:[0-9]*' | cut -d: -f2 | sort -u); do
                    [ -n \"\$uid\" ] || continue
                    b0=\$(printf \"%02x\" \$((uid & 0xff)))
                    b1=\$(printf \"%02x\" \$(((uid >> 8) & 0xff)))
                    b2=\$(printf \"%02x\" \$(((uid >> 16) & 0xff)))
                    b3=\$(printf \"%02x\" \$(((uid >> 24) & 0xff)))
                    $STAGE/bpftool map update pinned /sys/fs/bpf/netd_shared/map_netd_uid_permission_map \
                        key hex \$b0 \$b1 \$b2 \$b3 value hex 0c 2>/dev/null || true
                done
            fi
            DEF_IF=\$(ip route | grep -o 'dev [^ ]*' | head -n 1 | awk '{print \$2}')
            [ -n \"\$DEF_IF\" ] && ip route add default dev \"\$DEF_IF\" 2>/dev/null
            guest_cmd /system/bin/sm mount \"emulated;0\" 2>/dev/null
            break
        fi
    fi
done
" </dev/null >/data/local/tmp/ui_activator.log 2>&1 &

echo "=== TAKEOVER LAUNCHED ==="
echo "Логи: $STAGE/data/takeover.log, $STAGE/data/zygote_stderr.log, $STAGE/data/sf_stderr.log"
echo "Сбор логов: sh $STAGE/60_logs.sh; выход: sh $STAGE/50_return.sh (или reboot)"
