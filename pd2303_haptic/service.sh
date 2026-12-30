#!/system/bin/sh
# service.sh - 0 常驻守护：开机一次性写入已选触感波形后即刻退出

MODDIR="${0%/*}"
. "$MODDIR/scripts/common.sh"

# 等待开机完成（最多 90 秒）
i=0
ready=0
while [ $i -lt 90 ]; do
  bc="$(getprop sys.boot_completed 2>/dev/null)"
  if [ "$bc" = "1" ] && [ -w "$HAPTICS_DBG/effect2/fifo/samples" ]; then
    ready=1
    break
  fi
  sleep 1
  i=$((i + 1))
done

if [ "$ready" = "1" ]; then
  log_msg "BOOT: 系统与 haptics debugfs 就绪 (耗时 ${i}s)，准备一次性写入"
  sleep 2
  sh "$MODDIR/scripts/ctl.sh" boot_apply >/dev/null 2>&1
else
  log_msg "ERR: 开机等待 90s 超时，boot_completed=$(getprop sys.boot_completed 2>/dev/null) 节点不可写，跳过写入"
fi
exit 0
