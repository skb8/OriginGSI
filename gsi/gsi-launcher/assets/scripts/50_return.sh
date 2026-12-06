#!/system/bin/sh
# =====================================================================
# 50_return.sh  —  остановка контейнера и восстановление host UI
# Устройство: iQOO Z9 Turbo (OriginOS 16)
#
# БЕЗОПАСНОСТЬ ДАННЫХ:
#  [БЕЗОПАСНО] никакие /data-данные host не затрагиваются.
#  [БЕЗОПАСНО] host vold / apexd / audioserver НЕ трогаются (имена
#              совпадают с гостевыми — kill по имени запрещён для них).
#  Самый чистый возврат — перезагрузка; скрипт делает "мягкую" попытку.
#
# ВАЖНО: ctl.start работает только в permissive (init проверяет SELinux).
# Поэтому сначала стартуем сервисы, и только потом возвращаем Enforcing.
#
# Запуск: su -c 'sh /data/local/tmp/z9_stage/50_return.sh'
# =====================================================================
STAGE="/data/local/tmp/z9_stage"
ROOTFS="$STAGE/rootfs"
USERDATA_NAME=$(cat "$STAGE/data/session_userdata" 2>/dev/null)
case "$USERDATA_NAME" in userdata|userdata-xgsi) ;; *) USERDATA_NAME=userdata ;; esac
USERDATA="$STAGE/$USERDATA_NAME.img"
DIRTY="$STAGE/${USERDATA_NAME}_dirty"
BB=$(which busybox 2>/dev/null || echo "/data/adb/ksu/bin/busybox")
[ -x "$BB" ] || BB=$(find /data/adb /system -name busybox -type f 2>/dev/null | head -n 1)
RP=$(which resetprop 2>/dev/null)
[ -x "$RP" ] || for c in /data/adb/ksu/bin/resetprop /data/adb/magisk/resetprop; do
    [ -x "$c" ] && RP="$c" && break
done
export BB STAGE ROOTFS

# APK: фиксируем время возврата host (длительность сессии).
date +%s > "$STAGE/data/session_end" 2>/dev/null || true

# --- Надёжное определение гостевых процессов -------------------------------
# НЕЛЬЗЯ определять гостя по подстроке "z9_stage" в /proc/<pid>/mountinfo:
# 20_prepare.sh монтирует rootfs и payload-loop'ы в HOST-namespace, поэтому
# эта строка есть у КАЖДОГО host-процесса. В 1.7.3 такой фильтр вернул 965
# процессов, kill -9 убил host vold, init сработал reboot_on_failure
# (reason=vold-failed) и устройство перезагрузилось.
# Точный признак контейнерного mount-namespace: pivot_root в 40_inner.sh
# оставляет старый root смонтированным в /postinstall. В host-namespace
# такой точки монтирования нет (20_prepare создаёт только $ROOTFS/postinstall
# как каталог), поэтому совпасть с host-процессом фильтр не может.
# is_guest_pid — та же проверка для одиночных PID (keystore2).
# Проверено на устройстве (unshare+pivot_root dry-run): readlink/stat
# /proc/<pid>/root в чужом mount-ns ненадёжны (возвращают "/" и не тот dev).
# Поэтому вторичные признаки — /postinstall и loop-root из $STAGE.
GUEST_LOOPS=" $($BB losetup -a 2>/dev/null | $BB grep -F "$STAGE/" | $BB cut -d: -f1 | $BB tr '\n' ' ')"

is_guest_pid() {
    _p=$1
    case "$_p" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_p" -gt 1 ] || return 1
    [ "$_p" = "$$" ] && return 1
    $BB grep -q " /postinstall " "/proc/$_p/mountinfo" 2>/dev/null && return 0
    _src=$($BB awk '$5=="/" {print $10; exit}' "/proc/$_p/mountinfo" 2>/dev/null)
    case "$GUEST_LOOPS" in
        *" $_src "*) return 0 ;;
    esac
    return 1
}

# Весь вывод — в отдельный persistent-лог: после сброса видно, на каком шаге
# мягкий возврат остановился. Раньше лог уходил только в volpanic.log.
RLOG="$STAGE/data/return.log"
mkdir -p "$STAGE/data" 2>/dev/null || true
echo "=== RETURN TO ORIGINOS $(date) ===" >>"$RLOG"
exec >>"$RLOG" 2>&1
log() { echo "[$(date +%H:%M:%S)] $*"; }

