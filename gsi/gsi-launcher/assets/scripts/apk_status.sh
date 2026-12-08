#!/system/bin/sh
# =====================================================================
# apk_status.sh — снимок состояния для APK (одним root-вызовом).
# Формат: key=value, по одной строке. Безопасно: только чтение.
# =====================================================================
STAGE="/data/local/tmp/z9_stage"
BB=$(which busybox 2>/dev/null || echo "/data/adb/ksu/bin/busybox")
[ -x "$BB" ] || BB=$(find /data/adb /system -name busybox -type f 2>/dev/null | head -n 1)

echo "root=$(id -u 2>/dev/null)"
echo "arch=$(getprop ro.product.cpu.abi 2>/dev/null)"
echo "free_kb=$(df -k /data/local/tmp 2>/dev/null | awk 'NR==2{print $4}')"
echo "battery=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null | tr -d ' \r')"
echo "host_ui=$(pidof surfaceflinger >/dev/null 2>&1 && echo 1 || echo 0)"
echo "stage=$([ -d "$STAGE" ] && echo 1 || echo 0)"
echo "image_present=$([ -f "$STAGE/system.raw" ] && echo 1 || echo 0)"
echo "image_size=$(stat -c%s "$STAGE/system.raw" 2>/dev/null)"
PROFILE_STATUS=$(sh "$STAGE/apk_image_profile.sh" status 2>/dev/null)
if [ -n "$PROFILE_STATUS" ]; then
    printf '%s\n' "$PROFILE_STATUS"
else
    MARKER=$(cat "$STAGE/.image_verified" 2>/dev/null | tr -d ' \r')
    case "$MARKER" in
        local:*)
            # Маркер от предыдущей версии или изменившийся inode. Хеш
            # будет пересчитан перед запуском и до сброса гостевых данных.
            if [ -s "$STAGE/system.raw" ]; then echo "image_ready=1"; fi
            ;;
        *) echo "image_verified=$MARKER" ;;
    esac
fi
USERDATA_NAME=$(sh "$STAGE/apk_image_profile.sh" userdata 2>/dev/null)
case "$USERDATA_NAME" in userdata|userdata-xgsi|userdata-evox) ;; *) USERDATA_NAME=userdata ;; esac
USERDATA="$STAGE/$USERDATA_NAME.img"
echo "userdata_present=$([ -f "$USERDATA" ] && echo 1 || echo 0)"
echo "userdata_size=$(stat -c%s "$USERDATA" 2>/dev/null)"
echo "userdata_used_kb=$(du -k "$USERDATA" 2>/dev/null | awk '{print $1}')"
echo "userdata_dirty=$([ -f "$STAGE/${USERDATA_NAME}_dirty" ] && echo 1 || echo 0)"
echo "session_start=$(cat "$STAGE/data/session_start" 2>/dev/null | tr -d ' \r')"
echo "session_end=$(cat "$STAGE/data/session_end" 2>/dev/null | tr -d ' \r')"
echo "session_reason=$(cat "$STAGE/data/session_reason" 2>/dev/null | tr -d '\r\n')"
echo "active_guest=$([ -f "$STAGE/data/session_start" ] && [ ! -f "$STAGE/data/session_end" ] && echo 1 || echo 0)"
