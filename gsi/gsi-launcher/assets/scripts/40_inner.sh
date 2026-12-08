#!/system/bin/sh
# =====================================================================
# 40_inner.sh  —  выполняется ВНУТРИ unshare -m (после pivot_root = "/")
# Устройство: iQOO Z9 Turbo.
#
# НАЙДЕННОЕ НА УСТРОЙСТВЕ (не менять!):
#  - pivot_root работает БЕЗ bind rootfs на себя и БЕЗ make-rprivate
#    (обе операции дают EINVAL на этом ядре) — их НЕТ в этом скрипте.
#  - SELinux-denial на /dev/binder лечится в 30_takeover.sh (policy/permissive).
#
# БЕЗОПАСНОСТЬ: все guest-записи идут в guest /data = loop-ext4 userdata.img
# (см. 20_prepare.sh); host /data не затрагивается.
# =====================================================================
[ -x "${BB:-}" ] || BB=$(which busybox 2>/dev/null)
[ -x "$BB" ] || BB=/system/xbin/busybox   # подготовлен 20_prepare.sh (tmpfs)
[ -x "$BB" ] || BB=/system/bin/busybox

echo "[Pivoted Root] Preparing pivot..."
cd /data/local/tmp/z9_stage/rootfs || { echo "FATAL: rootfs недоступен"; exit 1; }
# ВАЖНО: ни make-rprivate, ни bind . . — на этом устройстве EINVAL.
if ! $BB pivot_root . postinstall; then
    echo "[Pivoted Root] FATAL: pivot_root failed! Aborting."
    exit 1
fi

$BB mount -t proc proc /proc 2>/dev/null || true
export PATH=/system/bin:/system/xbin
# После pivot старый $BB (/data/adb/...) не существует — перевычисляем.
BB=$(which busybox 2>/dev/null || true)
[ -x "$BB" ] || BB=/system/xbin/busybox
if [ -s /data/origing-si/guest_sdk ]; then BB=/data/origing-si/busybox; fi

if [ -s /data/origing-si/guest_sdk ]; then
    # The guest launcher needs its own Zygote sockets. Never create them
    # in an inherited host directory even if the mount command reports success.
    $BB mount --make-rprivate /dev || exit 1
    $BB mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs /dev/socket || exit 1
    $BB awk '
        $5 == "/dev/socket" { private_tmpfs = ($7 == "-" && $8 == "tmpfs") }
        END { exit !private_tmpfs }
    ' /proc/self/mountinfo || { echo "FATAL: tmpfs гостевых сокетов не подтверждён"; exit 1; }

    for s in logdw logd property_service netd mdns lmkd; do
        [ -S "/postinstall/dev/socket/$s" ] || continue
        : > "/dev/socket/$s"
        $BB mount --bind "/postinstall/dev/socket/$s" "/dev/socket/$s" || exit 1
    done

    $BB mount --make-rprivate /postinstall || exit 1
    $BB umount -l /postinstall || exit 1
fi

echo "[Pivoted Root] /data_mirror для гостевого зигота-изолирования..."
# [БЕЗОПАСНО] всё внутри guest /data (staged)
$BB mount --bind /data/user/0 /data/data 2>/dev/null || true
$BB mount -t tmpfs tmpfs /data_mirror 2>/dev/null || true
mkdir -p /data_mirror/data_de/null/0 /data_mirror/data_ce/null/0 \
         /data_mirror/cur_profiles /data_mirror/ref_profiles
chmod -R 777 /data_mirror
$BB mount --bind /data/user_de/0 /data_mirror/data_de/null/0 2>/dev/null || true
$BB mount --bind /data/user/0 /data_mirror/data_ce/null/0 2>/dev/null || true
mkdir -p /data/misc/profiles/cur /data/misc/profiles/ref
$BB mount --bind /data/misc/profiles/cur /data_mirror/cur_profiles 2>/dev/null || true
$BB mount --bind /data/misc/profiles/ref /data_mirror/ref_profiles 2>/dev/null || true

echo "[Pivoted Root] Эмулированное хранилище (только guest /data/media)..."
mkdir -p /data/media/0/Android /data/media/0/Pictures/Screenshots \
         /data/media/0/Download /data/media/0/DCIM /data/media/0/Documents
chown -R 1023:1023 /data/media 2>/dev/null || true
chmod -R 777 /data/media 2>/dev/null || true
$BB mount -t tmpfs tmpfs /storage 2>/dev/null || true
mkdir -p /storage/emulated/0
$BB mount --bind /data/media/0 /storage/emulated/0 2>/dev/null || true
mkdir -p /mnt/user/0
$BB mount -t tmpfs tmpfs /mnt/user/0 2>/dev/null || true
mkdir -p /mnt/user/0/emulated
$BB mount --bind /data/media/0 /mnt/user/0/emulated 2>/dev/null || true