# Держим панель включённой, пока host SF не поднимется: иначе после убийства
# гостевого SF экран гаснет, и PMIC/gh-watchdog может сбросить устройство
# раньше, чем 50_return успеет вернуть host UI.
panel_on() {
    for bl in /sys/class/backlight/*; do
        [ -e "$bl/bl_power" ] || continue
        echo 0 > "$bl/bl_power" 2>/dev/null || true
        [ "$(cat "$bl/brightness" 2>/dev/null)" = "0" ] \
            && echo "${PANEL_BRIGHT:-4000}" > "$bl/brightness" 2>/dev/null || true
    done
}

log "=== RETURN TO ORIGINOS ==="

# 0. Снимаем авто-возврат и его keepalive.
#    ВАЖНО: busybox sh часто "exec"-ит последнюю команду в `sh -c "...; sh
#    50_return.sh"`, поэтому auto_return.pid может указывать на НАС САМИХ
#    ($$). Раньше kill -9 себя же убивал скрипт сразу после заголовка —
#    именно поэтому auto_return.log содержал только "=== RETURN ===".
rm -f "$STAGE/data/keepalive"
if [ -f "$STAGE/data/auto_return.pid" ]; then
    APID=$(cat "$STAGE/data/auto_return.pid" 2>/dev/null)
    if [ -n "$APID" ] && [ "$APID" != "$$" ]; then
        pkill -9 -P "$APID" 2>/dev/null || true
        kill -9 "$APID" 2>/dev/null || true
    fi
    rm -f "$STAGE/data/auto_return.pid"
fi
if [ -f "$STAGE/data/volpanic.pid" ]; then
    VPID=$(cat "$STAGE/data/volpanic.pid" 2>/dev/null)
    [ -n "$VPID" ] && kill -9 "$VPID" 2>/dev/null || true
    rm -f "$STAGE/data/volpanic.pid"
fi
pkill -9 -f "volpanic_run.sh" 2>/dev/null || true

# Health-watchdog APK: снимаем, чтобы не сработал во время/после возврата.
if [ -f "$STAGE/data/watchdog.pid" ]; then
    WPID=$(cat "$STAGE/data/watchdog.pid" 2>/dev/null)
    [ -n "$WPID" ] && kill -9 "$WPID" 2>/dev/null || true
    rm -f "$STAGE/data/watchdog.pid"
fi
pkill -9 -f "[h]ealth_watchdog_run.sh" 2>/dev/null || true

# USB-ADB keeper больше не нужен: host system_server сейчас поднимется и
# сам применит persist.sys.usb.config. Если оставить keeper, он будет
# драться с framework за sys.usb.config.
if [ -f "$STAGE/data/usb_keeper.pid" ]; then
    UKPID=$(cat "$STAGE/data/usb_keeper.pid" 2>/dev/null)
    [ -n "$UKPID" ] && kill -9 "$UKPID" 2>/dev/null || true
    rm -f "$STAGE/data/usb_keeper.pid"
fi
pkill -9 -f "[u]sb_keeper_run.sh" 2>/dev/null || true

# Touch keeper: снимаем force-режим vendor-тача, чтобы host-фреймворк
# снова управлял lcd_on/жестами сам.
if [ -f "$STAGE/data/touch_keeper.pid" ]; then
    TKID=$(cat "$STAGE/data/touch_keeper.pid" 2>/dev/null)
    [ -n "$TKID" ] && kill -9 "$TKID" 2>/dev/null || true
    rm -f "$STAGE/data/touch_keeper.pid"
fi
pkill -9 -f "[t]ouch_keeper_run.sh" 2>/dev/null || true
VTS=/sys/class/vts/vivo_ts/status
[ -w "$VTS/force_normal" ] && echo 0 > "$VTS/force_normal" 2>/dev/null || true

# 1. Гасим suppressor по pid-файлу (30_takeover.sh пишет его при старте).
#    Резервный вариант — поиск по cmdline (busybox тоже матчится).
if [ -f "$STAGE/data/suppressor.pid" ]; then
    SPID=$(cat "$STAGE/data/suppressor.pid" 2>/dev/null)
    [ -n "$SPID" ] && kill -9 "$SPID" 2>/dev/null || true
    rm -f "$STAGE/data/suppressor.pid"
fi
for p in /proc/[0-9]*; do
    [ -r "$p/cmdline" ] || continue
    if tr '\0' ' ' < "$p/cmdline" 2>/dev/null | grep -q "init.svc.zygote_secondary"; then
        kill -9 "${p#/proc/}" 2>/dev/null || true
    fi
done

# 2. Убиваем гостевые процессы.
#    ЗАПРЕЩЕНО убивать по имени: vold, apexd, audioserver, cameraserver,
#    media.player, vendor.* — они общие с host и не были остановлены.
# Гостевые процессы: один grep по всем mountinfo (быстро, ~1000 файлов).
guest_pids() {
    $BB grep -l " /postinstall " /proc/[0-9]*/mountinfo 2>/dev/null \
        | $BB sed 's#^/proc/##; s#/mountinfo$##'
}
# Медленный резерв (на случай, если гость отмонтировал /postinstall):
# проверяем корень каждого процесса. Запускаем только если контейнер
# действительно смонтирован — иначе это лишние секунды при пустом возврате.
guest_pids_slow() {
    for p in /proc/[0-9]*; do
        _g=${p#/proc/}
        is_guest_pid "$_g" && echo "$_g"
    done
}
GPIDS=$(guest_pids)
if [ -z "$GPIDS" ] && { $BB grep -q " $ROOTFS/data " /proc/self/mountinfo 2>/dev/null \
        || $BB losetup -a 2>/dev/null | $BB grep -qF "$USERDATA"; }; then
    GPIDS=$(guest_pids_slow)
fi
if [ -n "$GPIDS" ]; then
    echo "guest processes: $(echo $GPIDS | wc -w) — останавливаю"
    for gp in $GPIDS; do
        echo "  kill $gp $(tr '\0' ' ' < "/proc/$gp/cmdline" 2>/dev/null | cut -c1-90)"
    done
    kill -9 $GPIDS 2>/dev/null || true
    panel_on
    sleep 2
    panel_on
else
    echo "Контейнер не активен (гостевых процессов нет) — host не трогаю."
fi

# 2a. СРАЗУ поднимаем host surfaceflinger, не дожидаясь unmount/netd.
#     Раньше экран оставался чёрным 20-30 с, и устройство успевало уйти в
#     сброс по watchdog. ctl.start требует permissive.
ORIG_ENF=$(cat "$STAGE/data/orig_enforcing" 2>/dev/null)
if [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
    if ! setenforce 0 2>/dev/null; then
        for T in /data/adb/magisk/magiskpolicy /data/adb/ksu/bin/magiskpolicy \
                 /data/adb/ap/bin/magiskpolicy; do
            [ -x "$T" ] && "$T" --live "permissive *" 2>/dev/null || true
        done
        K=$(which ksud 2>/dev/null || echo /data/adb/ksu/bin/ksud)
        [ -x "$K" ] || K=/data/adb/ksud
        [ -x "$K" ] && "$K" sepolicy patch "permissive *" 2>/dev/null || true
        setenforce 0 2>/dev/null || true
    fi
    echo "SELinux for ctl.start: $(getenforce 2>/dev/null || echo unknown)"
fi

# Навигация: 30_takeover.sh ставил qemu.hw.mainkeys=0 для гостевого navbar.
# Host DisplayPolicy читает это свойство при создании system_server, поэтому
# возвращаем исходное значение ДО старта host zygote.
if [ -f "$STAGE/data/orig_mainkeys" ]; then
    OMK=$(cat "$STAGE/data/orig_mainkeys" 2>/dev/null)
    [ -n "$OMK" ] && setprop qemu.hw.mainkeys "$OMK" 2>/dev/null || true
    rm -f "$STAGE/data/orig_mainkeys"
    echo "qemu.hw.mainkeys restored to $(getprop qemu.hw.mainkeys)"
else
    setprop qemu.hw.mainkeys 1 2>/dev/null || true
fi

panel_on
setprop ctl.start surfaceflinger 2>/dev/null || echo "!!! ctl.start surfaceflinger: отказ"
sleep 2

# 2b. keystore2: возвращаем host-экземпляр ДО старта host zygote
#     (system_server сразу обращается к keystore при разблокировке user 0).
#     Гостевой экземпляр уже погашен в шаге 2.
if [ -f "$STAGE/data/keystore_host_stopped" ]; then
    # Гостевой keystore2 уже убит выше вместе со всем контейнером; на всякий
    # случай добиваем только тот, что реально в гостевом namespace, чтобы
    # никогда не тронуть host-экземпляр.
    for kp in $(pidof keystore2 2>/dev/null); do
        is_guest_pid "$kp" && kill -9 "$kp" 2>/dev/null || true
    done
    sleep 1
    setprop ctl.start keystore2 2>/dev/null || echo "!!! ctl.start keystore2: отказ"
    i=0
    while [ "$i" -lt 40 ]; do
        # service check (не list): list зовёт каждый сервис и виснет на мёртвых.
        service check android.security.maintenance >/dev/null 2>&1 && break
        i=$((i + 1))
        sleep 0.25
    done
    if service check android.security.maintenance >/dev/null 2>&1; then
        echo "host keystore2 возвращён (pid=$(pidof keystore2 2>/dev/null))"
    else
        echo "!!! host keystore2 не зарегистрировался"
    fi
    rm -f "$STAGE/data/keystore_host_stopped"
else
    # Маркера нет — host keystore2 и не останавливался; на всякий случай
    # ctl.start идемпотентен и не тронет уже работающий сервис.
    pidof keystore2 >/dev/null 2>&1 || setprop ctl.start keystore2 2>/dev/null || true
fi

# 3. Сбрасываем гостевой образ и аккуратно отмонтируем его.
#    umount без -l: данные должны дойти до ext4; -l только как fallback.
#    dirty-флаг снимаем только после чистого umount+detach; иначе следующий
#    запуск обязан прогнать e2fsck.
WAS_MOUNTED=0
$BB grep -q " $ROOTFS/data " /proc/self/mountinfo 2>/dev/null && WAS_MOUNTED=1
if [ "$WAS_MOUNTED" = "1" ]; then
    # Гостевые логи живут в userdata.img. Сохраняем их в host-контроль
    # $STAGE/data, иначе после umount они станут недоступны.
    for f in zygote_stderr.log sf_stderr.log anim.log wificond.log \
             app_storage.log boot_failures.log aconfigd.log keystore2.log; do
        [ -f "$ROOTFS/data/$f" ] \
            && cp -f "$ROOTFS/data/$f" "$STAGE/data/$f" 2>/dev/null || true
    done
    sync
    i=0
    while [ "$i" -lt 5 ]; do
        $BB umount "$ROOTFS/data" 2>/dev/null && break
        i=$((i + 1))
        sleep 1
    done
    if $BB grep -q " $ROOTFS/data " /proc/self/mountinfo 2>/dev/null; then
        $BB umount -l "$ROOTFS/data" 2>/dev/null || true
    fi
fi
# Namespace контейнера уничтожается асинхронно: loop может быть ещё занят
# сразу после kill -9, поэтому отцепляем с повторами.
i=0
while [ "$i" -lt 12 ]; do
    BUSY=$($BB losetup -a 2>/dev/null | grep -F "$USERDATA" | cut -d: -f1)
    [ -z "$BUSY" ] && break
    for l in $BUSY; do
        $BB losetup -d "$l" 2>/dev/null || true
    done
    i=$((i + 1))
    sleep 0.5
done
if ! $BB grep -q " $ROOTFS/data " /proc/self/mountinfo 2>/dev/null \
        && ! $BB losetup -a 2>/dev/null | grep -q -F "$USERDATA"; then
    rm -f "$DIRTY" 2>/dev/null || true
else
    echo "guest /data не отцеплен — dirty-флаг оставлен для e2fsck"
fi

# 3a. Снимаем mount-и rootfs и payload-loop'ы.
$BB umount -l "$ROOTFS/system/xbin" 2>/dev/null || true
for l in $($BB losetup -a 2>/dev/null | grep -E "system\.raw|payload.*\.img" | cut -d: -f1); do
    # [БЕЗОПАСНО] detach только loop-ов, указывающих на наши образы в $STAGE
    $BB umount -l "$ROOTFS/apex" 2>/dev/null || true
    $BB umount -l "$ROOTFS/dev" 2>/dev/null || true
    $BB umount -l "$ROOTFS" 2>/dev/null || true
    $BB losetup -d "$l" 2>/dev/null || true
done

# 3b. netd общий с гостем. Гостевые сети (netId 100+) остаются в netd, и
#     host получает "File exists" -> без Wi-Fi/мобайла/DNS; кроме того,
#     destroy на этом ядре может зависнуть и не дать 50_return дойти до
#     старта UI. Перезапускаем netd (init поднимет заново): in-memory
#     состояние сетей очищается, host system_server ниже создаст свои.
kill -9 $(pidof netd) 2>/dev/null || true
for i in $(seq 1 40); do
    sleep 0.5
    timeout 2 ndc interface list >/dev/null 2>&1 && break
done
echo "netd restarted: pid=$(pidof netd)"

# 4. Стартуем host zygote (SF уже запущен в 2a) и остальные сервисы.
panel_on
setprop ctl.start zygote 2>/dev/null || echo "!!! ctl.start zygote: отказ"
sleep 2
setprop ctl.start cameraserver 2>/dev/null || echo "!!! ctl.start cameraserver: отказ"
# Sensors HAL не гасится (30_takeover оставляет его работать), но ctl.start
# идемпотентен и полезен, если HAL почему-то остановился.
setprop ctl.start vendor.sensors-hal-multihal 2>/dev/null || true

# 5. Ждём host system_server. Панель всё это время держим включённой.
i=0
while [ "$i" -lt 20 ]; do
    panel_on
    pidof system_server >/dev/null 2>&1 && break
    i=$((i + 1))
    sleep 1
done
echo "host UI: system_server=$(pidof system_server 2>/dev/null) zygote=$(pidof zygote64 2>/dev/null) sf=$(pidof surfaceflinger 2>/dev/null)"

# 5a. Если SF/zygote не поднялись — один повтор ctl.start (иногда init
#     пропускает первый запрос после смены SELinux).
if ! pidof surfaceflinger >/dev/null 2>&1 || ! pidof system_server >/dev/null 2>&1; then
    echo "host UI не поднялся — повторный ctl.start"
    setprop ctl.start surfaceflinger 2>/dev/null || true
    sleep 2
    setprop ctl.start zygote 2>/dev/null || true
    i=0
    while [ "$i" -lt 15 ]; do
        panel_on
        pidof system_server >/dev/null 2>&1 && break
        i=$((i + 1))
        sleep 1
    done
    echo "host UI retry: system_server=$(pidof system_server 2>/dev/null) zygote=$(pidof zygote64 2>/dev/null) sf=$(pidof surfaceflinger 2>/dev/null)"
fi

# 5b. WiFi: 30_takeover.sh останавливал host wificond (его место занимал
#     гостевой). Возвращаем host-сервисы и включаем Wi-Fi, иначе wlan0
#     остаётся DOWN после выхода из контейнера.
setprop ctl.start wificond 2>/dev/null || true
setprop ctl.start wpa_supplicant 2>/dev/null || true
i=0
while [ "$i" -lt 10 ]; do
    if timeout 5 cmd wifi set-wifi-enabled enabled >/dev/null 2>&1; then
        break
    fi
    i=$((i + 1))
    sleep 1
done
echo "WiFi: wificond=$(getprop init.svc.wificond) supplicant=$(getprop init.svc.wpa_supplicant) wlan0=$(ip -4 addr show wlan0 2>/dev/null | grep -o 'state [A-Z]*' | head -n1)"
# 6. Переинициализируем USB-конфиг: если gadget развалился из-за смерти
#    host system_server, UsbDeviceManager при старте применит конфиг заново.
USBCFG=$(getprop persist.sys.usb.config 2>/dev/null)
[ -n "$USBCFG" ] && setprop sys.usb.config "$USBCFG" 2>/dev/null || true
# 7. Ждём, пока host UI немного устоится, и только потом снимаем wakelock.
#    Если отпустить suspend раньше, чем system_server возьмёт свои wakelock'и,
#    устройство может уйти в сон и его сбросит PMIC-watchdog.
sleep 3
panel_on
[ -w /sys/power/wake_unlock ] && echo "z9_gsi_session" > /sys/power/wake_unlock 2>/dev/null || true
# 7b. gh-watchdog ВРЕМЕННО НЕ включаем обратно. Попытка записать 0 во время
#    мягкого возврата (host UI ещё инициализируется) приводила к сбросу
#    устройства, хотя host почти поднялся. 30_takeover снова выключит его
#    при следующем запуске; до перезагрузки он остаётся disabled.
GHW=/sys/bus/platform/drivers/gh-watchdog/hypervisor:qcom,gh-watchdog/disable
[ -e "$GHW" ] && echo "gh-watchdog: остаётся disabled до перезагрузки"
# 8. Возвращаем исходный SELinux. Восстанавливаем только если host изначально
#    был Enforcing (флаг пишет 30_takeover.sh).
if [ "$ORIG_ENF" = "1" ] && [ "$(getenforce 2>/dev/null)" = "Permissive" ]; then
    setenforce 1 2>/dev/null && echo "SELinux restored: Enforcing"
fi
rm -f "$STAGE/data/orig_enforcing" 2>/dev/null || true
echo "SELinux: $(getenforce 2>/dev/null || echo unknown)"
echo "=== Done. Надёжный вариант восстановления: reboot ==="
