#!/system/bin/sh
# common.sh - PD2303 线性马达调校公共函数库（纯 POSIX/mksh，0 守护）

DATA_DIR="/data/adb/pd2303_haptic"
BASE_DIR="$DATA_DIR/baseline"
LOG_DIR="$DATA_DIR/logs"
LOG_FILE="$LOG_DIR/haptic.log"
CFG_FILE="$DATA_DIR/config.env"
CUSTOM_FILE="$DATA_DIR/custom_waves.conf"
HAPTICS_DBG="/sys/kernel/debug/haptics"
HAPTICS_SYS="/sys/class/qcom-haptics"
EFFECT_IDS="1 2 3 4 5 6 7 8"
VMAX_MIN=5500
VMAX_MAX=9000
LOG_MAX_BYTES=65536

mkdir -p "$DATA_DIR" "$BASE_DIR" "$LOG_DIR" 2>/dev/null

# 零 fork 读取 /sys 单行值（规避 /proc 1 字节截断仅用 cat，/sys 用内建 read）
sys_read() {
  local _v=""
  if [ -r "$1" ]; then
    IFS= read -r _v < "$1" 2>/dev/null
  fi
  printf '%s' "$_v"
}

# 日志写入与自动轮转（上限 64KB，保留最近 80 行）
log_msg() {
  local ts sz
  ts="$(date '+%m-%d %H:%M:%S' 2>/dev/null)"
  printf '[%s] %s\n' "$ts" "$1" >> "$LOG_FILE" 2>/dev/null
  if [ -f "$LOG_FILE" ]; then
    sz="$(wc -c < "$LOG_FILE" 2>/dev/null)"
    case "$sz" in
      ''|*[!0-9]*) sz=0 ;;
    esac
    if [ "$sz" -gt "$LOG_MAX_BYTES" ]; then
      tail -n 80 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && mv -f "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null
    fi
  fi
}

# 安全整数钳位（严格匹配可选前导负号，防 "-" / "1-2" 穿透）
clamp_int() {
  local v="$1" mn="$2" mx="$3"
  case "$v" in
    ''|'-') v="$mn" ;;
    -*)
      case "${v#-}" in
        ''|*[!0-9]*) v="$mn" ;;
      esac
      ;;
    *[!0-9]*) v="$mn" ;;
  esac
  if [ "$v" -lt "$mn" ]; then v="$mn"; fi
  if [ "$v" -gt "$mx" ]; then v="$mx"; fi
  printf '%s' "$v"
}

