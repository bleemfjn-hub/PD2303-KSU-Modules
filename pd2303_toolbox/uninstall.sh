#!/system/bin/sh
# pd2303_toolbox/uninstall.sh - Cleanly restore everything to stock

MODDIR="${0%/*}"
if [ -x "$MODDIR/bin/toolbox_ctl.sh" ]; then
    /system/bin/sh "$MODDIR/bin/toolbox_ctl.sh" restore_all >/dev/null 2>&1
fi
pm uninstall com.pd2303.spatial3d >/dev/null 2>&1 || true
pm uninstall com.pd2303.foldmultitask >/dev/null 2>&1 || true
rm -rf /data/adb/pd2303_toolbox 2>/dev/null
exit 0
