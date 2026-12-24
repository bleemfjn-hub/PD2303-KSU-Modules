#!/system/bin/sh
# uninstall.sh — 卸载时安全停止可选守护、还原原厂节点并清理状态目录

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"
MODDIR="${0%/*}"
STATEDIR="/data/adb/pd2303_smooth"

if [ -f "$MODDIR/bin/smooth_ctl.sh" ]; then
  /system/bin/sh "$MODDIR/bin/smooth_ctl.sh" revert >/dev/null 2>&1
fi

rm -rf "$STATEDIR" 2>/dev/null
exit 0
