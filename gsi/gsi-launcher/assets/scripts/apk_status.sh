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
MARKER=$(cat "$STAGE/.image_verified" 2>/dev/null | tr -d ' \r')
if [ -n "$MARKER" ] && [ "$MARKER" = "$(stat -c 'local:%i:%s:%Y' "$STAGE/system.raw" 2>/dev/null)" ]; then
    echo "image_ready=1"
else
    echo "image_verified=$MARKER"
fi
echo "userdata_present=$([ -f "$STAGE/userdata.img" ] && echo 1 || echo 0)"
echo "userdata_size=$(stat -c%s "$STAGE/userdata.img" 2>/dev/null)"
echo "userdata_used_kb=$(du -k "$STAGE/userdata.img" 2>/dev/null | awk '{print $1}')"
echo "userdata_dirty=$([ -f "$STAGE/userdata_dirty" ] && echo 1 || echo 0)"
echo "session_start=$(cat "$STAGE/data/session_start" 2>/dev/null | tr -d ' \r')"
echo "session_end=$(cat "$STAGE/data/session_end" 2>/dev/null | tr -d ' \r')"
echo "session_reason=$(cat "$STAGE/data/session_reason" 2>/dev/null | tr -d '\r\n')"
echo "active_guest=$([ -f "$STAGE/data/session_start" ] && [ ! -f "$STAGE/data/session_end" ] && echo 1 || echo 0)"
