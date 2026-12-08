#!/system/bin/sh
# =====================================================================
# apk_wipe_data.sh — сброс ТОЛЬКО гостевой /data (userdata.img).
# Host /data и host-контроль $STAGE/data (session_*, pid, логи) не
# затрагиваются. Вызывается лишь после явного подтверждения.
# =====================================================================
STAGE="/data/local/tmp/z9_stage"
ROOTFS="$STAGE/rootfs"
BB=$(which busybox 2>/dev/null || echo "/data/adb/ksu/bin/busybox")
[ -x "$BB" ] || BB=$(find /data/adb /system -name busybox -type f 2>/dev/null | head -n 1)
[ "$STAGE" = "/data/local/tmp/z9_stage" ] || { echo "FATAL: STAGE"; exit 2; }
[ "$(id -u)" = "0" ] || { echo "FATAL: нужен root"; exit 3; }
[ -d "$STAGE" ] || { echo "FATAL: нет stage"; exit 4; }
USERDATA_NAME=$(sh "$STAGE/apk_image_profile.sh" wipe) || exit 4
case "$USERDATA_NAME" in userdata|userdata-xgsi|userdata-evox) ;; *) exit 4 ;; esac
USERDATA="$STAGE/$USERDATA_NAME.img"
DIRTY="$STAGE/${USERDATA_NAME}_dirty"

# Если образ ещё смонтирован (аварийный выход), сначала отцепляем его.
if [ -x "$BB" ]; then
    $BB umount -l "$ROOTFS/data" 2>/dev/null || true
    for l in $($BB losetup -a 2>/dev/null | grep -F "$USERDATA" | cut -d: -f1); do
        $BB losetup -d "$l" 2>/dev/null || true
    done
else
    umount -l "$ROOTFS/data" 2>/dev/null || true
    for l in $(losetup -a 2>/dev/null | grep -F "$USERDATA" | cut -d: -f1); do
        losetup -d "$l" 2>/dev/null || true
    done
fi

rm -f "$USERDATA" "$DIRTY" || { echo "FATAL: rm userdata.img"; exit 5; }
echo "WIPE_OK"
