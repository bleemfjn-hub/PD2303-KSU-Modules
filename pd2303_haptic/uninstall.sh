#!/system/bin/sh
# uninstall.sh - 卸载模块时 100% 无损恢复原厂马达波形与系统触感强度

MODDIR="${0%/*}"
if [ -f "$MODDIR/scripts/ctl.sh" ]; then
  sh "$MODDIR/scripts/ctl.sh" revert >/dev/null 2>&1
fi
# 清理运行态与日志（有意保留 baseline/ 原厂只读基线快照，防止免重启重复安装时基线被污染）
rm -rf /data/adb/pd2303_haptic/logs /data/adb/pd2303_haptic/config.env /data/adb/pd2303_haptic/custom_waves.conf 2>/dev/null
exit 0
