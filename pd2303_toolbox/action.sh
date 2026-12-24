#!/system/bin/sh
# pd2303_toolbox/action.sh - KernelSU Action quick apply

MODDIR="${0%/*}"
echo "=== PD2303 功能增强与维护工具箱 ==="
/system/bin/sh "$MODDIR/bin/toolbox_ctl.sh" apply_all
echo "完成，点击「打开」进入精装 WebUI 面板。"
exit 0
