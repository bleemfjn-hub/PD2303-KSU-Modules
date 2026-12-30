#!/system/bin/sh
# action.sh - KernelSU 模块操作按钮：快速轮换触感档位并试震反馈

MODDIR="${0%/*}"
. "$MODDIR/scripts/common.sh"

load_cfg
case "$PROFILE" in
  crisp_apple)  NEXT="soft_fine";    NAME="静音轻柔" ;;
  soft_fine)    NEXT="punchy_tight"; NAME="扎实机械" ;;
  punchy_tight) NEXT="stock";        NAME="原厂还原" ;;
  *)            NEXT="crisp_apple";  NAME="清脆果味 (推荐)" ;;
esac

echo "=========================================="
echo "  PD2303 线性马达果味触感调校"
echo "=========================================="
echo "- 当前档位: $PROFILE -> 切换为: $NAME ($NEXT)"

out="$(sh "$MODDIR/scripts/ctl.sh" apply "$NEXT" 2>&1)"
echo "- 执行结果: $out"

# 播放一次系统轻点试震反馈
sh "$MODDIR/scripts/ctl.sh" test_vib tick >/dev/null 2>&1
echo "- 已触发试震反馈 (0 常驻进程，免重启生效)"
echo "- 更多精调与 A/B 对比请打开模块 WebUI"
echo "=========================================="
