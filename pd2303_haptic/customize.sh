#!/system/bin/sh
# customize.sh - PD2303 线性马达果味触感调校安装脚本

ui_print "=========================================="
ui_print "  PD2303 线性马达果味触感调校 v1.4.1"
ui_print "  Author: 酷安 @skyfjn"
ui_print "=========================================="

DEV="$(getprop ro.product.device 2>/dev/null)"
MODEL="$(getprop ro.product.model 2>/dev/null)"
ui_print "- 设备检测: ${MODEL:-unknown} (${DEV:-unknown})"

if [ "$DEV" != "PD2303" ] && [ "$MODEL" != "V2303A" ]; then
  ui_print "! 警告: 当前设备非 PD2303，将继续安装但请谨慎核对硬件节点"
fi

if [ ! -e "/sys/kernel/debug/haptics/effect2/fifo/samples" ]; then
  ui_print "! 未检测到 /sys/kernel/debug/haptics/effect2/fifo/samples"
  ui_print "! 请确认 debugfs 已挂载且内核支持 qcom-hv-haptics"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/scripts/common.sh" 0 0 0755
set_perm "$MODPATH/scripts/waves.sh" 0 0 0755
set_perm "$MODPATH/scripts/ctl.sh" 0 0 0755

mkdir -p /data/adb/pd2303_haptic/baseline /data/adb/pd2303_haptic/logs

if [ -e "/sys/kernel/debug/haptics/effect2/fifo/samples" ]; then
  ui_print "- 正在封存原厂基线并免重启热加载推荐档 (清脆果味)..."
  sh "$MODPATH/scripts/ctl.sh" boot_apply >/dev/null 2>&1
  ui_print "- 热加载完成，无需重启，可直接打开 KSU WebUI 试震体验！"
fi

ui_print "=========================================="
