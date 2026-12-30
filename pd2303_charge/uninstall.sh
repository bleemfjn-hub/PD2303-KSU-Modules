#!/system/bin/sh
# uninstall.sh — 卸载时安全停止守护、释放 USER_IBAT（若存在）并清理状态目录

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"
MODDIR="${0%/*}"
STATEDIR="/data/adb/pd2303_charge"

if [ -f "$MODDIR/bin/charge_ctl.sh" ]; then
  /system/bin/sh "$MODDIR/bin/charge_ctl.sh" revert >/dev/null 2>&1
elif [ -w "/sys/kernel/debug/pmic-votable/USER_IBAT/force_active" ]; then
  printf '0' > /sys/kernel/debug/pmic-votable/USER_IBAT/force_active 2>/dev/null
fi

rm -rf "$STATEDIR" 2>/dev/null
exit 0