echo "[Pivoted Root] Binder-ноды (если host отдаёт только binderfs)..."
# [БЕЗОПАСНО] создание symlink в /dev ВНУТРИ контейнерного namespace;
# propagation на этом устройстве private (make-rprivate = EINVAL => уже private)
if [ ! -e /dev/binder ] && [ -e /dev/binderfs/binder ]; then
    ln -s binderfs/binder /dev/binder 2>/dev/null || true
fi
if [ ! -e /dev/hwbinder ] && [ -e /dev/binderfs/hwbinder ]; then
    ln -s binderfs/hwbinder /dev/hwbinder 2>/dev/null || true
fi
if [ ! -e /dev/vndbinder ] && [ -e /dev/binderfs/vndbinder ]; then
    ln -s binderfs/vndbinder /dev/vndbinder 2>/dev/null || true
fi
ls -l /dev/binder /dev/hwbinder /dev/vndbinder 2>/dev/null

echo "[Pivoted Root] GPU-ноды для RenderEngine:"
ls -l /dev/kgsl-3d0 /dev/dri/renderD128 /dev/dri/card0 2>/dev/null || true

# ---------------------------------------------------------------------------
# aconfig runtime storage
# В обычной загрузке init монтирует /metadata и запускает
# `aconfigd-system platform-init` (post-fs) + `mainline-init`. Без этого
# libaconfig_storage_read_api не находит /metadata/aconfig: любой
# flag-gated код (в т.ч. permission android.permission.RANGING из
# framework-res.apk) читает default=false. AppOpService затем падает с
# "Missing permission definition ... RANGING".
# /metadata есть в GSI-образе (пустой каталог), монтируем поверх tmpfs:
# ничего хостового не трогаем, изменения живут только в этом mnt-ns.
echo "[Pivoted Root] aconfig: инициализация /metadata/aconfig..."
$BB mount -t tmpfs tmpfs /metadata 2>/dev/null || true
mkdir -p /metadata/aconfig/flags /metadata/aconfig/maps /metadata/aconfig/boot
chmod 0775 /metadata/aconfig /metadata/aconfig/maps /metadata/aconfig/boot 2>/dev/null || true
chmod 0770 /metadata/aconfig/flags 2>/dev/null || true
if [ -x /system/bin/aconfigd-system ]; then
    /system/bin/aconfigd-system platform-init > /data/aconfigd.log 2>&1
    echo "  platform-init rc=$?"
    /system/bin/aconfigd-system mainline-init >> /data/aconfigd.log 2>&1
    echo "  mainline-init rc=$?"
else
    echo "  !!! /system/bin/aconfigd-system отсутствует"
fi
ls -l /metadata/aconfig/flags/system.val /metadata/aconfig/maps/system.package.map \
      /metadata/aconfig/boot/system.val >> /data/aconfigd.log 2>&1
# system_server ходит как uid/gid system; файлы aconfigd создаёт 0644
# root:root, этого достаточно (world-readable). Каталог flags — 0770
# root:system, как в init.rc.
if [ -f /metadata/aconfig/maps/system.package.map ]; then
    if $BB grep -aq "android.permission.flags" /metadata/aconfig/maps/system.package.map; then
        echo "  aconfig: пакет android.permission.flags найден"
    else
        echo "  !!! aconfig: android.permission.flags НЕ найден в package.map"
    fi
else
    echo "  !!! aconfig: system.package.map не создан"
fi

echo "[Pivoted Root] Проверка ключевых путей перед стартом сервисов..."
for f in /system/bin/surfaceflinger /system/bin/app_process64 \
         /apex/com.android.art/lib64/libsigchain.so \
         /apex/com.android.art/lib64/libnativeloader.so \
         /system/framework/services.jar /system/framework/framework-res.apk; do
    if [ -e "$f" ]; then
        echo "  OK: $f"
    else
        echo "  MISSING: $f"
    fi
done

echo "[Pivoted Root] Starting guest keystore2 (own /data/misc/keystore)..."
mkdir -p /data/misc/keystore 2>/dev/null
chown 1017:1017 /data/misc/keystore 2>/dev/null || true
chmod 0700 /data/misc/keystore 2>/dev/null || true
# init на обычной системе даёт keystore2 rlimit memlock=unlimited (keystore2.rc);
# дефолтные 64 КиБ мало для ключевых операций.
ulimit -l unlimited 2>/dev/null || true
# Иначе keystore2 в фоновом потоке ждёт apexd.status (может упасть в panic).
setprop keystore.module_hash.sent true 2>/dev/null || true
# Host keystore2 остановлен в 30_takeover.sh, поэтому имена android.security.*
# в servicemanager свободны. Гость создаёт свой SP и super keys в своей базе —
# без пароля host и без ключей конкретного аппарата.
# init на обычной системе запускает keystore2 от uid keystore (1017) в домене
# u:r:keystore:s0; KeyMint HAL может проверять uid (а некоторые реализации —
# и SELinux-контекст) вызывающего. Поэтому сначала пробуем самый близкий к
# штатному вариант: runcon keystore + drop_uid до 1017. Если runcon почему-то
# не сработал — drop_uid без смены домена, затем запуск от root (SELinux
# permissive; база всё равно только в гостевом /data).
: > /data/keystore2.log
start_guest_ks() {  # $1 — необязательный префикс (runcon ...)
    $1 /data/local/tmp/drop_uid 1017 1017 /system/bin/keystore2 /data/misc/keystore \
        >> /data/keystore2.log 2>&1 &
    sleep 2
    pidof keystore2 >/dev/null 2>&1
}
KS_STARTED=0
if [ -x /data/local/tmp/drop_uid ]; then
    if command -v runcon >/dev/null 2>&1; then
        echo "[Pivoted Root] keystore2: runcon u:r:keystore:s0 + uid 1017"
        start_guest_ks "runcon u:r:keystore:s0" && KS_STARTED=1
    fi
    if [ "$KS_STARTED" = 0 ]; then
        echo "[Pivoted Root] keystore2: uid 1017 (без runcon)"
        start_guest_ks "" && KS_STARTED=1
    fi