# 原厂基线防污染封存（仅首次执行，绝不覆写已封存基线）
ensure_baseline() {
  if [ -f "$BASE_DIR/.sealed" ]; then
    return 0
  fi
  if [ ! -r "$HAPTICS_DBG/effect2/fifo/samples" ]; then
    log_msg "ERR: debugfs haptics 节点不可读，跳过基线封存"
    return 1
  fi
  local id d
  for id in $EFFECT_IDS; do
    d="$HAPTICS_DBG/effect$id"
    [ -d "$d" ] || continue
    mkdir -p "$BASE_DIR/effect$id"
    cat "$d/fifo/samples" > "$BASE_DIR/effect$id/fifo_samples" 2>/dev/null
    cat "$d/fifo/period" > "$BASE_DIR/effect$id/fifo_period" 2>/dev/null
    cat "$d/vmax_mv" > "$BASE_DIR/effect$id/vmax_mv" 2>/dev/null
    cat "$d/lra_auto_res_en" > "$BASE_DIR/effect$id/lra_auto_res_en" 2>/dev/null
    cat "$d/brake/enable" > "$BASE_DIR/effect$id/brake_enable" 2>/dev/null
    cat "$d/brake/mode" > "$BASE_DIR/effect$id/brake_mode" 2>/dev/null
    cat "$d/brake/samples" > "$BASE_DIR/effect$id/brake_samples" 2>/dev/null
    cat "$d/brake/sine_gain" > "$BASE_DIR/effect$id/brake_sine_gain" 2>/dev/null
  done
  # 非空完整性校验：严防瞬态读失败导致空基线被永久封存
  if [ ! -s "$BASE_DIR/effect2/fifo_samples" ] || [ ! -s "$BASE_DIR/effect2/vmax_mv" ]; then
    rm -rf "$BASE_DIR/effect"* 2>/dev/null
    log_msg "ERR: 原厂基线备份校验失败 (effect2 文件为空)，已回滚未封存"
    return 1
  fi

  local st
  st="$(settings get secure haptic_feedback_intensity_stepless 2>/dev/null)"
  case "$st" in
    ''|null|*[!0-9]*) st="123" ;;
  esac
  printf '%s\n' "$st" > "$BASE_DIR/stepless_intensity"

  # 仅首次封存时缓存一次出厂校准 f0 与阻抗，避免后续状态轮询重复触发硬件测频/测阻
  local hw_type f0_hz res_ohm
  hw_type="$(sys_read "$HAPTICS_SYS/is_need_cali" | sed -n 's/.*Type:"\([^"]*\)".*/\1/p')"
  [ -n "$hw_type" ] || hw_type="X-LRA 081524"
  f0_hz="$(sys_read "$HAPTICS_SYS/cali_f0" | sed -n 's/.*freqency#ok#\([0-9.]*\)#.*/\1/p')"
  [ -n "$f0_hz" ] || f0_hz="240.9"
  res_ohm="$(sys_read "$HAPTICS_SYS/resis_f0" | sed -n 's/.*resistance#ok#\([0-9.]*\)#.*/\1/p')"
  [ -n "$res_ohm" ] || res_ohm="9.500"
  printf "HW_TYPE='%s'\nHW_F0='%s'\nHW_RES='%s'\n" "$hw_type" "$f0_hz" "$res_ohm" > "$BASE_DIR/hw_info"

  date '+%Y-%m-%d %H:%M:%S' > "$BASE_DIR/.sealed"
  log_msg "OK: 原厂基线已防污染封存 (effect1-8 + stepless=$st f0=${f0_hz}Hz res=${res_ohm}Ω)"
  return 0
}

# 默认配置加载（与 v1.2.1 前端默认值严格一致）
load_cfg() {
  PROFILE="crisp_apple"
  AUTOSTART="1"
  HW_BRAKE="1"
  SC_KBD="1"
  SC_NAV="1"
  SC_SYS="1"
  CUSTOM_SHARP="100"
  CUSTOM_BRAKE="34"
  CUSTOM_VMAX="8600"
  if [ -f "$CFG_FILE" ]; then
    . "$CFG_FILE" 2>/dev/null
  fi
}

save_cfg() {
  cat > "$CFG_FILE.tmp" <<EOF
PROFILE='$PROFILE'
AUTOSTART='$AUTOSTART'
HW_BRAKE='$HW_BRAKE'
SC_KBD='$SC_KBD'
SC_NAV='$SC_NAV'
SC_SYS='$SC_SYS'
CUSTOM_SHARP='$CUSTOM_SHARP'
CUSTOM_BRAKE='$CUSTOM_BRAKE'
CUSTOM_VMAX='$CUSTOM_VMAX'
EOF
  mv -f "$CFG_FILE.tmp" "$CFG_FILE"
}

# 还原单个 effect 到原厂基线（含非空校验与失败日志）
restore_effect() {
  local id="$1"
  local b="$BASE_DIR/effect$id"
  local d="$HAPTICS_DBG/effect$id"
  if [ ! -s "$b/fifo_samples" ] || [ ! -d "$d" ]; then
    log_msg "ERR: restore_effect($id) 缺少基线或目标目录"
    return 1
  fi
  cat "$b/fifo_samples" > "$d/fifo/samples" 2>/dev/null || { log_msg "ERR: restore_effect($id) 写 samples 失败"; return 1; }
  [ -s "$b/vmax_mv" ] && cat "$b/vmax_mv" > "$d/vmax_mv" 2>/dev/null
  [ -s "$b/lra_auto_res_en" ] && cat "$b/lra_auto_res_en" > "$d/lra_auto_res_en" 2>/dev/null
  [ -s "$b/brake_enable" ] && cat "$b/brake_enable" > "$d/brake/enable" 2>/dev/null
  return 0
}

# 写入单个 effect 的安全波形（自动钳位 vmax_mv <= 9000，lra_auto_res_en 固定 0，记录失败日志）
write_effect() {
  local id="$1"
  local wave="$2"
  local vmax="$3"
  local brk="$4"
  local d="$HAPTICS_DBG/effect$id"
  if [ ! -d "$d" ]; then
    log_msg "ERR: write_effect($id) 目录不存在"
    return 1
  fi
  vmax="$(clamp_int "$vmax" "$VMAX_MIN" "$VMAX_MAX")"
  [ "$brk" = "1" ] || brk="0"
  if ! printf '%s\n' "$wave" > "$d/fifo/samples" 2>/dev/null; then
    log_msg "ERR: write_effect($id) 写 fifo/samples 失败"
    return 1
  fi
  printf '%s\n' "$vmax" > "$d/vmax_mv" 2>/dev/null || log_msg "WARN: write_effect($id) 写 vmax_mv=$vmax 失败"
  printf '0\n' > "$d/lra_auto_res_en" 2>/dev/null
  printf '%s\n' "$brk" > "$d/brake/enable" 2>/dev/null
  return 0
}

# 计算某 effect 当前有效非零波形末尾索引（用于状态看板显示脉冲时长 ms）
effect_active_len() {
  local id="$1"
  local f="$HAPTICS_DBG/effect$id/fifo/samples"
  [ -r "$f" ] || { printf '0'; return; }
  awk '{
    last=0;
    for (i=1; i<=NF; i++) {
      if ($i != 0 && $i != "0") last=i;
    }
    print last;
  }' "$f" 2>/dev/null
}
