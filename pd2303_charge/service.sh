#!/system/bin/sh
# service.sh — KernelSU late_start 入口
# 原则：绝不在锁外删除锁或 pid 文件；快速等待 boot_completed 后 setsid 异步启动守护即退出

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"
MODDIR="${0%/*}"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/pd2303_charge"

_i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 60 ]; do
  sleep 2
  _i=$((_i + 1))
done
sleep 4

chmod 755 "$MODDIR/bin/charge_ctl.sh" 2>/dev/null

if command -v setsid >/dev/null 2>&1; then
  setsid /system/bin/sh "$MODDIR/bin/charge_ctl.sh" boot_start </dev/null >/dev/null 2>&1 &
else
  /system/bin/sh "$MODDIR/bin/charge_ctl.sh" boot_start </dev/null >/dev/null 2>&1 &
fi

exit 0