fi
if [ "$KS_STARTED" = 0 ]; then
    echo "[Pivoted Root] keystore2: запуск от root"
    /system/bin/keystore2 /data/misc/keystore >> /data/keystore2.log 2>&1 &
    sleep 2
fi
i=0
while [ "$i" -lt 20 ]; do
    service check android.security.maintenance >/dev/null 2>&1 && break
    i=$((i + 1))
    sleep 0.25
done
if pidof keystore2 >/dev/null 2>&1; then
    echo "[Pivoted Root] keystore2: ALIVE (pid=$(pidof keystore2))"
else
    echo "[Pivoted Root] !!! keystore2 DIED. keystore2.log:"
    tail -n 25 /data/keystore2.log 2>/dev/null
fi
if ! service check android.security.maintenance >/dev/null 2>&1; then
    echo "[Pivoted Root] !!! keystore2 не зарегистрировал android.security.maintenance"
fi

echo "[Pivoted Root] Starting LineageOS SurfaceFlinger..."
# debug.renderengine.backend задан в 30_takeover.sh до старта. Skia-бэкенд
# падает на этом устройстве в SkiaGLRenderEngine::create — лог_stderr ведём
# в файл, чтобы 60_logs.sh мог показать причину abort-а.
/system/bin/surfaceflinger > /data/sf_stderr.log 2>&1 &
SF_PID=$!
echo "[Pivoted Root] SurfaceFlinger PID: $SF_PID"
sleep 3
if pidof surfaceflinger >/dev/null 2>&1; then
    echo "[Pivoted Root] SurfaceFlinger: ALIVE"
else
    echo "[Pivoted Root] !!! SurfaceFlinger DIED. Последние строки sf_stderr.log:"
    tail -n 25 /data/sf_stderr.log 2>/dev/null
fi

echo "[Pivoted Root] Starting BootAnimation..."
# service.bootanim.exit выставлен в 0 в 30_takeover.sh (глобальное свойство;
# здесь его НЕ трогаем, иначе init хоста снова стартует свою анимацию).
/system/bin/bootanimation > /data/anim.log 2>&1 &
sleep 2

# Диагностика анимации: видно ли её вообще и в каком состоянии панель.
echo "[Pivoted Root] bootanim: pid=$(pidof bootanimation 2>/dev/null)"
echo "  nobootanimation=$(getprop debug.sf.nobootanimation) quiescent=$(getprop ro.boot.quiescent)"
echo "  service.bootanim.exit=$(getprop service.bootanim.exit)"
for b in /sys/class/backlight/*; do
    [ -d "$b" ] || continue
    echo "  panel $b: bl_power=$(cat "$b/bl_power" 2>/dev/null) brightness=$(cat "$b/brightness" 2>/dev/null) max=$(cat "$b/max_brightness" 2>/dev/null)"
done
echo "--- anim.log ---"
tail -n 20 /data/anim.log 2>/dev/null
echo "--- end anim.log ---"

echo "[Pivoted Root] Starting guest wificond..."
/system/bin/wificond > /data/wificond.log 2>&1 &
sleep 1

echo "[Pivoted Root] App storage sweeper..."
if [ -x /system/bin/setsid ]; then
    setsid /system/bin/sh /data/local/tmp/app_storage_loop.sh < /dev/null > /dev/null 2>&1 &
else
    /system/bin/sh /data/local/tmp/app_storage_loop.sh < /dev/null > /dev/null 2>&1 &
fi

echo "[Pivoted Root] Launching guest Zygote & SystemServer..."
if [ -s /data/origing-si/guest_sdk ]; then
    # The environment-based launcher validates its private socket mount
    # and refuses to replace an already existing endpoint.
    exec /system/bin/sh /data/origing-si/guest_classpath.sh "$(cat /data/origing-si/guest_sdk)" /data/zygote_exec
fi
echo "[Pivoted Root] Cleaning stale zygote sockets..."
# Legacy launcher expects these sockets to be removed after host shutdown.
rm -f /dev/socket/zygote /dev/socket/usap_pool_primary 2>/dev/null || true
exec /data/zygote_exec
