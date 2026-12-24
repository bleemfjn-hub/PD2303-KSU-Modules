#!/system/bin/sh
# action.sh — KernelSU 管理器「执行」按钮入口（无阻塞、可直传参）
# 用法：
#   action.sh          -> 输出运行状态（若引擎异常自动自愈重启）
#   action.sh start    -> 启动扬声器均衡器
#   action.sh stop     -> 停止扬声器均衡器
#   action.sh restart  -> 重启扬声器均衡器
#   action.sh revert   -> 一键无损还原原厂外放

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"
MODDIR="${0%/*}"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/pd2303_eq"
CTL="$MODDIR/scripts/ctl.sh"

if [ ! -f "$CTL" ]; then
  echo "错误：未找到 $CTL"
  exit 1
fi

case "$1" in
  start|stop|restart|revert|apply_preset|set_eq|set_opt|status_ui|status_human|log_ui)
    /system/bin/sh "$CTL" "$@"
    exit $?
    ;;
  "")
    # 若处于异常状态，自动尝试一次自愈重启
    _st="$(/system/bin/sh "$CTL" status_ui 2>/dev/null)"
    case "$_st" in
      *"engine=Error"*)
        echo "检测到音频引擎异常，正在自动重启自愈..."
        /system/bin/sh "$CTL" restart
        sleep 1
        ;;
    esac
    /system/bin/sh "$CTL" status_human
    echo ""
    echo "提示：在 KernelSU 模块页点「打开」进入可视化 WebUI 调音面板。"
    echo "快捷命令："
    echo "  sh $CTL restart  # 重启均衡器引擎"
    echo "  sh $CTL revert   # 一键无损还原原厂"
    exit 0
    ;;
  *)
    /system/bin/sh "$CTL" "$@"
    exit $?
    ;;
esac
