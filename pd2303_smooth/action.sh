#!/system/bin/sh
# action.sh — KernelSU 管理器「执行」按钮入口（无阻塞、可直传参）
# 用法：
#   action.sh            -> 输出完整运行状态与生效核验（无阻塞安全退出）
#   action.sh apply      -> 立即应用当前档位优化
#   action.sh revert     -> 一键还原原厂
#   action.sh regroup    -> 重新归组 SurfaceFlinger 与相机 HAL
#   action.sh fstrim     -> 执行一次安全 fstrim /data
#   action.sh dexopt     -> 精选核心包 speed-profile 编译（4 重门禁）
#   action.sh diag_export -> 导出诊断 CSV 到 /sdcard/Download/pd2303_smooth_diag

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"
MODDIR="${0%/*}"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/pd2303_smooth"
CTL="$MODDIR/bin/smooth_ctl.sh"

if [ ! -f "$CTL" ]; then
  echo "错误：未找到 $CTL"
  exit 1
fi

ARG="$1"
case "$ARG" in
  apply|revert|regroup|fstrim|dexopt|status|start|stop|diag_export|diag_clear)
    /system/bin/sh "$CTL" "$ARG"
    exit $?
    ;;
  "")
    /system/bin/sh "$CTL" status_human
    echo ""
    echo "提示：在 KernelSU 模块页点「打开」进入可视化 WebUI 控制面板。"
    echo "命令行快捷指令："
    echo "  sh $CTL set mode balanced  # 均衡顺滑"
    echo "  sh $CTL set mode camera    # 影像高响应"
    echo "  sh $CTL set mode game      # 游戏性能"
    echo "  sh $CTL revert             # 一键还原原厂"
    echo "  sh $CTL fstrim             # 安全 fstrim /data"
    exit 0
    ;;
  *)
    /system/bin/sh "$CTL" "$@"
    exit $?
    ;;
esac
