#!/system/bin/sh
# action.sh — KernelSU 管理器「执行」按钮入口（无阻塞）

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"
MODDIR="${0%/*}"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/pd2303_charge"
CTL="$MODDIR/bin/charge_ctl.sh"

if [ ! -f "$CTL" ]; then
  echo "错误：未找到 $CTL"
  exit 1
fi

ARG="$1"
case "$ARG" in
  start|apply|stop|revert|status|status_human|status_ui)
    /system/bin/sh "$CTL" "$ARG"
    exit $?
    ;;
  "")
    /system/bin/sh "$CTL" status_human
    echo ""
    echo "提示：在 KernelSU 模块页点「打开」进入可视化 WebUI 控制面板。"
    echo "命令行快捷指令："
    echo "  sh $CTL set mode smart  # 智能双态（亮屏防卡 + 熄屏满速）"
    echo "  sh $CTL set mode turbo  # 全极速满血（亮/熄屏全拉满 14.6A）"
    echo "  sh $CTL set mode cool   # 仅亮屏防卡（熄屏原厂）"
    echo "  sh $CTL revert          # 一键恢复原厂并停止守护"
    exit 0
    ;;
  *)
    /system/bin/sh "$CTL" "$@"
    exit $?
    ;;
esac
