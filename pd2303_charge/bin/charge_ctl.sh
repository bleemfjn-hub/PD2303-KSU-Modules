#!/system/bin/sh
# ==============================================================================
#  pd2303_charge · bin/charge_ctl.sh (v1.2.2)
#  vivo X Fold3 (PD2303 / SM8550) 双态智能充电 + 单/双电芯通用自适应 & 三轨健康度引擎
#
#  核心设计原则：
#    1. 严格模块隔离：仅操作充电子系统 (pmic-votable/USER_IBAT)，绝不触碰任何 CPU / WALT / uclamp / 内存 / F2FS / 音频节点
#    2. 安全分级自适应：
#       - pd2303_full：实证 PD2303 USER_IBAT 单位为 batt_scale 百分比 (100 = 5400mA)，保留完整双态控温 + 50% 类旁路超凉档
#       - monitor_only：其他单/双电芯安卓机型自动降级为纯只读监测 + 功率曲线/效率/ETA/瓶颈诊断 + 三轨健康度，绝不盲写未知节点
#    3. 三轨电池健康度并行采集：
#       - ① 原厂健康度 (OEM SOH / 未暴露明确提示)
#       - ② 库仑计 BMS 健康度 (charge_full / design，智能防双电芯容量重复翻倍)
#       - ③ 真实充/放电实测健康度 (charge_counter 事件锚点，ΔSOC≥25% 动态置信度加权，息屏 0 唤醒)
#    4. 跨软重启防堆叠：ctl.lock + daemon.lock 四重校验 (boot_id:pid:starttime:cmdline)
#    5. 零 fork 热路径：/proc/sys/* 走 cat 防 mksh 1字节截断，/sys/* 走内建 read，拔线息屏彻底休眠
# ==============================================================================

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"

CMD="$1"
ARG1="$2"
ARG2="$3"

SCRIPT_PATH="$0"
MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd)"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/pd2303_charge"

# 可选测试桩根目录覆盖（真机运行时为空，零额外开销）
SYSROOT="${CHARGE_SYSROOT:-}"
STATEDIR="${CHARGE_STATEDIR:-/data/adb/pd2303_charge}"
CFG="$STATEDIR/config.conf"
STATE="$STATEDIR/state.conf"
HW_CACHE="$STATEDIR/hw.cache"
EST_FILE="$STATEDIR/est_health.conf"
LOG_FILE="$STATEDIR/run.log"
TRACE_FILE="$STATEDIR/charge_trace.csv"
SESSIONS_FILE="$STATEDIR/sessions.tsv"
HEALTH_HIST="$STATEDIR/health_history.tsv"
CTL_LOCK="$STATEDIR/ctl.lock"
DAEMON_LOCK="$STATEDIR/daemon.lock"
LOG_MAX=262144
TRACE_MAX=524288
SESSIONS_MAX=30
HEALTH_HIST_MAX=60

VOT_ROOT="${SYSROOT}/sys/kernel/debug/pmic-votable"
VOT_IBAT="$VOT_ROOT/USER_IBAT"
VOT_ACT="$VOT_IBAT/force_active"
VOT_VAL="$VOT_IBAT/force_val"
PSY_ROOT="${SYSROOT}/sys/class/power_supply"
CMS_ROOT="${SYSROOT}/sys/class/cms_class"

AWK_BIN="/system/bin/awk"
[ -x "$AWK_BIN" ] || AWK_BIN="$(command -v awk 2>/dev/null || echo awk)"

mkdir -p "$STATEDIR" 2>/dev/null
chmod 700 "$STATEDIR" 2>/dev/null

CR="$(printf '\r')"
TAB="$(printf '\t')"
_LOG_BYTES=0
if [ -f "$LOG_FILE" ]; then
  _LOG_BYTES="$(wc -c < "$LOG_FILE" 2>/dev/null)"
  case "$_LOG_BYTES" in ''|*[!0-9]*) _LOG_BYTES=0 ;; esac
fi
_TRACE_BYTES=0
if [ -f "$TRACE_FILE" ]; then
  _TRACE_BYTES="$(wc -c < "$TRACE_FILE" 2>/dev/null)"
  case "$_TRACE_BYTES" in ''|*[!0-9]*) _TRACE_BYTES=0 ;; esac
fi

# ------------------------------------------------------------------------------
# 1. 零 fork 基础原语
# ------------------------------------------------------------------------------
is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_int() {
  case "$1" in
    ''|'-') return 1 ;;
    -*[!0-9]*|*[!0-9-]*) return 1 ;;
    *)
      case "${1#-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
      esac
      ;;
  esac
}

rd_one() {
  _V=""
  [ -r "$1" ] || return 1
  case "$1" in
    */proc/sys/*)
      _V="$(cat "$1" 2>/dev/null)"
      _V="${_V%%
*}"
      _V="${_V%"$CR"}"
      ;;
    *)
      IFS=" $TAB" read -r _V < "$1" 2>/dev/null
      _V="${_V%"$CR"}"
      ;;
  esac
  [ -n "$_V" ]
}

rd_line() {
  _V=""
  [ -r "$1" ] || return 1
  IFS= read -r _V < "$1" 2>/dev/null
  _V="${_V%"$CR"}"
  [ -n "$_V" ]
}

getprop_val() {
  _gp_k="$1"
  if [ -n "${CHARGE_MOCK_PROPS:-}" ] && [ -r "$CHARGE_MOCK_PROPS" ]; then
    while IFS='=' read -r _mk _mv || [ -n "$_mk" ]; do
      if [ "$_mk" = "$_gp_k" ]; then
        printf '%s' "${_mv%"$CR"}"
        return 0
      fi
    done < "$CHARGE_MOCK_PROPS"
    return 0
  fi
  getprop "$_gp_k" 2>/dev/null
}

up_sec() {
  _UP=0
  if [ -r "${SYSROOT}/proc/uptime" ]; then
    IFS=". " read -r _UP _ < "${SYSROOT}/proc/uptime" 2>/dev/null
  elif [ -r /proc/uptime ]; then
    IFS=". " read -r _UP _ < /proc/uptime 2>/dev/null
  else
    _UP="$(date '+%s' 2>/dev/null)"
  fi
  is_uint "$_UP" || _UP=0
}

norm_mah() {
  _nm="$1"
  is_int "$_nm" || { printf '0'; return 1; }
  [ "$_nm" -lt 0 ] && _nm=$((- _nm))
  if [ "$_nm" -gt 100000 ]; then
    printf '%d' "$((_nm / 1000))"
  else
    printf '%d' "$_nm"
  fi
}

fmt_mc() {
  _fm="$1"
  is_int "$_fm" || { printf '-'; return; }
  _neg=""
  if [ "$_fm" -lt 0 ]; then
    _neg="-"
    _fm=$((- _fm))
  fi
  _d=$((_fm / 100))
  printf '%s%d.%d' "$_neg" "$((_d / 10))" "$((_d % 10))"
}

fmt_pct1() {
  _fp_num="$1"; _fp_den="$2"
  if ! is_uint "$_fp_num" || ! is_uint "$_fp_den" || [ "$_fp_den" -le 0 ]; then
    printf '0.0'
    return 1
  fi
  _fp_x=$(( (_fp_num * 1000 + _fp_den / 2) / _fp_den ))
  printf '%d.%d' "$((_fp_x / 10))" "$((_fp_x % 10))"
}

log_msg() {
  _lm_msg="$1"
  up_sec
  _lm_line="[up=${_UP}s] $_lm_msg"
  _LOG_BYTES=$((_LOG_BYTES + ${#_lm_line} + 1))
  if [ "$_LOG_BYTES" -ge "$LOG_MAX" ]; then
    mv -f "$LOG_FILE" "${LOG_FILE}.1" 2>/dev/null
    _LOG_BYTES=$(( ${#_lm_line} + 1 ))
  fi
  printf '%s\n' "$_lm_line" >> "$LOG_FILE" 2>/dev/null
}

# ------------------------------------------------------------------------------
# 2. 硬件拓扑与能力分级探测（开机探测一次，按 boot_id 缓存，防双电芯翻倍）
# ------------------------------------------------------------------------------
ensure_debugfs() {
  if [ -z "$SYSROOT" ] && [ ! -d "$VOT_ROOT" ]; then
    mount -t debugfs none /sys/kernel/debug 2>/dev/null
  fi
  [ -w "$VOT_ACT" ] && [ -w "$VOT_VAL" ]
}

ensure_hw_cache() {
  _hw_boot=""
  if rd_one "${SYSROOT}/proc/sys/kernel/random/boot_id"; then
    _hw_boot="$_V"
  elif rd_one /proc/sys/kernel/random/boot_id; then
    _hw_boot="$_V"
  else
    _hw_boot="nobootid"
  fi

  if [ -r "$HW_CACHE" ]; then
    _hw_h=""
    IFS= read -r _hw_h < "$HW_CACHE" 2>/dev/null
    _hw_h="${_hw_h%"$CR"}"
    if [ "$_hw_h" = "BOOT=$_hw_boot" ]; then
      . "$HW_CACHE" 2>/dev/null
      return 0
    fi
  fi

  HW_MODEL="$(getprop_val ro.product.model)"
  HW_DEVICE="$(getprop_val ro.product.device)"
  HW_PLAT="$(getprop_val ro.board.platform)"
  [ -n "$HW_MODEL" ] || HW_MODEL="Android"
  [ -n "$HW_DEVICE" ] || HW_DEVICE="generic"

  HAS_CMS=0
  [ -d "$CMS_ROOT" ] && HAS_CMS=1
  HAS_PMOS=0
  [ -r "$CMS_ROOT/chg_pmos_temp" ] && HAS_PMOS=1

  IS_PD2303=0
  case "$HW_DEVICE:$HW_MODEL:$HW_PLAT" in
    *PD2303*|*V2303A*) IS_PD2303=1 ;;
    *kalama*) [ "$HAS_CMS" -eq 1 ] && IS_PD2303=1 ;;
  esac

  CAP_TIER="monitor_only"
  if [ "$IS_PD2303" -eq 1 ] && ensure_debugfs; then
    CAP_TIER="pd2303_full"
  fi

  # 主聚合电池与 USB 节点探测
  PSY_BAT="battery"
  for _cand in battery bms BAT0; do
    if [ -d "$PSY_ROOT/$_cand" ]; then
      PSY_BAT="$_cand"
      break
    fi
  done
  PSY_USB="usb"
  for _cand in usb ac charger dc pc_port; do
    if [ -d "$PSY_ROOT/$_cand" ]; then
      PSY_USB="$_cand"
      break
    fi
  done

  # 电芯拓扑自动探测（智能排除聚合/虚拟节点，防止容量翻倍）
  CELL_TOPO="single"
  PSY_MAIN=""
  PSY_SUB=""
  if [ -d "$PSY_ROOT/sm_bms_sub" ]; then
    CELL_TOPO="dual"
    PSY_SUB="sm_bms_sub"
    [ -d "$PSY_ROOT/sm_bms_main" ] && PSY_MAIN="sm_bms_main"
  else
    _cell_cnt=0
    _c1=""; _c2=""
    for _p in "$PSY_ROOT"/*; do
      [ -d "$_p" ] || continue
      _bn="${_p##*/}"
      case "$_bn" in
        battery|bms|main|parallel|fg_common|cms|usb|ac|dc|wireless|mcu|vde|display|fuelsummary|ucsi*|vfcs*|charger|pc_port)
          continue
          ;;
      esac
      rd_one "$_p/type" || continue
      [ "$_V" = "Battery" ] || continue
      if [ -r "$_p/charge_full" ] || [ -r "$_p/voltage_now" ]; then
        _cell_cnt=$((_cell_cnt + 1))
        [ "$_cell_cnt" -eq 1 ] && _c1="$_bn"
        [ "$_cell_cnt" -eq 2 ] && _c2="$_bn"
      fi
    done
    if [ "$_cell_cnt" -eq 2 ]; then
      CELL_TOPO="dual"
      PSY_MAIN="$_c1"
      PSY_SUB="$_c2"
    fi
  fi

  # 设计容量自适应（避开 PD2303 QRD 占位值 4391000）
  DESIGN_TYP=5000
  DESIGN_RATED=5000
  DESIGN_SRC="默认估算"
  if [ "$IS_PD2303" -eq 1 ]; then
    DESIGN_TYP=5500
    DESIGN_RATED=5400
    DESIGN_SRC="PD2303标称"
  else
    _d_raw=0
    if rd_one "$PSY_ROOT/$PSY_BAT/charge_full_design" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
      _d_raw="$(norm_mah "$_V")"
    elif rd_one "$PSY_ROOT/bms/charge_full_design" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
      _d_raw="$(norm_mah "$_V")"
    fi
    if is_uint "$_d_raw" && [ "$_d_raw" -ge 1000 ] && [ "$_d_raw" -le 15000 ]; then
      DESIGN_TYP="$_d_raw"
      DESIGN_RATED="$_d_raw"
      DESIGN_SRC="内核标称"
    else
      _cf_raw=0
      if rd_one "$PSY_ROOT/$PSY_BAT/charge_full" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
        _cf_raw="$(norm_mah "$_V")"
      fi
      if is_uint "$_cf_raw" && [ "$_cf_raw" -ge 1000 ] && [ "$_cf_raw" -le 15000 ]; then
        DESIGN_TYP="$_cf_raw"
        DESIGN_RATED="$_cf_raw"
        DESIGN_SRC="满充参考"
      fi
    fi
  fi

  # 温区自适应探测
  _s_tmax=""; _s_shell=""; _s_skin=""; _s_board=""; _s_batt=""; _u_therm=""; _u_zone=""
  _n_tmax=""; _n_shell=""; _n_skin=""; _n_board=""; _n_batt=""
  for _tz in "${SYSROOT}"/sys/class/thermal/thermal_zone*; do
    [ -r "$_tz/type" ] || continue
    rd_one "$_tz/type" || continue
    case "$_V" in
      tz_shell_tmax) _s_tmax="$_tz/temp"; _n_tmax="$_V" ;;
      tz_shell|shell_therm|shell_back|shell_front) [ -z "$_s_shell" ] && { _s_shell="$_tz/temp"; _n_shell="$_V"; } ;;
      skin-msm-therm|quiet_therm|skin_therm) [ -z "$_s_skin" ] && { _s_skin="$_tz/temp"; _n_skin="$_V"; } ;;
      board_temp|xo-therm|xo_therm) [ -z "$_s_board" ] && { _s_board="$_tz/temp"; _n_board="$_V"; } ;;
      batt_therm|battery) [ -z "$_s_batt" ] && { _s_batt="$_tz/temp"; _n_batt="$_V"; } ;;
      usb-therm|conn-therm) _u_therm="$_tz/temp" ;;
      usb) [ -z "$_u_zone" ] && _u_zone="$_tz/temp" ;;
    esac
  done
  if [ -n "$_s_tmax" ]; then
    TZ_SHELL_PATH="$_s_tmax"; TZ_SHELL_NAME="$_n_tmax"
  elif [ -n "$_s_shell" ]; then
    TZ_SHELL_PATH="$_s_shell"; TZ_SHELL_NAME="$_n_shell"
  elif [ -n "$_s_skin" ]; then
    TZ_SHELL_PATH="$_s_skin"; TZ_SHELL_NAME="$_n_skin"
  elif [ -n "$_s_board" ]; then
    TZ_SHELL_PATH="$_s_board"; TZ_SHELL_NAME="$_n_board"
  elif [ -n "$_s_batt" ]; then
    TZ_SHELL_PATH="$_s_batt"; TZ_SHELL_NAME="$_n_batt"
  else
    TZ_SHELL_PATH=""; TZ_SHELL_NAME="电池温区"
  fi
  TZ_USB_PATH="${_u_therm:-$_u_zone}"

  # 屏幕亮灭感知自适应探测
  SCREEN_MODE="prop"
  BL_PATH=""
  BL_MAX=255
  if [ -r "${SYSROOT}/sys/class/drm/card0-DSI-1/dpms" ] && [ -r "${SYSROOT}/sys/class/drm/card0-DSI-2/dpms" ]; then
    SCREEN_MODE="dual_dsi"
  else
    for _bl in "${SYSROOT}"/sys/class/backlight/*/brightness; do
      [ -r "$_bl" ] || continue
      SCREEN_MODE="single_bl"
      BL_PATH="$_bl"
      _bl_dir="${_bl%/brightness}"
      if rd_one "$_bl_dir/max_brightness" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
        BL_MAX="$_V"
      fi
      break
    done
    if [ "$SCREEN_MODE" = "prop" ] && [ -r "${SYSROOT}/sys/class/drm/card0-DSI-1/dpms" ]; then
      SCREEN_MODE="single_dsi"
    fi
  fi

  {
    printf 'BOOT=%s\n' "$_hw_boot"
    printf 'HW_MODEL="%s"\n' "$HW_MODEL"
    printf 'HW_DEVICE="%s"\n' "$HW_DEVICE"
    printf 'HW_PLAT="%s"\n' "$HW_PLAT"
    printf 'IS_PD2303=%s\n' "$IS_PD2303"
    printf 'CAP_TIER="%s"\n' "$CAP_TIER"
    printf 'CELL_TOPO="%s"\n' "$CELL_TOPO"
    printf 'PSY_BAT="%s"\n' "$PSY_BAT"
    printf 'PSY_MAIN="%s"\n' "$PSY_MAIN"
    printf 'PSY_SUB="%s"\n' "$PSY_SUB"
    printf 'PSY_USB="%s"\n' "$PSY_USB"
    printf 'HAS_CMS=%s\n' "$HAS_CMS"
    printf 'HAS_PMOS=%s\n' "$HAS_PMOS"
    printf 'DESIGN_TYP=%s\n' "$DESIGN_TYP"
    printf 'DESIGN_RATED=%s\n' "$DESIGN_RATED"
    printf 'DESIGN_SRC="%s"\n' "$DESIGN_SRC"
    printf 'TZ_SHELL_PATH="%s"\n' "$TZ_SHELL_PATH"
    printf 'TZ_SHELL_NAME="%s"\n' "$TZ_SHELL_NAME"
    printf 'TZ_USB_PATH="%s"\n' "$TZ_USB_PATH"
    printf 'SCREEN_MODE="%s"\n' "$SCREEN_MODE"
    printf 'BL_PATH="%s"\n' "$BL_PATH"
    printf 'BL_MAX=%s\n' "$BL_MAX"
  } > "$HW_CACHE" 2>/dev/null
  chmod 600 "$HW_CACHE" 2>/dev/null
}

read_plugged_online() {
  _ONLINE_VAL=0
  if rd_one "$PSY_ROOT/$PSY_USB/online" && [ "$_V" = "1" ]; then
    _ONLINE_VAL=1; return 0
  fi
  if rd_one "$PSY_ROOT/ac/online" && [ "$_V" = "1" ]; then
    _ONLINE_VAL=1; return 0
  fi
  if rd_one "$PSY_ROOT/wireless/online" && [ "$_V" = "1" ]; then
    _ONLINE_VAL=1; return 0
  fi
  if rd_one "$PSY_ROOT/$PSY_BAT/status"; then
    case "$_V" in
      Charging|Full) _ONLINE_VAL=1; return 0 ;;
    esac
  fi
  return 1
}

# 充电曲线 CSV 采样（仅插电时每 10s 及状态切换写入，拔线零 I/O，512KiB 自动轮转）
trace_row() {
  _tr_en="$1"; _tr_scr="$2"; _tr_phase="$3"; _tr_va="$4"; _tr_scale="$5"
  _tr_tb="$6"; _tr_tsub="$7"; _tr_tsh="$8"; _tr_tusb="$9"; _tr_tpmos="${10}"
  _tr_online="${11}"; _tr_fchg="${12}"
  [ "$_tr_en" = "1" ] || return 0

  if [ ! -s "$TRACE_FILE" ]; then
    _tr_hdr="uptime_s,time,soc,online,fchg,screen,phase,va,scale,fcc_ma,in_mv,in_ma,in_w,bat_mv,bat_ma,sub_ma,bat_w,t_batt,t_sub,t_shell,t_usb,t_pmos"
    printf '%s\n' "$_tr_hdr" > "$TRACE_FILE" 2>/dev/null
    chmod 600 "$TRACE_FILE" 2>/dev/null
    _TRACE_BYTES=$(( ${#_tr_hdr} + 1 ))
  fi

  _tr_soc=0; rd_one "$PSY_ROOT/$PSY_BAT/capacity" && is_uint "$_V" && _tr_soc="$_V"
  _tr_uv=0; rd_one "$PSY_ROOT/$PSY_USB/voltage_now" && is_int "$_V" && _tr_uv="$_V"
  _tr_ui=0; rd_one "$PSY_ROOT/$PSY_USB/current_now" && is_int "$_V" && _tr_ui="$_V"
  _tr_bv=0; rd_one "$PSY_ROOT/$PSY_BAT/voltage_now" && is_int "$_V" && _tr_bv="$_V"
  _tr_bi=0; rd_one "$PSY_ROOT/$PSY_BAT/current_now" && is_int "$_V" && _tr_bi="$_V"
  _tr_si=0
  if [ "$CELL_TOPO" = "dual" ] && [ -n "$PSY_SUB" ]; then
    rd_one "$PSY_ROOT/$PSY_SUB/current_now" && is_int "$_V" && _tr_si="$_V"
  fi

  _tr_umv=$((_tr_uv / 1000))
  _tr_uma=$((_tr_ui / 1000)); [ "$_tr_uma" -lt 0 ] && _tr_uma=$((- _tr_uma))
  _tr_in_mw=$((_tr_umv * _tr_uma / 1000))
  _tr_in_w="$((_tr_in_mw / 1000)).$(( (_tr_in_mw % 1000) / 100 ))"

  _tr_bmv=$((_tr_bv / 1000))
  _tr_bma=$((_tr_bi / 1000))
  _tr_bma_abs="$_tr_bma"; [ "$_tr_bma_abs" -lt 0 ] && _tr_bma_abs=$((- _tr_bma_abs))
  _tr_bat_mw=$((_tr_bmv * _tr_bma_abs / 1000))
  _tr_bat_w="$((_tr_bat_mw / 1000)).$(( (_tr_bat_mw % 1000) / 100 ))"

  _tr_fcc=0
  if [ -r "$VOT_ROOT/DCHG_FCC/status" ]; then
    _tr_fcc="$(grep -m1 "effective=" "$VOT_ROOT/DCHG_FCC/status" 2>/dev/null | sed 's/.*v=//')"
    is_uint "$_tr_fcc" || _tr_fcc=0
  fi
  _tr_wt="$(date '+%m-%d %H:%M:%S' 2>/dev/null)"

  _tr_line="${_UP},${_tr_wt},${_tr_soc},${_tr_online},${_tr_fchg},${_tr_scr},${_tr_phase},${_tr_va},${_tr_scale},${_tr_fcc},${_tr_umv},${_tr_uma},${_tr_in_w},${_tr_bmv},${_tr_bma},$((_tr_si / 1000)),${_tr_bat_w},$(fmt_mc "$_tr_tb"),$(fmt_mc "$_tr_tsub"),$(fmt_mc "$_tr_tsh"),$(fmt_mc "$_tr_tusb"),$(fmt_mc "$_tr_tpmos")"
  _TRACE_BYTES=$((_TRACE_BYTES + ${#_tr_line} + 1))
  if [ "$_TRACE_BYTES" -ge "$TRACE_MAX" ]; then
    mv -f "$TRACE_FILE" "${TRACE_FILE}.1" 2>/dev/null
    printf '%s\n' "uptime_s,time,soc,online,fchg,screen,phase,va,scale,fcc_ma,in_mv,in_ma,in_w,bat_mv,bat_ma,sub_ma,bat_w,t_batt,t_sub,t_shell,t_usb,t_pmos" > "$TRACE_FILE" 2>/dev/null
    _TRACE_BYTES=$(( ${#_tr_line} + 140 ))
  fi
  printf '%s\n' "$_tr_line" >> "$TRACE_FILE" 2>/dev/null
}

# ------------------------------------------------------------------------------
# 3. 配置与运行态管理
# ------------------------------------------------------------------------------
ensure_cfg() {
  if [ ! -f "$CFG" ]; then
    {
      printf 'mode=smart\n'
      printf 'on_scale_0=100\n'
      printf 'on_scale_1=75\n'
      printf 'on_scale_2=55\n'
      printf 'on_scale_3=35\n'
      printf 'on_hard_scale=25\n'
      printf 'off_scale_0=300\n'
      printf 'off_scale_1=180\n'
      printf 'off_scale_2=120\n'
      printf 'off_scale_3=50\n'
      printf 'off_delay=3\n'
      printf 'opt_trace=1\n'
    } > "$CFG" 2>/dev/null
    chmod 600 "$CFG" 2>/dev/null
    return 0
  fi
  for _kv in \
    "mode=smart" \
    "on_scale_0=100" \
    "on_scale_1=75" \
    "on_scale_2=55" \
    "on_scale_3=35" \
    "on_hard_scale=25" \
    "off_scale_0=300" \
    "off_scale_1=180" \
    "off_scale_2=120" \
    "off_scale_3=50" \
    "off_delay=3" \
    "opt_trace=1"; do
    _ck="${_kv%%=*}"
    grep -q "^${_ck}=" "$CFG" 2>/dev/null || printf '%s\n' "$_kv" >> "$CFG" 2>/dev/null
  done
}

cfg_get() {
  _cg_key="$1"; _cg_def="$2"; _cg_val=""
  if [ -r "$CFG" ]; then
    while IFS='=' read -r _cg_k _cg_v || [ -n "$_cg_k" ]; do
      if [ "$_cg_k" = "$_cg_key" ]; then
        _cg_val="${_cg_v%"$CR"}"
        break
      fi
    done < "$CFG"
  fi
  [ -n "$_cg_val" ] && printf '%s' "$_cg_val" || printf '%s' "$_cg_def"
}

cfg_set() {
  _cs_k="$1"; _cs_v="$2"
  ensure_cfg
  _cs_tmp="$CFG.tmp.$$"
  _cs_found=0
  : > "$_cs_tmp" 2>/dev/null || return 1
  while IFS='=' read -r _cs_lk _cs_lv || [ -n "$_cs_lk" ]; do
    [ -z "$_cs_lk" ] && continue
    if [ "$_cs_lk" = "$_cs_k" ]; then
      printf '%s=%s\n' "$_cs_k" "$_cs_v" >> "$_cs_tmp"
      _cs_found=1
    else
      printf '%s=%s\n' "$_cs_lk" "${_cs_lv%"$CR"}" >> "$_cs_tmp"
    fi
  done < "$CFG"
  [ "$_cs_found" -eq 0 ] && printf '%s=%s\n' "$_cs_k" "$_cs_v" >> "$_cs_tmp"
  chmod 600 "$_cs_tmp" 2>/dev/null
  mv -f "$_cs_tmp" "$CFG" 2>/dev/null
}

write_state_snap() {
  _ws_tmp="$STATE.tmp.$$"
  {
    printf 'MODE=%s\n' "$1"
    printf 'PHASE=%s\n' "$2"
    printf 'SCREEN=%s\n' "$3"
    printf 'STAGE=%s\n' "$4"
    printf 'TARGET_ACT=%s\n' "$5"
    printf 'TARGET_VAL=%s\n' "$6"
    printf 'ONLINE=%s\n' "$7"
    printf 'FCHG=%s\n' "$8"
    printf 'CONFLICT=%s\n' "$9"
    printf 'TS=%s\n' "${10}"
  } > "$_ws_tmp" 2>/dev/null
  chmod 600 "$_ws_tmp" 2>/dev/null
  mv -f "$_ws_tmp" "$STATE" 2>/dev/null
}

st_get() {
  _sg_key="$1"; _sg_def="$2"; _sg_val=""
  if [ -r "$STATE" ]; then
    while IFS='=' read -r _sg_k _sg_v || [ -n "$_sg_k" ]; do
      if [ "$_sg_k" = "$_sg_key" ]; then
        _sg_val="${_sg_v%"$CR"}"
        break
      fi
    done < "$STATE"
  fi
  [ -n "$_sg_val" ] && printf '%s' "$_sg_val" || printf '%s' "$_sg_def"
}

update_mod_desc() {
  _umd_text="$1"
  [ -n "$SYSROOT" ] && return 0
  [ -r "$MODDIR/module.prop.tpl" ] || return 0
  _umd_tmp="$MODDIR/module.prop.tmp.$$"
  {
    cat "$MODDIR/module.prop.tpl"
    printf 'description=%s\n' "$_umd_text"
  } > "$_umd_tmp" 2>/dev/null && mv -f "$_umd_tmp" "$MODDIR/module.prop" 2>/dev/null
}

# ------------------------------------------------------------------------------
# 4. 跨软重启四重校验单实例锁 (boot_id + pid + starttime + cmdline)
# ------------------------------------------------------------------------------
proc_stat_info() {
  _ps_pid="$1"
  _PSTATE=""
  _PSTART=""
  [ -r "/proc/$_ps_pid/stat" ] || return 1
  IFS= read -r _ps_raw < "/proc/$_ps_pid/stat" 2>/dev/null
  [ -n "$_ps_raw" ] || return 1
  _ps_rest="${_ps_raw##*\) }"
  [ "$_ps_rest" != "$_ps_raw" ] || return 1
  set -- $_ps_rest
  _PSTATE="$1"
  _PSTART="${20}"
  [ "$_PSTATE" != "Z" ] || return 1
  is_uint "$_PSTART" || return 1
  return 0
}

verify_owner_alive() {
  _vo_file="$1"
  _vo_tag="$2"
  _VERIFIED_PID=""
  [ -s "$_vo_file" ] || return 1
  IFS= read -r _vo_line < "$_vo_file" 2>/dev/null
  _vo_line="${_vo_line%"$CR"}"
  [ -n "$_vo_line" ] || return 1

  _vo_oifs="$IFS"; IFS=':'
  set -- $_vo_line
  IFS="$_vo_oifs"
  _vo_boot="$1"; _vo_pid="$2"; _vo_start="$3"

  rd_one "${SYSROOT}/proc/sys/kernel/random/boot_id" || rd_one /proc/sys/kernel/random/boot_id || return 1
  [ "$_vo_boot" = "$_V" ] || return 1
  is_uint "$_vo_pid" || return 1
  is_uint "$_vo_start" || return 1

  kill -0 "$_vo_pid" 2>/dev/null || return 1
  proc_stat_info "$_vo_pid" || return 1
  [ "$_PSTART" = "$_vo_start" ] || return 1

  _vo_cmd="$(tr '\0' ' ' < "/proc/$_vo_pid/cmdline" 2>/dev/null)"
  case "$_vo_cmd" in
    *"$_vo_tag"*) _VERIFIED_PID="$_vo_pid"; return 0 ;;
    *) return 1 ;;
  esac
}

acquire_lock_dir() {
  _al_ld="$1"
  _al_tag="$2"
  _al_tries=0
  while [ "$_al_tries" -lt 3 ]; do
    if mkdir "$_al_ld" 2>/dev/null; then
      rd_one "${SYSROOT}/proc/sys/kernel/random/boot_id" || rd_one /proc/sys/kernel/random/boot_id || { rmdir "$_al_ld" 2>/dev/null; return 1; }
      _al_boot="$_V"
      if proc_stat_info "$$"; then
        _al_st="$_PSTART"
      else
        _al_st="1"
      fi
      printf '%s:%s:%s\n' "$_al_boot" "$$" "$_al_st" > "$_al_ld/owner.$$" 2>/dev/null \
        && mv -f "$_al_ld/owner.$$" "$_al_ld/owner" 2>/dev/null
      IFS= read -r _al_chk < "$_al_ld/owner" 2>/dev/null
      _al_chk="${_al_chk%"$CR"}"
      if [ "$_al_chk" = "$_al_boot:$$:$_al_st" ]; then
        return 0
      fi
      rm -rf "$_al_ld" 2>/dev/null
      return 1
    fi

    [ -s "$_al_ld/owner" ] || sleep 1

    if verify_owner_alive "$_al_ld/owner" "$_al_tag"; then
      return 1
    fi

    _al_stale="${_al_ld}.stale.$$"
    if mv "$_al_ld" "$_al_stale" 2>/dev/null; then
      rm -rf "$_al_stale" 2>/dev/null
      _al_tries=$((_al_tries + 1))
      continue
    fi
    return 1
  done
  return 1
}

release_lock_dir() {
  _rl_ld="$1"
  if [ -s "$_rl_ld/owner" ]; then
    IFS= read -r _rl_own < "$_rl_ld/owner" 2>/dev/null
    case "$_rl_own" in
      *":$$:"*) rm -rf "$_rl_ld" 2>/dev/null ;;
    esac
  fi
}

# ------------------------------------------------------------------------------
# 5. 冲突检测与 pmic-votable 原语（仅 pd2303_full 生效，monitor_only 绝不写入）
# ------------------------------------------------------------------------------
detect_conflicts() {
  CONFLICTS=""
  [ "$CAP_TIER" = "pd2303_full" ] || return 0
  if [ -n "$(pidof vfcsd 2>/dev/null)" ]; then
    CONFLICTS="x200pro_charge_boost(vfcsd)"
  elif pgrep -f "x200pro_charge_boost/service.sh" >/dev/null 2>&1; then
    CONFLICTS="x200pro_charge_boost(service)"
  fi
  if rd_one "$VOT_ROOT/DCHG_FCC/force_active" && [ "$_V" = "1" ]; then
    [ -n "$CONFLICTS" ] && CONFLICTS="${CONFLICTS},DCHG_FCC_LOCKED" || CONFLICTS="DCHG_FCC_LOCKED(外部锁死)"
  fi
}

vot_release() {
  [ "$CAP_TIER" = "pd2303_full" ] || return 0
  [ -w "$VOT_ACT" ] || return 0
  _cur_a=""
  rd_one "$VOT_ACT" && _cur_a="$_V"
  if [ "$_cur_a" != "0" ]; then
    printf '0' > "$VOT_ACT" 2>/dev/null
  fi
}

sanitize_cms_factory_mode() {
  [ "$CAP_TIER" = "pd2303_full" ] || return 0
  if rd_one "$CMS_ROOT/factory_mode_state" && [ "$_V" = "1" ]; then
    printf '0' > "$CMS_ROOT/factory_mode_state" 2>/dev/null
    log_msg "sanitized leftover cms_class/factory_mode_state: 1 -> 0"
  fi
  if [ -w "$VOT_ROOT/USER_INPUT/force_active" ] && rd_one "$VOT_ROOT/USER_INPUT/force_active" && [ "$_V" != "0" ]; then
    printf '0' > "$VOT_ROOT/USER_INPUT/force_active" 2>/dev/null
    log_msg "sanitized leftover USER_INPUT/force_active -> 0"
  fi
}

vot_apply() {
  [ "$CAP_TIER" = "pd2303_full" ] || return 0
  _va_val="$1"
  is_uint "$_va_val" || return 1
  [ "$_va_val" -lt 20 ] && _va_val=20
  [ "$_va_val" -gt 350 ] && _va_val=350
  [ -w "$VOT_ACT" ] && [ -w "$VOT_VAL" ] || return 1

  _cur_a=""; _cur_v=""
  rd_one "$VOT_ACT" && _cur_a="$_V"
  rd_one "$VOT_VAL" && _cur_v="$_V"

  if [ "$_cur_a" = "1" ] && [ "$_cur_v" = "$_va_val" ]; then
    return 0
  fi

  printf '%s' "$_va_val" > "$VOT_VAL" 2>/dev/null || return 1
  printf '1' > "$VOT_ACT" 2>/dev/null || return 1
  return 0
}

# ------------------------------------------------------------------------------
# 6. 亮息屏自适应判定（双屏 DSI-{1,2} / 单屏背光 / 属性回退，零 fork 热路径）
# ------------------------------------------------------------------------------
init_screen_detect() {
  _AOD_THRESH=160
  if [ "$SCREEN_MODE" = "dual_dsi" ]; then
    if rd_one "${SYSROOT}/sys/class/backlight/panel1-backlight/max_brightness" && is_uint "$_V" && [ "$_V" -gt 1000 ]; then
      _AOD_THRESH=$((_V * 4 / 100))
      [ "$_AOD_THRESH" -lt 120 ] && _AOD_THRESH=120
    fi
  elif [ "$SCREEN_MODE" = "single_bl" ] && is_uint "$BL_MAX" && [ "$BL_MAX" -gt 0 ]; then
    _AOD_THRESH=$((BL_MAX * 4 / 100))
    [ "$_AOD_THRESH" -lt 8 ] && _AOD_THRESH=8
  fi
  _AOD_NEXT_CHK=0
  _AOD_CACHED_ON=0
}

check_screen_awake() {
  _AWAKE=0
  if [ "$SCREEN_MODE" = "dual_dsi" ]; then
    _on0=0; _on1=0; _b0=0; _b1=0
    if rd_one "${SYSROOT}/sys/class/drm/card0-DSI-1/dpms" && [ "$_V" = "On" ]; then
      if rd_one "${SYSROOT}/sys/class/backlight/panel0-backlight/brightness" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
        _on0=1; _b0="$_V"
      fi
    fi
    if rd_one "${SYSROOT}/sys/class/drm/card0-DSI-2/dpms" && [ "$_V" = "On" ]; then
      if rd_one "${SYSROOT}/sys/class/backlight/panel1-backlight/brightness" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
        _on1=1; _b1="$_V"
      fi
    fi
    if [ "$_on0" -eq 0 ] && [ "$_on1" -eq 0 ]; then
      _AOD_CACHED_ON=0; _AWAKE=0
    elif [ "$_b0" -gt "$_AOD_THRESH" ] || [ "$_b1" -gt "$_AOD_THRESH" ]; then
      _AOD_CACHED_ON=1; _AWAKE=1
    else
      up_sec
      if [ "$_UP" -ge "$_AOD_NEXT_CHK" ]; then
        _AOD_NEXT_CHK=$((_UP + 6))
        _ss="$(getprop_val debug.tracing.screen_state)"
        [ "$_ss" = "2" ] && _AOD_CACHED_ON=1 || _AOD_CACHED_ON=0
      fi
      _AWAKE="$_AOD_CACHED_ON"
    fi
  elif [ "$SCREEN_MODE" = "single_bl" ] && [ -n "$BL_PATH" ]; then
    _b0=0
    rd_one "$BL_PATH" && is_uint "$_V" && _b0="$_V"
    if [ "$_b0" -le 0 ]; then
      _AOD_CACHED_ON=0; _AWAKE=0
    elif [ "$_b0" -gt "$_AOD_THRESH" ]; then
      _AOD_CACHED_ON=1; _AWAKE=1
    else
      up_sec
      if [ "$_UP" -ge "$_AOD_NEXT_CHK" ]; then
        _AOD_NEXT_CHK=$((_UP + 6))
        _ss="$(getprop_val debug.tracing.screen_state)"
        if [ -z "$_ss" ] || [ "$_ss" = "2" ]; then
          _AOD_CACHED_ON=1
        else
          _AOD_CACHED_ON=0
        fi
      fi
      _AWAKE="$_AOD_CACHED_ON"
    fi
  elif [ "$SCREEN_MODE" = "single_dsi" ]; then
    if rd_one "${SYSROOT}/sys/class/drm/card0-DSI-1/dpms" && [ "$_V" = "On" ]; then
      _AWAKE=1
    else
      _AWAKE=0
    fi
  else
    _ss="$(getprop_val debug.tracing.screen_state)"
    [ "$_ss" = "2" ] && _AWAKE=1 || _AWAKE=0
  fi
}

# ------------------------------------------------------------------------------
# 7. 充/放电真实库仑差实测健康度引擎（事件锚点驱动，ΔSOC>=25%，息屏 0 唤醒）
# ------------------------------------------------------------------------------
read_charge_counter_mah() {
  _cc=0
  if rd_one "$PSY_ROOT/$PSY_BAT/charge_counter" && is_int "$_V" && [ "$_V" -ne 0 ]; then
    _cc="$(norm_mah "$_V")"
  elif rd_one "$PSY_ROOT/bms/charge_counter" && is_int "$_V" && [ "$_V" -ne 0 ]; then
    _cc="$(norm_mah "$_V")"
  fi
  printf '%s' "$_cc"
}

est_load() {
  EST_BOOT=""
  CHG_A_SOC=0; CHG_A_CC=0; CHG_A_TS=0
  DIS_A_SOC=0; DIS_A_CC=0; DIS_A_TS=0
  EST_CHG_CAP=0; EST_CHG_DSOC=0; EST_CHG_CONF="-"; EST_CHG_CNT=0; EST_CHG_TS=""
  EST_DIS_CAP=0; EST_DIS_DSOC=0; EST_DIS_CONF="-"; EST_DIS_CNT=0; EST_DIS_TS=""
  if [ -r "$EST_FILE" ]; then
    . "$EST_FILE" 2>/dev/null
  fi
  _cur_boot=""
  if rd_one "${SYSROOT}/proc/sys/kernel/random/boot_id"; then
    _cur_boot="$_V"
  elif rd_one /proc/sys/kernel/random/boot_id; then
    _cur_boot="$_V"
  else
    _cur_boot="nobootid"
  fi
  # 跨重启清空未闭合锚点，防止跨重启跳变污染估算
  if [ "$EST_BOOT" != "$_cur_boot" ]; then
    EST_BOOT="$_cur_boot"
    CHG_A_SOC=0; CHG_A_CC=0; CHG_A_TS=0
    DIS_A_SOC=0; DIS_A_CC=0; DIS_A_TS=0
  fi
}

est_save() {
  _es_tmp="$EST_FILE.tmp.$$"
  {
    printf 'EST_BOOT="%s"\n' "$EST_BOOT"
    printf 'CHG_A_SOC=%s\n' "$CHG_A_SOC"
    printf 'CHG_A_CC=%s\n' "$CHG_A_CC"
    printf 'CHG_A_TS=%s\n' "$CHG_A_TS"
    printf 'DIS_A_SOC=%s\n' "$DIS_A_SOC"
    printf 'DIS_A_CC=%s\n' "$DIS_A_CC"
    printf 'DIS_A_TS=%s\n' "$DIS_A_TS"
    printf 'EST_CHG_CAP=%s\n' "$EST_CHG_CAP"
    printf 'EST_CHG_DSOC=%s\n' "$EST_CHG_DSOC"
    printf 'EST_CHG_CONF="%s"\n' "$EST_CHG_CONF"
    printf 'EST_CHG_CNT=%s\n' "$EST_CHG_CNT"
    printf 'EST_CHG_TS="%s"\n' "$EST_CHG_TS"
    printf 'EST_DIS_CAP=%s\n' "$EST_DIS_CAP"
    printf 'EST_DIS_DSOC=%s\n' "$EST_DIS_DSOC"
    printf 'EST_DIS_CONF="%s"\n' "$EST_DIS_CONF"
    printf 'EST_DIS_CNT=%s\n' "$EST_DIS_CNT"
    printf 'EST_DIS_TS="%s"\n' "$EST_DIS_TS"
  } > "$_es_tmp" 2>/dev/null
  chmod 600 "$_es_tmp" 2>/dev/null
  mv -f "$_es_tmp" "$EST_FILE" 2>/dev/null
}

# 按 ΔSOC 动态置信度加权平滑更新（25~49%常规w=30, 50~69%高置信w=45, >=70%黄金w=60）
est_ema_update() {
  _eu_old="$1"; _eu_raw="$2"; _eu_dsoc="$3"
  _eu_min=$((DESIGN_TYP * 50 / 100))
  _eu_max=$((DESIGN_TYP * 115 / 100))
  if ! is_uint "$_eu_raw" || [ "$_eu_raw" -lt "$_eu_min" ] || [ "$_eu_raw" -gt "$_eu_max" ]; then
    return 1
  fi
  if [ "$_eu_dsoc" -ge 70 ]; then
    _EU_CONF="黄金"; _w=60
  elif [ "$_eu_dsoc" -ge 50 ]; then
    _EU_CONF="高置信"; _w=45
  else
    _EU_CONF="常规"; _w=30
  fi
  if is_uint "$_eu_old" && [ "$_eu_old" -gt 0 ]; then
    _EU_NEW=$(( (_eu_old * (100 - _w) + _eu_raw * _w) / 100 ))
  else
    _EU_NEW="$_eu_raw"
  fi
  return 0
}

est_on_plug_in() {
  _ep_soc="$1"; _ep_cc="$2"
  is_uint "$_ep_soc" || return 0
  is_uint "$_ep_cc" || _ep_cc=0
  est_load
  up_sec

  # 1. 闭合放电锚点（ΔSOC >= 25% 且 ΔCC > 0）
  if is_uint "$DIS_A_SOC" && [ "$DIS_A_SOC" -gt 0 ] && [ "$DIS_A_CC" -gt 0 ] && [ "$_ep_cc" -gt 0 ]; then
    _dsoc=$((DIS_A_SOC - _ep_soc))
    _dcc=$((DIS_A_CC - _ep_cc))
    if [ "$_dsoc" -ge 25 ] && [ "$_dcc" -gt 0 ]; then
      _raw=$((_dcc * 100 / _dsoc))
      if est_ema_update "$EST_DIS_CAP" "$_raw" "$_dsoc"; then
        EST_DIS_CAP="$_EU_NEW"
        EST_DIS_DSOC="$_dsoc"
        EST_DIS_CONF="$_EU_CONF"
        EST_DIS_CNT=$((EST_DIS_CNT + 1))
        EST_DIS_TS="$(date '+%m-%d %H:%M' 2>/dev/null)"
        log_msg "est_health(dis): dsoc=${_dsoc}% dcc=${_dcc}mAh raw=${_raw}mAh -> ${EST_DIS_CAP}mAh (${EST_DIS_CONF})"
      fi
    fi
  fi

  # 2. 清空放电锚点，建立新的充电锚点
  DIS_A_SOC=0; DIS_A_CC=0; DIS_A_TS=0
  CHG_A_SOC="$_ep_soc"; CHG_A_CC="$_ep_cc"; CHG_A_TS="$_UP"
  est_save
}

est_on_unplug_or_full() {
  _eu_mode="$1"; _eu_soc="$2"; _eu_cc="$3"; _eu_fallback_mah="$4"
  is_uint "$_eu_soc" || return 0
  is_uint "$_eu_cc" || _eu_cc=0
  is_uint "$_eu_fallback_mah" || _eu_fallback_mah=0
  est_load
  up_sec

  # 1. 闭合充电锚点（ΔSOC >= 25%）
  if is_uint "$CHG_A_SOC" && [ "$CHG_A_SOC" -gt 0 ]; then
    _dsoc=$((_eu_soc - CHG_A_SOC))
    _dcc=0
    if [ "$CHG_A_CC" -gt 0 ] && [ "$_eu_cc" -gt "$CHG_A_CC" ]; then
      _dcc=$((_eu_cc - CHG_A_CC))
    elif [ "$_eu_fallback_mah" -gt 0 ]; then
      _dcc="$_eu_fallback_mah"
    fi
    if [ "$_dsoc" -ge 25 ] && [ "$_dcc" -gt 0 ]; then
      _raw=$((_dcc * 100 / _dsoc))
      if est_ema_update "$EST_CHG_CAP" "$_raw" "$_dsoc"; then
        EST_CHG_CAP="$_EU_NEW"
        EST_CHG_DSOC="$_dsoc"
        EST_CHG_CONF="$_EU_CONF"
        EST_CHG_CNT=$((EST_CHG_CNT + 1))
        EST_CHG_TS="$(date '+%m-%d %H:%M' 2>/dev/null)"
        log_msg "est_health(chg): dsoc=${_dsoc}% dcc=${_dcc}mAh raw=${_raw}mAh -> ${EST_CHG_CAP}mAh (${EST_CHG_CONF})"
      fi
    fi
  fi

  # 2. 拔线时建立放电锚点；满电仍在插线时不建放电锚点（等真正拔线再建）
  CHG_A_SOC=0; CHG_A_CC=0; CHG_A_TS=0
  if [ "$_eu_mode" = "unplug" ]; then
    DIS_A_SOC="$_eu_soc"; DIS_A_CC="$_eu_cc"; DIS_A_TS="$_UP"
  fi
  est_save
}

# ------------------------------------------------------------------------------
# 8. 零 fork 双态充电 / 通用监测守护主循环（单守护，息屏彻底休眠）
# ------------------------------------------------------------------------------
stop_daemon_verified() {
  if verify_owner_alive "$DAEMON_LOCK/owner" "charge_ctl.sh daemon"; then
    _sd_pid="$_VERIFIED_PID"
    _sd_old_start="$_PSTART"
    kill -TERM "$_sd_pid" 2>/dev/null
    _sd_w=0
    while [ "$_sd_w" -lt 4 ]; do
      if ! kill -0 "$_sd_pid" 2>/dev/null; then break; fi
      if ! proc_stat_info "$_sd_pid" || [ "$_PSTART" != "$_sd_old_start" ]; then break; fi
      sleep 1
      _sd_w=$((_sd_w + 1))
    done
    if kill -0 "$_sd_pid" 2>/dev/null && proc_stat_info "$_sd_pid" && [ "$_PSTART" = "$_sd_old_start" ]; then
      kill -9 "$_sd_pid" 2>/dev/null
    fi
    log_msg "stopped charge daemon pid=$_sd_pid"
  fi
  rm -rf "$DAEMON_LOCK" 2>/dev/null
}

start_daemon_bg() {
  _self="$MODDIR/bin/charge_ctl.sh"
  [ -x "$_self" ] || _self="$SCRIPT_PATH"
  if command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh "$_self" daemon </dev/null >/dev/null 2>&1 &
  else
    /system/bin/sh "$_self" daemon </dev/null >/dev/null 2>&1 &
  fi
}

load_runtime_cfg() {
  _MODE="$(cfg_get mode smart)"
  _ON_S0="$(cfg_get on_scale_0 100)"; is_uint "$_ON_S0" || _ON_S0=100
  _ON_S1="$(cfg_get on_scale_1 75)";  is_uint "$_ON_S1" || _ON_S1=75
  _ON_S2="$(cfg_get on_scale_2 55)";  is_uint "$_ON_S2" || _ON_S2=55
  _ON_S3="$(cfg_get on_scale_3 35)";  is_uint "$_ON_S3" || _ON_S3=35
  _ON_SH="$(cfg_get on_hard_scale 25)"; is_uint "$_ON_SH" || _ON_SH=25
  _OFF_S0="$(cfg_get off_scale_0 300)"; is_uint "$_OFF_S0" || _OFF_S0=300
  _OFF_S1="$(cfg_get off_scale_1 180)"; is_uint "$_OFF_S1" || _OFF_S1=180
  _OFF_S2="$(cfg_get off_scale_2 120)"; is_uint "$_OFF_S2" || _OFF_S2=120
  _OFF_S3="$(cfg_get off_scale_3 50)";  is_uint "$_OFF_S3" || _OFF_S3=50
  _OFF_DELAY="$(cfg_get off_delay 3)";  is_uint "$_OFF_DELAY" || _OFF_DELAY=3
  _OPT_TRACE="$(cfg_get opt_trace 1)";  [ "$_OPT_TRACE" = "0" ] || _OPT_TRACE=1
}

read_temps_mc() {
  _t_batt=0
  rd_one "$PSY_ROOT/$PSY_BAT/temp" && is_int "$_V" && _t_batt=$((_V * 100))
  _t_sub=0
  if [ "$CELL_TOPO" = "dual" ] && [ -n "$PSY_SUB" ]; then
    rd_one "$PSY_ROOT/$PSY_SUB/temp" && is_int "$_V" && _t_sub=$((_V * 100))
  fi
  _t_shell=0
  if [ -n "$TZ_SHELL_PATH" ] && rd_one "$TZ_SHELL_PATH" && is_int "$_V"; then
    _t_shell="$_V"
  else
    _t_shell="$_t_batt"
  fi
  _t_usb=0
  if [ -n "$TZ_USB_PATH" ] && rd_one "$TZ_USB_PATH" && is_int "$_V"; then
    _t_usb="$_V"
  elif rd_one "$PSY_ROOT/$PSY_USB/temp" && is_int "$_V"; then
    _t_usb=$((_V * 100))
  fi
  _t_pmos=0
  if [ "$HAS_PMOS" -eq 1 ] && rd_one "$CMS_ROOT/chg_pmos_temp" && is_int "$_V"; then
    _t_pmos=$((_V * 100))
  fi
}

get_latest_trace_chg_mah() {
  _lt_mah=0
  if [ -r "$TRACE_FILE" ]; then
    _lt_row="$(run_trace_sessions_awk latest)"
    if [ -n "$_lt_row" ]; then
      _lt_mah="$(printf '%s\n' "$_lt_row" | "$AWK_BIN" -F'\t' 'NF>=9{ printf "%d", $9 + 0 }')"
      is_uint "$_lt_mah" || _lt_mah=0
    fi
  fi
  printf '%s' "$_lt_mah"
}

# 脱离调用方 App cgroup（避免从 WebUI 启动/重启后划掉 KernelSU 管理器被系统连带 SIGKILL）
detach_app_cgroup() {
  for _dcg in \
    /sys/fs/cgroup/cgroup.procs \
    /acct/cgroup.procs \
    /dev/cpuctl/cgroup.procs \
    /dev/cpuset/cgroup.procs \
    /dev/blkio/cgroup.procs \
    /dev/memcg/cgroup.procs \
    /dev/freezer/cgroup.procs
  do
    [ -w "$_dcg" ] && printf '%s' "$$" > "$_dcg" 2>/dev/null
  done
}

run_charge_daemon() {
  detach_app_cgroup
  if ! acquire_lock_dir "$DAEMON_LOCK" "charge_ctl.sh daemon"; then
    exit 0
  fi

  _D_STOP=0
  _D_RELOAD=1
  _D_SPID=""
  _d_on_exit() {
    _D_STOP=1
    [ -n "$_D_SPID" ] && kill "$_D_SPID" 2>/dev/null
  }
  _d_on_hup() {
    _D_RELOAD=1
    [ -n "$_D_SPID" ] && kill "$_D_SPID" 2>/dev/null
  }
  trap '_d_on_exit' TERM INT
  trap '_d_on_hup' HUP
  trap '' PIPE

  ensure_cfg
  ensure_hw_cache
  sanitize_cms_factory_mode
  init_screen_detect
  load_runtime_cfg

  _WAS_ONLINE=0
  _PLUG_UP=0
  _SCR_OFF_UP=0
  _ON_STAGE=0
  _ON_COOL_CNT=0
  _OFF_STAGE=0
  _OFF_COOL_CNT=0
  _LAST_PHASE=""
  _LAST_ACT=-1
  _LAST_VAL=-1
  _TRACE_NEXT_UP=0
  _CONFLICT_NEXT_CHK=0
  _CONFLICT_STR="none"

  log_msg "daemon started pid=$$ tier=$CAP_TIER topo=$CELL_TOPO screen=$SCREEN_MODE mode=$_MODE design=${DESIGN_TYP}mAh shell_tz=${TZ_SHELL_NAME:-none}"

  while [ "$_D_STOP" -eq 0 ]; do
    _live_m="$(cfg_get mode smart)"
    if [ "$_live_m" != "$_MODE" ]; then
      _D_RELOAD=1
    fi
    if [ "$_D_RELOAD" -eq 1 ]; then
      _D_RELOAD=0
      load_runtime_cfg
      _LAST_PHASE=""
      log_msg "config loaded tier=$CAP_TIER mode=$_MODE on=[$_ON_S0,$_ON_S1,$_ON_S2,$_ON_S3,hard=$_ON_SH] off=[$_OFF_S0,$_OFF_S1,$_OFF_S2,hard=$_OFF_S3] delay=${_OFF_DELAY}s"
    fi

    up_sec

    if [ "$CAP_TIER" = "pd2303_full" ] && [ "$_UP" -ge "$_CONFLICT_NEXT_CHK" ]; then
      _CONFLICT_NEXT_CHK=$((_UP + 60))
      detect_conflicts
      if [ -n "$CONFLICTS" ]; then
        if [ "$_CONFLICT_STR" != "$CONFLICTS" ]; then
          log_msg "CONFLICT detected: $CONFLICTS -> yielding USER_IBAT"
        fi
        _CONFLICT_STR="$CONFLICTS"
      else
        _CONFLICT_STR="none"
      fi
    fi

    _online=0
    read_plugged_online && _online=1

    check_screen_awake

    # 冲突或原厂模式：PD2303 释放 USER_IBAT；monitor_only 仅在 stock 时退出由外部控制
    if [ "$_CONFLICT_STR" != "none" ] || [ "$_MODE" = "stock" ]; then
      vot_release
      _LAST_ACT=0; _LAST_VAL=0
      _phase="stock"
      [ "$_CONFLICT_STR" != "none" ] && _phase="conflict"
      if [ "$_phase" != "$_LAST_PHASE" ]; then
        _LAST_PHASE="$_phase"
        write_state_snap "$_MODE" "$_phase" "$_AWAKE" 0 0 0 "$_online" 0 "$_CONFLICT_STR" "$_UP"
      fi
      [ "$_D_STOP" -ne 0 ] && break
      sleep 15 &
      _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
      continue
    fi

    # 未插线：立刻归零释放 + 低频休眠（息屏 20s 彻底休眠，0 I/O）
    if [ "$_online" -eq 0 ]; then
      if [ "$_WAS_ONLINE" -eq 1 ] || [ "$_LAST_ACT" -ne 0 ]; then
        vot_release
        [ "$CAP_TIER" = "pd2303_full" ] && log_msg "unplugged -> released USER_IBAT force_active=0" || log_msg "unplugged (monitor_only)"
        if [ "$_WAS_ONLINE" -eq 1 ]; then
          read_temps_mc
          trace_row "$_OPT_TRACE" "$_AWAKE" "unplugged" 0 0 "$_t_batt" "$_t_sub" "$_t_shell" "$_t_usb" "$_t_pmos" 0 0
          _u_fb_mah="$(get_latest_trace_chg_mah)"
          _u_soc=0; rd_one "$PSY_ROOT/$PSY_BAT/capacity" && is_uint "$_V" && _u_soc="$_V"
          _u_cc="$(read_charge_counter_mah)"
          est_on_unplug_or_full "unplug" "$_u_soc" "$_u_cc" "$_u_fb_mah"
          archive_sessions_from_trace latest
          record_health_snap
        fi
      fi
      _WAS_ONLINE=0
      _PLUG_UP=0
      _SCR_OFF_UP=0
      _TRACE_NEXT_UP=0
      _ON_STAGE=0; _ON_COOL_CNT=0
      _OFF_STAGE=0; _OFF_COOL_CNT=0
      _LAST_ACT=0; _LAST_VAL=0
      if [ "$_LAST_PHASE" != "idle" ]; then
        _LAST_PHASE="idle"
        write_state_snap "$_MODE" "idle" "$_AWAKE" 0 0 0 0 0 "none" "$_UP"
      fi
      [ "$_AWAKE" -eq 1 ] && _iv=5 || _iv=20
      [ "$_D_STOP" -ne 0 ] && break
      sleep "$_iv" &
      _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
      continue
    fi

    # 刚插电：闭合放电锚点、建立充电锚点
    if [ "$_WAS_ONLINE" -eq 0 ]; then
      sanitize_cms_factory_mode
      _WAS_ONLINE=1
      _PLUG_UP="$_UP"
      _SCR_OFF_UP=0
      _ON_STAGE=0; _ON_COOL_CNT=0
      _OFF_STAGE=0; _OFF_COOL_CNT=0
      _p_soc=0; rd_one "$PSY_ROOT/$PSY_BAT/capacity" && is_uint "$_V" && _p_soc="$_V"
      _p_cc="$(read_charge_counter_mah)"
      est_on_plug_in "$_p_soc" "$_p_cc"
      log_msg "plugged in (tier=$CAP_TIER awake=$_AWAKE soc=${_p_soc}% cc=${_p_cc}mAh)"
    fi

    _fchg=0
    if [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/fastchg_is_ok" && [ "$_V" = "1" ]; then
      _fchg=1
    fi
    _vbus=0
    rd_one "$PSY_ROOT/$PSY_USB/voltage_now" && is_uint "$_V" && _vbus="$_V"
    _bst=""
    rd_one "$PSY_ROOT/$PSY_BAT/status" && _bst="$_V"
    _soc_now=0
    rd_one "$PSY_ROOT/$PSY_BAT/capacity" && is_uint "$_V" && _soc_now="$_V"
    _bi_now=0
    rd_one "$PSY_ROOT/$PSY_BAT/current_now" && is_int "$_V" && _bi_now="$_V"
    _bma_abs=$((_bi_now / 1000))
    [ "$_bma_abs" -lt 0 ] && _bma_abs=$((- _bma_abs))

    # 满电态：释放 USER_IBAT 并 30s 深睡
    if [ "$_bst" = "Full" ] || { [ "$_soc_now" -ge 99 ] && [ "$_bma_abs" -lt 500 ] && [ "$_fchg" -eq 0 ]; }; then
      vot_release
      _LAST_ACT=0; _LAST_VAL=0
      if [ "$_LAST_PHASE" != "full_done" ]; then
        _LAST_PHASE="full_done"
        log_msg "battery full (soc=${_soc_now}% status=${_bst:-none}) -> 30s sleep"
        write_state_snap "$_MODE" "full_done" "$_AWAKE" 0 0 0 1 0 "none" "$_UP"
        read_temps_mc
        trace_row "$_OPT_TRACE" "$_AWAKE" "full_done" 0 0 "$_t_batt" "$_t_sub" "$_t_shell" "$_t_usb" "$_t_pmos" 1 0
        _f_fb_mah="$(get_latest_trace_chg_mah)"
        _f_cc="$(read_charge_counter_mah)"
        est_on_unplug_or_full "full" "$_soc_now" "$_f_cc" "$_f_fb_mah"
        archive_sessions_from_trace latest
        record_health_snap
      fi
      [ "$_D_STOP" -ne 0 ] && break
      sleep 30 &
      _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
      continue
    fi

    # 通用只读监测安全模式：不写任何调流节点，仅按 10s 采样功率曲线与温升
    if [ "$CAP_TIER" != "pd2303_full" ]; then
      read_temps_mc
      _phase="monitor_chg"
      if [ "$_phase" != "$_LAST_PHASE" ]; then
        _LAST_PHASE="$_phase"
        write_state_snap "monitor" "$_phase" "$_AWAKE" 0 0 0 1 "$_fchg" "none" "$_UP"
        trace_row "$_OPT_TRACE" "$_AWAKE" "$_phase" 0 0 "$_t_batt" "$_t_sub" "$_t_shell" "$_t_usb" "$_t_pmos" 1 "$_fchg"
        _TRACE_NEXT_UP=$((_UP + 10))
      elif [ "$_UP" -ge "$_TRACE_NEXT_UP" ]; then
        trace_row "$_OPT_TRACE" "$_AWAKE" "$_phase" 0 0 "$_t_batt" "$_t_sub" "$_t_shell" "$_t_usb" "$_t_pmos" 1 "$_fchg"
        _TRACE_NEXT_UP=$((_UP + 10))
      fi
      [ "$_D_STOP" -ne 0 ] && break
      sleep 5 &
      _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
      continue
    fi

    # PD2303 协议门禁（等待快充握手；5V 慢充仍保留 10s 曲线采样以便历史统计）
    if [ $((_UP - _PLUG_UP)) -lt 2 ] || { [ "$_fchg" -eq 0 ] && [ "$_vbus" -lt 7500000 ]; }; then
      vot_release
      _LAST_ACT=0; _LAST_VAL=0
      if [ "$_LAST_PHASE" != "wait_proto" ]; then
        _LAST_PHASE="wait_proto"
        write_state_snap "$_MODE" "wait_proto" "$_AWAKE" 0 0 0 1 "$_fchg" "none" "$_UP"
      fi
      if [ $((_UP - _PLUG_UP)) -ge 10 ] && [ "$_UP" -ge "$_TRACE_NEXT_UP" ]; then
        read_temps_mc
        trace_row "$_OPT_TRACE" "$_AWAKE" "wait_proto" 0 0 "$_t_batt" "$_t_sub" "$_t_shell" "$_t_usb" "$_t_pmos" 1 "$_fchg"
        _TRACE_NEXT_UP=$((_UP + 15))
      fi
      _wiv=2
      [ $((_UP - _PLUG_UP)) -ge 30 ] && _wiv=15
      [ "$_D_STOP" -ne 0 ] && break
      sleep "$_wiv" &
      _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
      continue
    fi

    read_temps_mc

    _eff_awake=1
    if [ "$_AWAKE" -eq 0 ]; then
      if [ "$_SCR_OFF_UP" -eq 0 ]; then
        _SCR_OFF_UP="$_UP"
      fi
      if [ $((_UP - _SCR_OFF_UP)) -ge "$_OFF_DELAY" ]; then
        _eff_awake=0
      fi
    else
      _SCR_OFF_UP=0
      _eff_awake=1
    fi

    _tgt_act=0; _tgt_val=0; _phase=""; _stage=0

    if [ "$_MODE" != "turbo" ] && [ "$_eff_awake" -eq 1 ]; then
      _OFF_STAGE=0; _OFF_COOL_CNT=0
      if [ "$_t_batt" -ge 44500 ] || [ "$_t_sub" -ge 48000 ] || [ "$_t_usb" -ge 56000 ]; then
        _ON_STAGE=3; _ON_COOL_CNT=0
        _tgt_act=1; _tgt_val="$_ON_SH"; _stage=9; _phase="on_hard_cap"
      else
        _t_use="$_t_shell"
        [ "$_t_batt" -gt "$_t_use" ] && _t_use="$_t_batt"
        _t_sub_adj=$((_t_sub - 3000))
        [ "$_t_sub_adj" -gt "$_t_use" ] && _t_use="$_t_sub_adj"

        _want_st="$_ON_STAGE"
        if [ "$_t_use" -ge 39800 ]; then
          [ "$_want_st" -lt 3 ] && _want_st=3
        elif [ "$_t_use" -ge 38800 ]; then
          [ "$_want_st" -lt 2 ] && _want_st=2
        elif [ "$_t_use" -ge 37500 ]; then
          [ "$_want_st" -lt 1 ] && _want_st=1
        fi

        if [ "$_want_st" -gt "$_ON_STAGE" ]; then
          _ON_STAGE="$_want_st"; _ON_COOL_CNT=0
        elif [ "$_ON_STAGE" -gt 0 ]; then
          _cool_ok=0
          case "$_ON_STAGE" in
            3) [ "$_t_use" -lt 38300 ] && _cool_ok=1 ;;
            2) [ "$_t_use" -lt 37300 ] && _cool_ok=1 ;;
            1) [ "$_t_use" -lt 36000 ] && _cool_ok=1 ;;
          esac
          if [ "$_cool_ok" -eq 1 ]; then
            _ON_COOL_CNT=$((_ON_COOL_CNT + 1))
            if [ "$_ON_COOL_CNT" -ge 4 ]; then
              _ON_STAGE=$((_ON_STAGE - 1)); _ON_COOL_CNT=0
            fi
          else
            _ON_COOL_CNT=0
          fi
        fi

        _tgt_act=1
        _stage="$_ON_STAGE"
        case "$_ON_STAGE" in
          0) _tgt_val="$_ON_S0"; _phase="screen_on_cool" ;;
          1) _tgt_val="$_ON_S1"; _phase="screen_on_warm" ;;
          2) _tgt_val="$_ON_S2"; _phase="screen_on_hot" ;;
          *) _tgt_val="$_ON_S3"; _phase="screen_on_cap" ;;
        esac
      fi
    else
      _ON_STAGE=0; _ON_COOL_CNT=0
      if [ "$_MODE" = "cool" ]; then
        _tgt_act=0; _tgt_val=0; _stage=0; _phase="screen_off_stock"
      else
        _want_st="$_OFF_STAGE"
        if [ "$_t_batt" -ge 45500 ] || [ "$_t_sub" -ge 48500 ] || [ "$_t_usb" -ge 58000 ] || [ "$_t_pmos" -ge 68000 ]; then
          [ "$_want_st" -lt 3 ] && _want_st=3
        elif [ "$_t_batt" -ge 44000 ] || [ "$_t_sub" -ge 47000 ] || [ "$_t_usb" -ge 55000 ] || [ "$_t_pmos" -ge 64000 ]; then
          [ "$_want_st" -lt 2 ] && _want_st=2
        elif [ "$_t_batt" -ge 42500 ] || [ "$_t_sub" -ge 45500 ] || [ "$_t_usb" -ge 52000 ] || [ "$_t_pmos" -ge 60000 ]; then
          [ "$_want_st" -lt 1 ] && _want_st=1
        fi

        if [ "$_want_st" -gt "$_OFF_STAGE" ]; then
          _OFF_STAGE="$_want_st"; _OFF_COOL_CNT=0
        elif [ "$_OFF_STAGE" -gt 0 ]; then
          _cool_ok=0
          case "$_OFF_STAGE" in
            3) [ "$_t_batt" -lt 43700 ] && [ "$_t_sub" -lt 46700 ] && [ "$_t_usb" -lt 55500 ] && [ "$_t_pmos" -lt 65000 ] && _cool_ok=1 ;;
            2) [ "$_t_batt" -lt 42200 ] && [ "$_t_sub" -lt 45200 ] && [ "$_t_usb" -lt 52500 ] && [ "$_t_pmos" -lt 61000 ] && _cool_ok=1 ;;
            1) [ "$_t_batt" -lt 40700 ] && [ "$_t_sub" -lt 43700 ] && [ "$_t_usb" -lt 49500 ] && [ "$_t_pmos" -lt 57000 ] && _cool_ok=1 ;;
          esac
          if [ "$_cool_ok" -eq 1 ]; then
            _OFF_COOL_CNT=$((_OFF_COOL_CNT + 1))
            if [ "$_OFF_COOL_CNT" -ge 6 ]; then
              _OFF_STAGE=$((_OFF_STAGE - 1)); _OFF_COOL_CNT=0
            fi
          else
            _OFF_COOL_CNT=0
          fi
        fi

        _stage="$_OFF_STAGE"
        _pfx="screen_off"
        [ "$_MODE" = "turbo" ] && _pfx="turbo"
        _tgt_act=1
        case "$_OFF_STAGE" in
          0) _tgt_val="$_OFF_S0"; _phase="${_pfx}_boost" ;;
          1) _tgt_val="$_OFF_S1"; _phase="${_pfx}_guardA" ;;
          2) _tgt_val="$_OFF_S2"; _phase="${_pfx}_guardB" ;;
          *) _tgt_val="$_OFF_S3"; _phase="${_pfx}_hard_cap" ;;
        esac
      fi
    fi

    if [ "$_tgt_act" -eq 1 ]; then
      vot_apply "$_tgt_val"
    else
      vot_release
    fi

    if [ "$_phase" != "$_LAST_PHASE" ] || [ "$_tgt_act" -ne "$_LAST_ACT" ] || [ "$_tgt_val" -ne "$_LAST_VAL" ]; then
      log_msg "phase=$_phase act=$_tgt_act scale=$_tgt_val shell=${_t_shell} batt=${_t_batt} sub=${_t_sub} usb=${_t_usb} pmos=${_t_pmos}"
      _LAST_PHASE="$_phase"
      _LAST_ACT="$_tgt_act"
      _LAST_VAL="$_tgt_val"
      write_state_snap "$_MODE" "$_phase" "$_eff_awake" "$_stage" "$_tgt_act" "$_tgt_val" 1 "$_fchg" "none" "$_UP"
      trace_row "$_OPT_TRACE" "$_eff_awake" "$_phase" "$_tgt_act" "$_tgt_val" "$_t_batt" "$_t_sub" "$_t_shell" "$_t_usb" "$_t_pmos" 1 "$_fchg"
      _TRACE_NEXT_UP=$((_UP + 10))
    elif [ "$_UP" -ge "$_TRACE_NEXT_UP" ]; then
      trace_row "$_OPT_TRACE" "$_eff_awake" "$_phase" "$_tgt_act" "$_tgt_val" "$_t_batt" "$_t_sub" "$_t_shell" "$_t_usb" "$_t_pmos" 1 "$_fchg"
      _TRACE_NEXT_UP=$((_UP + 10))
    fi

    [ "$_D_STOP" -ne 0 ] && break
    sleep 2 &
    _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
  done

  vot_release
  write_state_snap "$_MODE" "stopped" 0 0 0 0 0 0 "none" 0
  release_lock_dir "$DAEMON_LOCK"
  log_msg "daemon exited cleanly pid=$$"
  exit 0
}

# ------------------------------------------------------------------------------
# 9. CLI 控制动作（严格串行 ctl.lock）
# ------------------------------------------------------------------------------
do_start_or_reload() {
  ensure_cfg
  ensure_hw_cache
  detect_conflicts
  if [ -n "$CONFLICTS" ]; then
    vot_release
    update_mod_desc "[冲突暂停] 检测到 $CONFLICTS 仍在运行，已自动退让保护"
    printf 'ERR|检测到旧模块 %s 仍在运行，请先停用后再启动\n' "$CONFLICTS"
    return 1
  fi

  _m="$(cfg_get mode smart)"
  if [ "$_m" = "stock" ]; then
    stop_daemon_verified
    vot_release
    write_state_snap "stock" "stock" 0 0 0 0 0 0 "none" 0
    if [ "$CAP_TIER" = "pd2303_full" ]; then
      update_mod_desc "[原厂直通] 已安全释放 USER_IBAT，完全由系统原厂控充（0 常驻）"
      printf 'OK|已切换至原厂直通并释放 USER_IBAT\n'
    else
      update_mod_desc "[监测已停] 通用只读监测守护已停止（0 常驻）"
      printf 'OK|已停止监测守护（0 常驻）\n'
    fi
    return 0
  fi

  if verify_owner_alive "$DAEMON_LOCK/owner" "charge_ctl.sh daemon"; then
    kill -HUP "$_VERIFIED_PID" 2>/dev/null
    if [ "$CAP_TIER" = "pd2303_full" ]; then
      _lbl="智能双态"
      [ "$_m" = "turbo" ] && _lbl="全极速满血"
      [ "$_m" = "cool" ] && _lbl="仅亮屏防卡"
      update_mod_desc "[运行中·${_lbl}] PD2303双态控温 | 三轨健康度 | PID $_VERIFIED_PID"
      printf 'OK|配置已热更新（守护 PID=%s）\n' "$_VERIFIED_PID"
    else
      update_mod_desc "[运行中·通用监测] 单/双电芯自适应 | 三轨健康度与曲线 | PID $_VERIFIED_PID"
      printf 'OK|通用安全监测守护已刷新（PID=%s）\n' "$_VERIFIED_PID"
    fi
    return 0
  fi

  stop_daemon_verified
  start_daemon_bg
  _w=0
  while [ "$_w" -lt 10 ]; do
    if verify_owner_alive "$DAEMON_LOCK/owner" "charge_ctl.sh daemon"; then
      if [ "$CAP_TIER" = "pd2303_full" ]; then
        _lbl="智能双态"
        [ "$_m" = "turbo" ] && _lbl="全极速满血"
        [ "$_m" = "cool" ] && _lbl="仅亮屏防卡"
        update_mod_desc "[运行中·${_lbl}] PD2303双态控温 | 三轨健康度 | PID $_VERIFIED_PID"
        printf 'OK|双态充电守护已启动（PID=%s）\n' "$_VERIFIED_PID"
      else
        update_mod_desc "[运行中·通用监测] 单/双电芯自适应 | 三轨健康度与曲线 | PID $_VERIFIED_PID"
        printf 'OK|通用安全监测守护已启动（PID=%s）\n' "$_VERIFIED_PID"
      fi
      return 0
    fi
    sleep 1
    _w=$((_w + 1))
  done
  printf 'ERR|守护进程启动超时，请查看日志\n'
  return 1
}

do_revert() {
  ensure_cfg
  ensure_hw_cache
  cfg_set mode stock
  stop_daemon_verified
  sanitize_cms_factory_mode
  vot_release
  write_state_snap "stock" "stock" 0 0 0 0 0 0 "none" 0
  log_msg "revert -> stock mode (tier=$CAP_TIER)"
  if [ "$CAP_TIER" = "pd2303_full" ]; then
    update_mod_desc "[已恢复原厂] 已停止守护并彻底释放 USER_IBAT（0 常驻）"
    printf 'OK|已安全恢复原厂充电控制\n'
  else
    update_mod_desc "[已停止监测] 通用只读监测已停止（0 常驻）"
    printf 'OK|已停止通用监测守护\n'
  fi
}

# ------------------------------------------------------------------------------
# 10. 实时状态、协议/瓶颈诊断、ETA 与充电速度输出
# ------------------------------------------------------------------------------
detect_proto_label() {
  _dp_on="$1"; _dp_fchg="$2"; _dp_adap="$3"; _dp_umv="$4"; _dp_inw10="$5"
  if [ "$_dp_on" != "1" ]; then
    printf '未插线'; return 0
  fi
  if [ "$_dp_fchg" = "1" ]; then
    if is_uint "$_dp_adap" && [ "$_dp_adap" -gt 0 ]; then
      printf 'VFCP 快充 · %sW' "$_dp_adap"
    else
      printf 'VFCP 闪充'
    fi
    return 0
  fi
  _ut=""
  if rd_line "$PSY_ROOT/$PSY_USB/usb_type"; then
    case "$_V" in
      *'['*']'*)
        _ut="${_V#*\[}"
        _ut="${_ut%%\]*}"
        ;;
      *) _ut="$_V" ;;
    esac
  fi
  if [ -z "$_ut" ] || [ "$_ut" = "Unknown" ]; then
    rd_one "$PSY_ROOT/$PSY_USB/type" && _ut="$_V"
  fi
  case "$_ut" in
    PD_PPS) printf 'PD PPS 快充' ;;
    PD|PD_DRP|USB_PD) printf 'USB PD 快充' ;;
    USB_HVDCP*|HVDCP*) printf 'QC 高压快充' ;;
    SDP|USB)
      if [ "$_dp_umv" -ge 7500 ]; then printf '高压快充'
      else printf 'USB 慢充 (SDP)'
      fi
      ;;
    CDP) printf 'USB 常规 (CDP)' ;;
    DCP|USB_DCP)
      if [ "$_dp_umv" -ge 7500 ]; then printf '高压快充'
      elif [ "$_dp_inw10" -ge 120 ]; then printf '快充 (%sV)' "$((_dp_umv / 1000))"
      else printf '常规 5V (DCP)'
      fi
      ;;
    *)
      if [ "$_dp_umv" -ge 7500 ]; then printf '高压快充'
      elif [ "$_dp_inw10" -ge 150 ]; then printf '快充中'
      else printf '常规充电'
      fi
      ;;
  esac
}

detect_bottleneck() {
  _db_on="$1"; _db_ph="$2"; _db_soc="$3"; _db_inw10="$4"; _db_fchg="$5"; _db_tier="$6"
  if [ "$_db_on" != "1" ]; then printf '未插线'; return 0; fi
  if [ "$_db_ph" = "full_done" ] || [ "$_db_soc" -ge 99 ]; then printf '已充满 / 涓流维护'; return 0; fi
  case "$_db_ph" in
    on_hard_cap|*_hard_cap) printf '高温硬保护限流'; return 0 ;;
    screen_on_warm|screen_on_hot|screen_on_cap) printf '亮屏外壳温控'; return 0 ;;
    screen_on_cool) printf '亮屏防卡稳温'; return 0 ;;
    *_guardA|*_guardB) printf '电芯/接口温控降档'; return 0 ;;
    *_boost)
      if [ "$_db_soc" -ge 85 ] && [ "$_db_inw10" -lt 180 ]; then printf '高电量 CV 涓流'
      else printf '满速冲刺中'
      fi
      return 0
      ;;
  esac
  if [ "$_db_soc" -ge 85 ] && [ "$_db_inw10" -lt 180 ]; then
    printf '高电量 CV 涓流'; return 0
  fi
  if [ "$_db_fchg" = "0" ] && [ "$_db_inw10" -gt 0 ] && [ "$_db_inw10" -lt 110 ]; then
    printf '线材/充电头未握手快充'; return 0
  fi
  if [ "$_db_tier" != "pd2303_full" ]; then
    printf '原厂控充 (只读监测)'; return 0
  fi
  printf '平稳充电'
}

do_status_ui() {
  ensure_cfg
  ensure_hw_cache
  detect_conflicts
  _mode="$(cfg_get mode smart)"
  _dpid=0
  if verify_owner_alive "$DAEMON_LOCK/owner" "charge_ctl.sh daemon"; then
    _dpid="$_VERIFIED_PID"
  fi

  _online=0; read_plugged_online && _online=1
  _fchg=0; [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/fastchg_is_ok" && _fchg="$_V"
  _adap=0; [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/adapter_power" && _adap="$_V"
  _soc=0; rd_one "$PSY_ROOT/$PSY_BAT/capacity" && is_uint "$_V" && _soc="$_V"
  _bst="-"; rd_one "$PSY_ROOT/$PSY_BAT/status" && _bst="$_V"

  _uv=0; rd_one "$PSY_ROOT/$PSY_USB/voltage_now" && is_int "$_V" && _uv="$_V"
  _ui=0; rd_one "$PSY_ROOT/$PSY_USB/current_now" && is_int "$_V" && _ui="$_V"
  _bv=0; rd_one "$PSY_ROOT/$PSY_BAT/voltage_now" && is_int "$_V" && _bv="$_V"
  _bi=0; rd_one "$PSY_ROOT/$PSY_BAT/current_now" && is_int "$_V" && _bi="$_V"
  _subi=0
  if [ "$CELL_TOPO" = "dual" ] && [ -n "$PSY_SUB" ]; then
    rd_one "$PSY_ROOT/$PSY_SUB/current_now" && is_int "$_V" && _subi="$_V"
  fi

  _umv=$((_uv / 1000))
  _uma=$((_ui / 1000)); [ "$_uma" -lt 0 ] && _uma=$((- _uma))
  _in_mw=$((_umv * _uma / 1000))
  _in_w10=$((_in_mw / 100))
  _in_w="$((_in_w10 / 10)).$((_in_w10 % 10))"

  _bmv=$((_bv / 1000))
  _bma=$((_bi / 1000))
  _bma_abs="$_bma"; [ "$_bma_abs" -lt 0 ] && _bma_abs=$((- _bma_abs))
  _bat_mw=$((_bmv * _bma_abs / 1000))
  _bat_w="$((_bat_mw / 1000)).$(( (_bat_mw % 1000) / 100 ))"

  # 估算实时充电速度 (%/10min) + 满电 ETA，以及未插线时放电预计续航 (分钟) + 耗电速率 (%/h)
  _eta_min=0
  _chg_spd="0.0"
  _dis_eta=0
  _dis_ph="0.0"
  _ref_cap="$DESIGN_TYP"
  if rd_one "$PSY_ROOT/$PSY_BAT/charge_full" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
    _cf_m="$(norm_mah "$_V")"
    [ "$_cf_m" -ge 1000 ] && [ "$_cf_m" -le 15000 ] && _ref_cap="$_cf_m"
  fi
  if [ "$_online" -eq 1 ] && [ "$_bst" != "Full" ] && [ "$_soc" -lt 100 ] && [ "$_bma_abs" -ge 100 ]; then
    _rem_mah=$((_ref_cap * (100 - _soc) / 100))
    _eta_min=$((_rem_mah * 60 / _bma_abs))
    if [ "$_soc" -ge 80 ]; then
      _eta_min=$((_eta_min * 135 / 100))
    else
      _eta_min=$((_eta_min + 8))
    fi
    [ "$_eta_min" -lt 1 ] && _eta_min=1
    [ "$_eta_min" -gt 600 ] && _eta_min=600
    _spd10=$((_bma_abs * 1000 / (_ref_cap * 6)))
    _chg_spd="$((_spd10 / 10)).$((_spd10 % 10))"
  elif [ "$_online" -eq 0 ] && [ "$_soc" -gt 0 ] && [ "$_bma_abs" -ge 50 ]; then
    _rem_mah=$((_ref_cap * _soc / 100))
    _dis_eta=$((_rem_mah * 60 / _bma_abs))
    [ "$_dis_eta" -lt 1 ] && _dis_eta=1
    [ "$_dis_eta" -gt 2880 ] && _dis_eta=2880
    _dph=$((_bma_abs * 1000 / _ref_cap))
    _dis_ph="$((_dph / 10)).$((_dph % 10))"
  fi

  read_temps_mc
  _va="-"; [ "$CAP_TIER" = "pd2303_full" ] && rd_one "$VOT_ACT" && _va="$_V"
  _vv="-"; [ "$CAP_TIER" = "pd2303_full" ] && rd_one "$VOT_VAL" && _vv="$_V"
  _fcc="0"
  if [ -r "$VOT_ROOT/DCHG_FCC/status" ]; then
    _fcc="$(grep -m1 "effective=" "$VOT_ROOT/DCHG_FCC/status" 2>/dev/null | sed 's/.*v=//')"
  fi

  _phase="$(st_get PHASE idle)"
  _scr="$(st_get SCREEN 0)"
  _on_s0="$(cfg_get on_scale_0 100)"
  _off_s0="$(cfg_get off_scale_0 300)"
  _opt_tr="$(cfg_get opt_trace 1)"
  _tr_rows=0
  if [ -r "$TRACE_FILE" ]; then
    _tr_rows="$(wc -l < "$TRACE_FILE" 2>/dev/null)"
    is_uint "$_tr_rows" && [ "$_tr_rows" -gt 0 ] && _tr_rows=$((_tr_rows - 1)) || _tr_rows=0
  fi

  _proto="$(detect_proto_label "$_online" "$_fchg" "$_adap" "$_umv" "$_in_w10")"
  _bneck="$(detect_bottleneck "$_online" "$_phase" "$_soc" "$_in_w10" "$_fchg" "$CAP_TIER")"

  printf 'MODE=%s;;TIER=%s;;TOPO=%s;;MODEL=%s;;HAS_PMOS=%s;;TZ_SH_NAME=%s;;DPID=%s;;CONFLICT=%s;;ONLINE=%s;;FCHG=%s;;ADAP=%s;;PROTO=%s;;BNECK=%s;;ETA=%s;;SPD10=%s;;DIS_ETA=%s;;DIS_PH=%s;;SOC=%s;;BST=%s;;UMV=%s;;UMA=%s;;INW=%s;;BMV=%s;;BMA=%s;;BATW=%s;;SUBMA=%s;;TB=%s;;TSUB=%s;;TSH=%s;;TUSB=%s;;TPMOS=%s;;VA=%s;;VV=%s;;FCC=%s;;PHASE=%s;;SCR=%s;;ONS0=%s;;OFFS0=%s;;TR=%s;;TRROWS=%s;;END=ok\n' \
    "$_mode" "$CAP_TIER" "$CELL_TOPO" "$HW_MODEL" "$HAS_PMOS" "$TZ_SHELL_NAME" "$_dpid" "${CONFLICTS:-none}" \
    "$_online" "$_fchg" "$_adap" "$_proto" "$_bneck" "$_eta_min" "$_chg_spd" "$_dis_eta" "$_dis_ph" "$_soc" "$_bst" \
    "$_umv" "$_uma" "$_in_w" "$_bmv" "$_bma" "$_bat_w" "$((_subi / 1000))" \
    "$(fmt_mc "$_t_batt")" "$(fmt_mc "$_t_sub")" "$(fmt_mc "$_t_shell")" "$(fmt_mc "$_t_usb")" "$(fmt_mc "$_t_pmos")" \
    "$_va" "$_vv" "${_fcc:-0}" "$_phase" "$_scr" "$_on_s0" "$_off_s0" "$_opt_tr" "$_tr_rows"
}

do_status_human() {
  _raw="$(do_status_ui)"
  eval "$(printf '%s' "$_raw" | sed 's/;;/\n/g' | grep -E '^[A-Z0-9_]+=' | sed 's/=/="/;s/$/"/')"
  echo "=============================================="
  echo "  双态智能充电 & 三轨健康度 (pd2303_charge v1.2.2)"
  echo "=============================================="
  echo "适配模式 : ${TIER:-monitor_only} | 电芯拓扑: ${TOPO:-single} | 机型: ${MODEL:--}"
  echo "运行模式 : ${MODE:-smart} | 守护 PID: ${DPID:-0} | 冲突: ${CONFLICT:-none}"
  echo "充电状态 : ${PHASE:-idle} | 协议: ${PROTO:--} | 瓶颈: ${BNECK:--}"
  echo "实时输入 : ${INW:-0.0}W (${UMV:-0}mV × ${UMA:-0}mA) | 电量: ${SOC:-0}% (${BST:--})"
  if [ "${ONLINE:-0}" = "1" ]; then
    echo "电池端   : ${BATW:-0.0}W (${BMV:-0}mV, 总 ${BMA:-0}mA) | 速度: ${SPD10:-0.0}%/10m | 满电ETA: ${ETA:-0}min"
  else
    echo "电池端   : ${BATW:-0.0}W (${BMV:-0}mV, 总 ${BMA:-0}mA) | 耗电: ${DIS_PH:-0.0}%/h | 预计续航: ${DIS_ETA:-0}min"
  fi
  echo "温度采样 : 电池 ${TB:--}°C | 副芯 ${TSUB:--}°C | ${TZ_SH_NAME:-外壳} ${TSH:--}°C | USB ${TUSB:--}°C | PMOS ${TPMOS:--}°C"
  if [ "$TIER" = "pd2303_full" ]; then
    echo "投票真值 : USER_IBAT(active=${VA:--}, scale=${VV:--}%) | DCHG_FCC=${FCC:--}mA"
  fi
  echo "曲线采样 : $([ "${TR:-1}" = "1" ] && echo 开启 || echo 关闭) (${TRROWS:-0} 条)"
}

do_log_ui() {
  if [ -r "$LOG_FILE" ]; then
    _lines="$(tail -n 40 "$LOG_FILE" 2>/dev/null | tr '\n' '|' | sed 's/|/||/g')"
    printf 'LOG=%s;;END=ok\n' "$_lines"
  else
    printf 'LOG=暂无日志;;END=ok\n'
  fi
}

do_export_diag() {
  ensure_cfg
  ensure_hw_cache
  _out_dir="${CHARGE_EXPORT_DIR:-/sdcard/Download}"
  if [ ! -d "$_out_dir" ]; then
    if [ -d "/storage/emulated/0/Download" ]; then
      _out_dir="/storage/emulated/0/Download"
    else
      mkdir -p "$_out_dir" 2>/dev/null || _out_dir="$STATEDIR"
    fi
  fi
  _ts="$(date '+%Y%m%d_%H%M%S' 2>/dev/null)"
  [ -n "$_ts" ] || _ts="diag"
  _stage="$STATEDIR/.diag_export.$$"
  rm -rf "$_stage" 2>/dev/null
  mkdir -p "$_stage" 2>/dev/null || {
    printf 'ERR|无法创建临时导出目录\n'
    return 1
  }

  {
    echo "=== pd2303_charge v1.2.2 diagnostic snapshot ($_ts) ==="
    echo "--- status_human ---"
    do_status_human
    echo ""
    echo "--- status_ui ---"
    do_status_ui
    echo ""
    echo "--- health_ui ---"
    do_health_ui
    echo ""
    echo "--- sessions_ui ---"
    do_sessions_ui
    echo ""
    echo "--- power_supply list ---"
    ls -1 "$PSY_ROOT" 2>/dev/null
  } > "$_stage/snapshot.txt" 2>/dev/null

  for _f in run.log run.log.1 hw.cache config.conf state.conf est_health.conf health_history.tsv sessions.tsv charge_trace.csv; do
    [ -r "$STATEDIR/$_f" ] && cp -f "$STATEDIR/$_f" "$_stage/$_f" 2>/dev/null
  done

  _out_file="$_out_dir/pd2303_charge_diag_${_ts}.tar.gz"
  if tar -czf "$_out_file" -C "$_stage" . 2>/dev/null && [ -s "$_out_file" ]; then
    chmod 644 "$_out_file" 2>/dev/null
    rm -rf "$_stage" 2>/dev/null
    log_msg "exported diagnostic archive -> $_out_file"
    printf 'OK|已导出至 %s\n' "$_out_file"
    return 0
  fi

  _out_txt="$_out_dir/pd2303_charge_diag_${_ts}.txt"
  if cp -f "$_stage/snapshot.txt" "$_out_txt" 2>/dev/null; then
    [ -r "$LOG_FILE" ] && { echo ""; echo "--- run.log tail ---"; tail -n 120 "$LOG_FILE"; } >> "$_out_txt" 2>/dev/null
    chmod 644 "$_out_txt" 2>/dev/null
    rm -rf "$_stage" 2>/dev/null
    printf 'OK|已导出文本快照至 %s\n' "$_out_txt"
    return 0
  fi

  rm -rf "$_stage" 2>/dev/null
  printf 'ERR|导出失败，请检查存储目录权限 (%s)\n' "$_out_dir"
  return 1
}

do_curve_ui() {
  _scope="$1"
  [ "$_scope" = "recent" ] || _scope="session"
  if [ ! -r "$TRACE_FILE" ]; then
    printf 'COUNT=0;;END=ok\n'
    return 0
  fi
  "$AWK_BIN" -F',' -v scope="$_scope" '
    NR == 1 { next }
    NF < 22 { next }
    $1 !~ /^[0-9]+$/ { next }
    {
      up = $1 + 0
      ph = $7
      if (ph == "unplugged") {
        prev_unplug = 1
        next
      }
      if (n == 0 || prev_unplug == 1 || (up - prev_up) > 180) {
        s_cnt++
        s_start[s_cnt] = n + 1
      }
      n++
      row_up[n]    = up
      row_time[n]  = $2
      row_soc[n]   = $3
      row_scr[n]   = $6
      row_ph[n]    = ph
      row_scale[n] = $9
      row_inw[n]   = $13 + 0
      row_batw[n]  = $17 + 0
      row_tb[n]    = $18 + 0
      row_tsub[n]  = $19 + 0
      row_tsh[n]   = $20 + 0
      prev_up = up
      prev_unplug = 0
    }
    END {
      if (n == 0 || s_cnt == 0) {
        printf "COUNT=0;;END=ok\n"
        exit
      }
      if (scope == "recent") {
        st = n - 59
        if (st < 1) st = 1
      } else {
        st = s_start[s_cnt]
      }
      en = n
      total = en - st + 1
      peak_in = 0; peak_off = 0; peak_bat = 0; peak_idx = st
      max_tsh = 0; max_tb = 0; max_tsub = 0
      for (i = st; i <= en; i++) {
        pw = (row_inw[i] > 0 ? row_inw[i] : row_batw[i])
        if (pw > peak_in) { peak_in = pw; peak_idx = i }
        if (row_scr[i] == "0" && pw > peak_off) peak_off = pw
        if (row_batw[i] > peak_bat) peak_bat = row_batw[i]
        if (row_tsh[i] > max_tsh) max_tsh = row_tsh[i]
        if (row_tb[i] > max_tb) max_tb = row_tb[i]
        if (row_tsub[i] > max_tsub) max_tsub = row_tsub[i]
      }
      dur = (row_up[en] - row_up[st]) / 60.0
      max_pts = 120
      out = ""
      out_cnt = 0
      if (total <= max_pts) {
        for (i = st; i <= en; i++) keep[i] = 1
      } else {
        step = (total - 1) / (max_pts - 1)
        for (k = 0; k < max_pts; k++) {
          idx = st + int(k * step + 0.5)
          if (idx > en) idx = en
          keep[idx] = 1
        }
        keep[st] = 1; keep[peak_idx] = 1; keep[en] = 1
      }
      for (i = st; i <= en; i++) {
        if (keep[i]) {
          tshort = row_time[i]
          sub(/^[0-9-]+ /, "", tshort)
          pt = sprintf("%s|%s|%s|%.1f|%.1f|%.1f|%.1f|%s|%s", tshort, row_soc[i], row_scr[i], row_inw[i], row_batw[i], row_tsh[i], row_tb[i], row_scale[i], row_ph[i])
          out = (out == "" ? pt : out ";" pt)
          out_cnt++
        }
      }
      printf "COUNT=%d;;TOTAL=%d;;PEAK_IN=%.1f;;PEAK_OFF=%.1f;;PEAK_BAT=%.1f;;MAX_TSH=%.1f;;MAX_TB=%.1f;;MAX_TSUB=%.1f;;SSOC=%s;;ESOC=%s;;STIME=%s;;ETIME=%s;;DUR=%.1f;;PTS=%s;;END=ok\n", \
        out_cnt, total, peak_in, peak_off, peak_bat, max_tsh, max_tb, max_tsub, row_soc[st], row_soc[en], row_time[st], row_time[en], dur, out
    }
  ' "$TRACE_FILE" 2>/dev/null
}

# ------------------------------------------------------------------------------
# 11. 三轨电池健康度并行采集、交叉诊断、一致性体检与长期趋势 (v1.2.0)
# ------------------------------------------------------------------------------
read_health_metrics() {
  ensure_hw_cache
  est_load

  _H_DESIGN_TYP="$DESIGN_TYP"
  _H_DESIGN_RATED="$DESIGN_RATED"

  # ① 轨一：原厂健康度 (OEM SOH)
  _H_T1_AVAIL=0
  _H_SYS_SOH=0
  _H_T1_SRC="未暴露"
  _v_soh="$(getprop_val persist.vivo.ui_battery_capacity_value)"
  if is_uint "$_v_soh" && [ "$_v_soh" -ge 1 ] && [ "$_v_soh" -le 100 ]; then
    _H_SYS_SOH="$_v_soh"; _H_T1_AVAIL=1; _H_T1_SRC="vivo 系统标称"
  elif [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/battery_health_learning_soh" && is_uint "$_V" && [ "$_V" -ge 1 ] && [ "$_V" -le 100 ]; then
    _H_SYS_SOH="$_V"; _H_T1_AVAIL=1; _H_T1_SRC="vivo 学习健康度"
  elif rd_one "$PSY_ROOT/$PSY_BAT/soh" && is_uint "$_V" && [ "$_V" -ge 1 ] && [ "$_V" -le 100 ]; then
    _H_SYS_SOH="$_V"; _H_T1_AVAIL=1; _H_T1_SRC="内核 battery/soh"
  elif rd_one "$PSY_ROOT/bms/soh" && is_uint "$_V" && [ "$_V" -ge 1 ] && [ "$_V" -le 100 ]; then
    _H_SYS_SOH="$_V"; _H_T1_AVAIL=1; _H_T1_SRC="内核 bms/soh"
  elif rd_one "$PSY_ROOT/$PSY_BAT/battery_health" && is_uint "$_V" && [ "$_V" -ge 1 ] && [ "$_V" -le 100 ]; then
    _H_SYS_SOH="$_V"; _H_T1_AVAIL=1; _H_T1_SRC="内核 battery_health"
  fi

  _H_LEARN_SOH=0
  [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/battery_health_learning_soh" && is_uint "$_V" && _H_LEARN_SOH="$_V"

  _H_CYCLES=0
  if rd_one "$PSY_ROOT/$PSY_BAT/cycle_count" && is_uint "$_V"; then
    _H_CYCLES="$_V"
  elif [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/battery_health_cyclecount" && is_uint "$_V"; then
    _H_CYCLES="$_V"
  fi
  _H_BOARD_CYC=0
  [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/cycle_count_from_board" && is_uint "$_V" && _H_BOARD_CYC="$_V"

  _H_VFLOAT=0
  if [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/vfloat_voltage" && is_uint "$_V" && [ "$_V" -gt 3500 ]; then
    _H_VFLOAT="$_V"
  elif rd_one "$PSY_ROOT/$PSY_BAT/voltage_max" && is_uint "$_V" && [ "$_V" -gt 3500000 ]; then
    _H_VFLOAT=$((_V / 1000))
  elif rd_one "$PSY_ROOT/$PSY_BAT/voltage_max_design" && is_uint "$_V" && [ "$_V" -gt 3500000 ]; then
    _H_VFLOAT=$((_V / 1000))
  fi

  # ② 轨二：库仑计 BMS 实时满充容量（防双电芯容量重复翻倍）
  _H_BMS_FCC=0; _H_MAIN_FCC=0; _H_SUB_FCC=0
  if rd_one "$PSY_ROOT/$PSY_BAT/charge_full" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
    _H_BMS_FCC="$(norm_mah "$_V")"
  elif rd_one "$PSY_ROOT/bms/charge_full" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
    _H_BMS_FCC="$(norm_mah "$_V")"
  elif rd_one "$PSY_ROOT/$PSY_BAT/bat_fcc" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
    _H_BMS_FCC="$(norm_mah "$_V")"
  fi

  if [ "$CELL_TOPO" = "dual" ] && [ -n "$PSY_SUB" ]; then
    if rd_one "$PSY_ROOT/$PSY_SUB/charge_full" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
      _H_SUB_FCC="$(norm_mah "$_V")"
    fi
    if [ "$_H_BMS_FCC" -gt "$_H_SUB_FCC" ] && [ "$_H_SUB_FCC" -gt 0 ]; then
      _H_MAIN_FCC=$((_H_BMS_FCC - _H_SUB_FCC))
    elif [ "$_H_BMS_FCC" -eq 0 ] && [ -n "$PSY_MAIN" ]; then
      if rd_one "$PSY_ROOT/$PSY_MAIN/charge_full" && is_uint "$_V" && [ "$_V" -gt 0 ]; then
        _H_MAIN_FCC="$(norm_mah "$_V")"
        _H_BMS_FCC=$((_H_MAIN_FCC + _H_SUB_FCC))
      fi
    fi
  fi

  _H_T2_AVAIL=0
  _H_BMS_PCT_T="0.0"
  if [ "$_H_BMS_FCC" -gt 0 ] && [ "$_H_DESIGN_TYP" -gt 0 ]; then
    _H_T2_AVAIL=1
    _H_BMS_PCT_T="$(fmt_pct1 "$_H_BMS_FCC" "$_H_DESIGN_TYP")"
  fi

  # PD2303 内核库仑计深度放电参考 (fg_common_info)
  _H_FG_CAP=0; _H_FG_CAP_H=0; _H_FG_DSOC=0; _H_FG_PASS=0
  if [ -r "$PSY_ROOT/fg_common/fg_common_info" ]; then
    _fg_raw=""
    IFS= read -r _fg_raw < "$PSY_ROOT/fg_common/fg_common_info" 2>/dev/null
    if [ -n "$_fg_raw" ]; then
      _oifs="$IFS"; IFS=','
      set -- $_fg_raw
      IFS="$_oifs"
      is_uint "$4" && _H_FG_DSOC="$4"
      is_uint "$5" && _H_FG_PASS="$5"
      is_uint "${18}" && _H_FG_CAP="${18}"
      is_uint "${19}" && _H_FG_CAP_H="${19}"
    fi
  fi

  # ③ 轨三：真实充/放电实测健康度
  _H_EST_CHG_PCT="0.0"; _H_EST_DIS_PCT="0.0"
  [ "$EST_CHG_CAP" -gt 0 ] && _H_EST_CHG_PCT="$(fmt_pct1 "$EST_CHG_CAP" "$_H_DESIGN_TYP")"
  [ "$EST_DIS_CAP" -gt 0 ] && _H_EST_DIS_PCT="$(fmt_pct1 "$EST_DIS_CAP" "$_H_DESIGN_TYP")"

  _H_T3_AVAIL=0; _H_T3_CAP=0; _H_T3_PCT="0.0"; _H_T3_SRC="待采样(ΔSOC≥25%)"
  if [ "$EST_CHG_CAP" -gt 0 ] && [ "$EST_DIS_CAP" -gt 0 ]; then
    _H_T3_CAP=$(( (EST_CHG_CAP + EST_DIS_CAP) / 2 ))
    _H_T3_AVAIL=1; _H_T3_SRC="充放电双测"
  elif [ "$EST_CHG_CAP" -gt 0 ]; then
    _H_T3_CAP="$EST_CHG_CAP"
    _H_T3_AVAIL=1; _H_T3_SRC="充电实测"
  elif [ "$EST_DIS_CAP" -gt 0 ]; then
    _H_T3_CAP="$EST_DIS_CAP"
    _H_T3_AVAIL=1; _H_T3_SRC="放电实测"
  elif [ "$_H_FG_CAP" -gt 0 ]; then
    _H_T3_CAP="$_H_FG_CAP"
    _H_T3_AVAIL=1; _H_T3_SRC="内核FG深放参考"
  fi
  [ "$_H_T3_CAP" -gt 0 ] && _H_T3_PCT="$(fmt_pct1 "$_H_T3_CAP" "$_H_DESIGN_TYP")"

  # 当前待闭合采样进度（仅读一次 SOC，零额外开销）
  _H_PEND_DIR="none"; _H_PEND_DSOC=0
  _cur_soc=0; rd_one "$PSY_ROOT/$PSY_BAT/capacity" && is_uint "$_V" && _cur_soc="$_V"
  if [ "$CHG_A_SOC" -gt 0 ] && [ "$_cur_soc" -ge "$CHG_A_SOC" ]; then
    _H_PEND_DIR="chg"; _H_PEND_DSOC=$((_cur_soc - CHG_A_SOC))
  elif [ "$DIS_A_SOC" -gt 0 ] && [ "$DIS_A_SOC" -ge "$_cur_soc" ]; then
    _H_PEND_DIR="dis"; _H_PEND_DSOC=$((DIS_A_SOC - _cur_soc))
  fi

  # 三轨交叉诊断结论
  _H_DIAG_TAG="口径正常"
  _H_DIAG_MSG=""
  _t1_10=$((_H_SYS_SOH * 10))
  _t2_10=$((_H_BMS_FCC * 1000 / _H_DESIGN_TYP))
  _t3_10=$((_H_T3_CAP * 1000 / _H_DESIGN_TYP))
  if [ "$_H_T1_AVAIL" -eq 0 ] && [ "$_H_T2_AVAIL" -eq 1 ] && [ "$_H_T3_AVAIL" -eq 0 ]; then
    _H_DIAG_TAG="等待充放采样"
    _H_DIAG_MSG="本机未暴露原厂 SOH 接口；当前以 BMS 库仑计 ${_H_BMS_PCT_T}% 为基准，待单次充/放电 ΔSOC≥25% 后将自动生成实测对比。"
  elif [ "$_H_T2_AVAIL" -eq 1 ] && [ "$_H_T3_AVAIL" -eq 1 ]; then
    _d23=$((_t2_10 - _t3_10)); [ "$_d23" -lt 0 ] && _d23=$((- _d23))
    if [ "$_d23" -ge 80 ]; then
      _H_DIAG_TAG="建议完整校准"
      _H_DIAG_MSG="库仑计 (${_H_BMS_PCT_T}%) 与实测 (${_H_T3_PCT}%) 偏差 ≥8%，电量计可能轻微漂移，建议做一次 15%→100% 完整充放校准。"
    elif [ "$EST_CHG_CAP" -gt 0 ] && [ "$EST_DIS_CAP" -gt 0 ]; then
      _dc_d=$(( (EST_CHG_CAP - EST_DIS_CAP) * 1000 / _H_DESIGN_TYP ))
      [ "$_dc_d" -lt 0 ] && _dc_d=$((- _dc_d))
      if [ "$_dc_d" -ge 50 ]; then
        _H_DIAG_TAG="充放差偏大"
        _H_DIAG_MSG="充电估算 (${_H_EST_CHG_PCT}%) 与放电估算 (${_H_EST_DIS_PCT}%) 差值 ≥5%，可能受高负载放电内阻或低温影响。"
      fi
    fi
    if [ -z "$_H_DIAG_MSG" ]; then
      if [ "$_H_T1_AVAIL" -eq 1 ] && [ $((_t3_10 - _t1_10)) -ge 30 ]; then
        _H_DIAG_TAG="原厂偏保守"
        _H_DIAG_MSG="原厂标称 ${_H_SYS_SOH}% 受循环老化模型/降压保护影响偏保守；真实续航更贴近实测 ${_H_T3_PCT}% 与库仑计 ${_H_BMS_PCT_T}% 区间。"
      else
        _H_DIAG_TAG="三轨一致"
        _H_DIAG_MSG="三轨健康度趋势一致（库仑计 ${_H_BMS_PCT_T}% / 实测 ${_H_T3_PCT}%），电量计状态良好。"
      fi
    fi
  elif [ "$_H_T1_AVAIL" -eq 1 ] && [ "$_H_T2_AVAIL" -eq 1 ]; then
    _H_DIAG_TAG="待充放实测"
    _H_DIAG_MSG="原厂 ${_H_SYS_SOH}% · 库仑计 ${_H_BMS_PCT_T}%；待完成一次 ΔSOC≥25% 充/放电后补齐第三轨实测验证。"
  else
    _H_DIAG_TAG="信息采集就绪"
    _H_DIAG_MSG="已按当前机型自动适配健康度口径（设计基准 ${_H_DESIGN_TYP}mAh · ${DESIGN_SRC}）。"
  fi

  # 电芯实时电压/温度/一致性体检（双芯拆分，单芯精简）
  _H_MV=0; _H_SV=0; _H_MI=0; _H_SI=0; _H_MT=0; _H_ST=0; _H_MSOC=0; _H_SSOC=0
  if [ "$CELL_TOPO" = "dual" ]; then
    if [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/masterbq27426_voltage_now" && is_uint "$_V" && [ "$_V" -gt 2000 ]; then
      _H_MV="$_V"
    elif [ -n "$PSY_MAIN" ] && rd_one "$PSY_ROOT/$PSY_MAIN/voltage_now" && is_uint "$_V"; then
      _H_MV=$((_V / 1000))
    fi
    if [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/slavebq27426_voltage_now" && is_uint "$_V" && [ "$_V" -gt 2000 ]; then
      _H_SV="$_V"
    elif [ -n "$PSY_SUB" ] && rd_one "$PSY_ROOT/$PSY_SUB/voltage_now" && is_uint "$_V"; then
      _H_SV=$((_V / 1000))
    fi
    if [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/masterbq27426_current_now" && is_int "$_V"; then
      _H_MI="$_V"
    elif [ -n "$PSY_MAIN" ] && rd_one "$PSY_ROOT/$PSY_MAIN/current_now" && is_int "$_V"; then
      _H_MI=$((_V / 1000))
    fi
    if [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/slavebq27426_current_now" && is_int "$_V"; then
      _H_SI="$_V"
    elif [ -n "$PSY_SUB" ] && rd_one "$PSY_ROOT/$PSY_SUB/current_now" && is_int "$_V"; then
      _H_SI=$((_V / 1000))
    fi
    if [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/masterbq27426_temp" && is_int "$_V"; then
      _H_MT="$_V"
    elif rd_one "$PSY_ROOT/$PSY_BAT/temp" && is_int "$_V"; then
      _H_MT="$_V"
    fi
    if [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/slavebq27426_temp" && is_int "$_V"; then
      _H_ST="$_V"
    elif [ -n "$PSY_SUB" ] && rd_one "$PSY_ROOT/$PSY_SUB/temp" && is_int "$_V"; then
      _H_ST="$_V"
    fi
    [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/master_batt_raw_soc" && is_uint "$_V" && _H_MSOC="$_V"
    [ "$HAS_CMS" -eq 1 ] && rd_one "$CMS_ROOT/slave_batt_raw_soc" && is_uint "$_V" && _H_SSOC="$_V"

    _H_DV=$((_H_MV - _H_SV)); [ "$_H_DV" -lt 0 ] && _H_DV=$((- _H_DV))
    _H_DT=$((_H_MT - _H_ST)); [ "$_H_DT" -lt 0 ] && _H_DT=$((- _H_DT))
    _H_DSOC=$((_H_MSOC - _H_SSOC)); [ "$_H_DSOC" -lt 0 ] && _H_DSOC=$((- _H_DSOC))
    if [ "$_H_DV" -le 20 ] && [ "$_H_DT" -le 35 ] && [ "$_H_DSOC" -le 2 ]; then
      _H_CONSIST="极佳"
    elif [ "$_H_DV" -le 45 ] && [ "$_H_DT" -le 55 ] && [ "$_H_DSOC" -le 4 ]; then
      _H_CONSIST="正常"
    else
      _H_CONSIST="偏大"
    fi
  else
    rd_one "$PSY_ROOT/$PSY_BAT/voltage_now" && is_uint "$_V" && _H_MV=$((_V / 1000))
    rd_one "$PSY_ROOT/$PSY_BAT/temp" && is_int "$_V" && _H_MT="$_V"
    _H_DV=0; _H_DT=0; _H_DSOC=0; _H_CONSIST="单电芯"
  fi
}

record_health_snap() {
  read_health_metrics
  [ "$_H_SYS_SOH" -eq 0 ] && [ "$_H_BMS_FCC" -eq 0 ] && [ "$_H_T3_CAP" -eq 0 ] && return 0
  _today="$(date '+%Y-%m-%d' 2>/dev/null)"
  [ -n "$_today" ] || return 0
  _row="${_today}${TAB}${_H_CYCLES}${TAB}${_H_SYS_SOH}${TAB}${_H_T3_CAP}${TAB}${_H_BMS_FCC}${TAB}${_H_VFLOAT}${TAB}${_H_DESIGN_TYP}"
  _tmp="$HEALTH_HIST.tmp.$$"
  if [ -r "$HEALTH_HIST" ]; then
    "$AWK_BIN" -F'\t' -v d="$_today" -v r="$_row" -v mx="$HEALTH_HIST_MAX" '
      NF >= 6 {
        if ($1 == d) { next }
        lines[++n] = $0
      }
      END {
        lines[++n] = r
        st = n - mx + 1
        if (st < 1) st = 1
        for (i = st; i <= n; i++) print lines[i]
      }
    ' "$HEALTH_HIST" > "$_tmp" 2>/dev/null
  else
    printf '%s\n' "$_row" > "$_tmp" 2>/dev/null
  fi
  if [ -s "$_tmp" ]; then
    chmod 600 "$_tmp" 2>/dev/null
    mv -f "$_tmp" "$HEALTH_HIST" 2>/dev/null
  else
    rm -f "$_tmp" 2>/dev/null
  fi
}

do_health_ui() {
  read_health_metrics
  if [ ! -s "$HEALTH_HIST" ]; then
    record_health_snap
  fi
  _hist_str=""
  _wear_rate="-"
  if [ -r "$HEALTH_HIST" ]; then
    _hist_out="$("$AWK_BIN" -F'\t' -v dtyp="$_H_DESIGN_TYP" '
      NF >= 6 {
        n++
        dt[n] = $1; cyc[n] = $2 + 0; sys[n] = $3 + 0; est[n] = $4 + 0; bms[n] = $5 + 0; vf[n] = $6 + 0
        des[n] = (NF >= 7 && ($7 + 0) > 0 ? $7 + 0 : dtyp)
        s = (s == "" ? "" : s ";") dt[n] "|" cyc[n] "|" sys[n] "|" est[n] "|" bms[n] "|" vf[n] "|" des[n]
      }
      END {
        wr = "-"
        if (n >= 2 && (cyc[n] - cyc[1]) >= 10) {
          p1 = (est[1] > 0 ? est[1] * 100.0 / des[1] : (bms[1] > 0 ? bms[1] * 100.0 / des[1] : sys[1]))
          p2 = (est[n] > 0 ? est[n] * 100.0 / des[n] : (bms[n] > 0 ? bms[n] * 100.0 / des[n] : sys[n]))
          if (p1 > 0 && p2 > 0) {
            rate = (p2 - p1) * 100.0 / (cyc[n] - cyc[1])
            wr = sprintf("%+.1f%%/百次", rate)
          }
        }
        printf "%s\t%s\n", wr, s
      }
    ' "$HEALTH_HIST" 2>/dev/null)"
    _wear_rate="${_hist_out%%	*}"
    _hist_str="${_hist_out#*	}"
    [ -n "$_wear_rate" ] || _wear_rate="-"
  fi

  printf 'TOPO=%s;;TIER=%s;;T1_AVAIL=%s;;SYS_SOH=%s;;T1_SRC=%s;;LEARN_SOH=%s;;CYCLES=%s;;BOARD_CYC=%s;;VFLOAT=%s;;DESIGN_TYP=%s;;DESIGN_RATED=%s;;DESIGN_SRC=%s;;T2_AVAIL=%s;;BMS_FCC=%s;;MAIN_FCC=%s;;SUB_FCC=%s;;BMS_PCT=%s;;T3_AVAIL=%s;;T3_CAP=%s;;T3_PCT=%s;;T3_SRC=%s;;EST_CHG_CAP=%s;;EST_CHG_PCT=%s;;EST_CHG_DSOC=%s;;EST_CHG_CONF=%s;;EST_DIS_CAP=%s;;EST_DIS_PCT=%s;;EST_DIS_DSOC=%s;;EST_DIS_CONF=%s;;PEND_DIR=%s;;PEND_DSOC=%s;;FG_CAP=%s;;FG_DSOC=%s;;FG_PASS=%s;;DIAG_TAG=%s;;DIAG_MSG=%s;;WEAR_RATE=%s;;MV=%s;;SV=%s;;DV=%s;;MT=%s;;ST=%s;;DT=%s;;MSOC=%s;;SSOC=%s;;DSOC=%s;;MI=%s;;SI=%s;;CONSIST=%s;;HIST=%s;;END=ok\n' \
    "$CELL_TOPO" "$CAP_TIER" "$_H_T1_AVAIL" "$_H_SYS_SOH" "$_H_T1_SRC" "$_H_LEARN_SOH" \
    "$_H_CYCLES" "$_H_BOARD_CYC" "$_H_VFLOAT" "$_H_DESIGN_TYP" "$_H_DESIGN_RATED" "$DESIGN_SRC" \
    "$_H_T2_AVAIL" "$_H_BMS_FCC" "$_H_MAIN_FCC" "$_H_SUB_FCC" "$_H_BMS_PCT_T" \
    "$_H_T3_AVAIL" "$_H_T3_CAP" "$_H_T3_PCT" "$_H_T3_SRC" \
    "$EST_CHG_CAP" "$_H_EST_CHG_PCT" "$EST_CHG_DSOC" "$EST_CHG_CONF" \
    "$EST_DIS_CAP" "$_H_EST_DIS_PCT" "$EST_DIS_DSOC" "$EST_DIS_CONF" \
    "$_H_PEND_DIR" "$_H_PEND_DSOC" "$_H_FG_CAP" "$_H_FG_DSOC" "$_H_FG_PASS" \
    "$_H_DIAG_TAG" "$_H_DIAG_MSG" "$_wear_rate" \
    "$_H_MV" "$_H_SV" "$_H_DV" "$(fmt_mc $((_H_MT * 100)))" "$(fmt_mc $((_H_ST * 100)))" "$(fmt_mc $((_H_DT * 100)))" \
    "$_H_MSOC" "$_H_SSOC" "$_H_DSOC" "$_H_MI" "$_H_SI" "$_H_CONSIST" "$_hist_str"
}

# ------------------------------------------------------------------------------
# 12. 单次充电历史归档、效率能量积分与智能总结引擎（兼容正/负电流极性与通用机型）
# ------------------------------------------------------------------------------
run_trace_sessions_awk() {
  _ts_mode="$1"
  [ -r "$TRACE_FILE" ] || return 0
  "$AWK_BIN" -F',' -v mode="$_ts_mode" '
    function flush_session(s_idx, st, en) {
      if (en < st) return
      dur_s = row_up[en] - row_up[st]
      s_soc = row_soc[st] + 0
      e_soc = row_soc[en] + 0
      dsoc = e_soc - s_soc
      if (mode != "live" && dur_s < 60 && dsoc < 2) return

      in_wh = 0; bat_wh = 0; off_in_wh = 0; off_bat_wh = 0; chg_mah = 0
      peak_in = 0; peak_off = 0; peak_bat = 0; peak_idx = st
      sum_in_w = 0; sum_bat_w = 0; sum_t = 0
      max_tb = row_tb[st]; max_tsub = row_tsub[st]; max_tsh = row_tsh[st]
      max_tusb = row_tusb[st]; max_tpmos = row_tpmos[st]
      t_tot = 0; t_boost = 0; t_scron = 0; t_th_sh = 0; t_th_b = 0; t_th_sub = 0; t_th_usb = 0; t_th_pmos = 0; t_slow = 0; t_trickle = 0
      fchg_cnt = 0; mon_cnt = 0

      for (i = st; i <= en; i++) {
        if (i == st) {
          dt = (en > st ? row_up[st+1] - row_up[st] : 10)
        } else {
          dt = row_up[i] - row_up[i-1]
        }
        if (dt < 1) dt = 1
        if (dt > 30) dt = 30

        pw = (row_inw[i] > 0 ? row_inw[i] : row_batw[i])
        if (pw > peak_in) { peak_in = pw; peak_idx = i }
        if (row_scr[i] == "0" && pw > peak_off) peak_off = pw
        if (row_batw[i] > peak_bat) peak_bat = row_batw[i]
        if (row_tb[i] > max_tb) max_tb = row_tb[i]
        if (row_tsub[i] > max_tsub) max_tsub = row_tsub[i]
        if (row_tsh[i] > max_tsh) max_tsh = row_tsh[i]
        if (row_tusb[i] > max_tusb) max_tusb = row_tusb[i]
        if (row_tpmos[i] > max_tpmos) max_tpmos = row_tpmos[i]
        if (row_fchg[i] == "1") fchg_cnt++
        if (row_ph[i] == "monitor_chg") mon_cnt++

        bma_abs = (row_bma[i] < 0 ? -row_bma[i] : row_bma[i])
        # 兼容正/负电流极性及无 USB 电流节点机型
        if (row_online[i] == "1" && row_ph[i] != "full_done" && (row_inw[i] > 1.0 || row_batw[i] > 1.0)) {
          if (row_inw[i] > 1.0) {
            in_wh += row_inw[i] * dt / 3600.0
            sum_in_w += row_inw[i] * dt
          } else {
            sum_in_w += row_batw[i] * dt
          }
          bat_wh += row_batw[i] * dt / 3600.0
          chg_mah += bma_abs * dt / 3600.0
          sum_bat_w += row_batw[i] * dt
          sum_t += dt
          if (row_scr[i] == "0" && row_inw[i] > 1.0) {
            off_in_wh += row_inw[i] * dt / 3600.0
            off_bat_wh += row_batw[i] * dt / 3600.0
          }
        }

        t_tot += dt
        ph = row_ph[i]
        if (ph == "screen_off_boost" || ph == "turbo_boost") {
          if ((row_soc[i] + 0) >= 85 && pw < 18.0) t_trickle += dt
          else t_boost += dt
        } else if (ph == "screen_on_cool") {
          t_scron += dt
        } else if (ph == "screen_on_warm" || ph == "screen_on_hot" || ph == "screen_on_cap" || ph == "on_hard_cap") {
          t_scron += dt
          if (row_tsh[i] >= 37.5) t_th_sh += dt
          else if (row_tsub[i] >= 40.5) t_th_sub += dt
          else t_th_b += dt
        } else if (ph ~ /guardA|guardB|hard_cap|release/) {
          if (row_tpmos[i] >= 60.0) t_th_pmos += dt
          else if (row_tusb[i] >= 52.0) t_th_usb += dt
          else if (row_tsub[i] >= 45.5) t_th_sub += dt
          else t_th_b += dt
        } else if (ph == "wait_proto") {
          t_slow += dt
        } else if (ph == "full_done") {
          t_trickle += dt
        } else if (ph == "monitor_chg") {
          if ((row_soc[i] + 0) >= 85 && pw < 18.0) t_trickle += dt
          else if (row_scr[i] == "1") t_scron += dt
          else t_boost += dt
        }
      }

      dur_m = dur_s / 60.0
      if (dur_m < 0.1) dur_m = 0.1
      avg_in = (sum_t > 0 ? sum_in_w / sum_t : 0)
      avg_bat = (sum_t > 0 ? sum_bat_w / sum_t : 0)

      eff_all = (in_wh >= 0.05 ? (bat_wh / in_wh * 100.0) : 0)
      if (eff_all > 99.5) eff_all = 99.5
      eff_off = (off_in_wh >= 0.05 ? (off_bat_wh / off_in_wh * 100.0) : 0)
      if (eff_off > 99.5) eff_off = 99.5

      dt_b = max_tb - row_tb[st]
      dt_sub = max_tsub - row_tsub[st]
      dt_sh = max_tsh - row_tsh[st]

      if (t_tot < 1) t_tot = 1
      p_boost = int(t_boost * 100 / t_tot + 0.5)
      p_scron = int(t_scron * 100 / t_tot + 0.5)
      p_therm = int((t_th_sh + t_th_b + t_th_sub + t_th_usb + t_th_pmos) * 100 / t_tot + 0.5)
      p_trickle = int(t_trickle * 100 / t_tot + 0.5)

      tags = ""
      if (mon_cnt > 0) tags = "通用监测"
      if (p_boost >= 10) tags = (tags == "" ? "" : tags ",") (mon_cnt > 0 ? "熄屏充电 " : "熄屏满速 ") p_boost "%"
      if (p_scron >= 10) tags = (tags == "" ? "" : tags ",") (mon_cnt > 0 ? "亮屏使用 " : "亮屏控温 ") p_scron "%"
      if (p_therm >= 8) {
        if (t_th_sh >= t_th_b && t_th_sh >= t_th_sub && t_th_sh >= t_th_pmos && t_th_sh >= t_th_usb)
          tags = (tags == "" ? "" : tags ",") "外壳温控 " p_therm "%"
        else if (t_th_sub >= t_th_b && t_th_sub >= t_th_pmos)
          tags = (tags == "" ? "" : tags ",") "副芯温控 " p_therm "%"
        else if (t_th_pmos >= t_th_b)
          tags = (tags == "" ? "" : tags ",") "PMOS温控 " p_therm "%"
        else if (t_th_usb >= t_th_b)
          tags = (tags == "" ? "" : tags ",") "USB温控 " p_therm "%"
        else
          tags = (tags == "" ? "" : tags ",") "电池温控 " p_therm "%"
      }
      if (p_trickle >= 15) tags = (tags == "" ? "" : tags ",") "高电涓流 " p_trickle "%"
      if (max_tb <= 39.5) tags = (tags == "" ? "" : tags ",") "低温护电"
      if (tags == "") tags = "平稳充电"

      if (mon_cnt == 0 && fchg_cnt == 0 && peak_in < 18.0) {
        grade = "常规慢充"
        reason = "全程未握上快充协议，功率受限于常规充电"
      } else if (p_scron >= 55 && eff_all > 0 && eff_all < 84.0) {
        grade = "亮屏分流"
        reason = sprintf("亮屏使用占比 %d%%，屏幕与SoC分流拉低了入池效率，峰值温 %.1f°C", p_scron, max_tsh)
      } else if (p_therm >= 35 || max_tb >= 43.0) {
        grade = "温控偏热"
        reason = sprintf("电池峰值 %.1f°C，温控降档占比 %d%%，建议改善散热环境", max_tb, p_therm)
      } else if (peak_in >= 45.0 && (eff_all >= 88.0 || eff_all == 0)) {
        grade = "极速优秀"
        reason = sprintf("峰值冲至 %.1fW，转换高效且温升平稳（电池峰 %.1f°C）", (peak_off > 0 ? peak_off : peak_in), max_tb)
      } else if (max_tb <= 39.5) {
        grade = "低温护电"
        reason = sprintf("平均功率 %.1fW，全程电池温度守在 %.1f°C 以下，非常有利于电芯寿命", avg_in, max_tb)
      } else {
        grade = "均衡高效"
        reason = sprintf("平均功率 %.1fW，温升控制均衡（电池 %+.1f°C）", avg_in, dt_b)
      }

      eff_str = (eff_all > 0 ? sprintf("，综合效率 %.1f%%%s", eff_all, (eff_off > 0 && p_scron >= 15 ? sprintf("（熄屏 %.1f%%）", eff_off) : "")) : "")
      summ = sprintf("本次 %d%%→%d%% 用时 %.1f 分钟，入池 %.0fmAh (%.2fWh)%s；%s。", s_soc, e_soc, dur_m, chg_mah, bat_wh, eff_str, reason)

      total = en - st + 1
      max_pts = 60
      for (k in keep) delete keep[k]
      if (total <= max_pts) {
        for (i = st; i <= en; i++) keep[i] = 1
      } else {
        step = (total - 1) / (max_pts - 1)
        for (k = 0; k < max_pts; k++) {
          idx = st + int(k * step + 0.5)
          if (idx > en) idx = en
          keep[idx] = 1
        }
        keep[st] = 1; keep[peak_idx] = 1; keep[en] = 1
      }
      out = ""
      for (i = st; i <= en; i++) {
        if (keep[i]) {
          tshort = row_time[i]
          sub(/^[0-9-]+ /, "", tshort)
          pt = sprintf("%s|%s|%s|%.1f|%.1f|%.1f|%.1f|%s|%s", tshort, row_soc[i], row_scr[i], row_inw[i], row_batw[i], row_tsh[i], row_tb[i], row_scale[i], row_ph[i])
          out = (out == "" ? pt : out ";" pt)
        }
      }

      sk = row_time[st]
      gsub(/[^0-9]/, "", sk)
      sid = substr(sk, 1, 8) "_" row_up[st]

      if (mode == "live") {
        printf "ID=live;;STIME=%s;;ETIME=%s;;DUR=%.1f;;SSOC=%d;;ESOC=%d;;IN_WH=%.2f;;BAT_WH=%.2f;;CHG_MAH=%.0f;;EFF_ALL=%.1f;;EFF_OFF=%.1f;;AVG_IN=%.1f;;AVG_BAT=%.1f;;PEAK_IN=%.1f;;PEAK_OFF=%.1f;;PEAK_BAT=%.1f;;DT_B=%.1f;;DT_SUB=%.1f;;DT_SH=%.1f;;MAX_TB=%.1f;;MAX_TSUB=%.1f;;MAX_TSH=%.1f;;MAX_TUSB=%.1f;;MAX_TPMOS=%.1f;;GRADE=%s;;TAGS=%s;;SUMMARY=%s;;PTS=%s;;END=ok\n", \
          row_time[st], row_time[en], dur_m, s_soc, e_soc, in_wh, bat_wh, chg_mah, eff_all, eff_off, \
          avg_in, avg_bat, peak_in, peak_off, peak_bat, dt_b, dt_sub, dt_sh, \
          max_tb, max_tsub, max_tsh, max_tusb, max_tpmos, grade, tags, summ, out
      } else {
        printf "%s\t%s\t%s\t%.1f\t%d\t%d\t%.2f\t%.2f\t%.0f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%s\t%s\t%s\t%s\n", \
          sid, row_time[st], row_time[en], dur_m, s_soc, e_soc, in_wh, bat_wh, chg_mah, eff_all, eff_off, \
          avg_in, avg_bat, peak_in, peak_off, peak_bat, dt_b, dt_sub, dt_sh, \
          max_tb, max_tsub, max_tsh, max_tusb, max_tpmos, grade, tags, summ, out
      }
    }
    NR == 1 { next }
    NF < 22 { next }
    $1 !~ /^[0-9]+$/ { next }
    {
      up = $1 + 0
      ph = $7
      if (ph == "unplugged") {
        prev_unplug = 1
        next
      }
      if (n == 0 || prev_unplug == 1 || (up - prev_up) > 180) {
        s_cnt++
        s_start[s_cnt] = n + 1
      }
      n++
      s_end[s_cnt] = n
      row_up[n]     = up
      row_time[n]   = $2
      row_soc[n]    = $3
      row_online[n] = $4
      row_fchg[n]   = $5
      row_scr[n]    = $6
      row_ph[n]     = ph
      row_scale[n]  = $9
      row_inw[n]    = $13 + 0
      row_bma[n]    = $15 + 0
      row_batw[n]   = $17 + 0
      row_tb[n]     = $18 + 0
      row_tsub[n]   = $19 + 0
      row_tsh[n]    = $20 + 0
      row_tusb[n]   = $21 + 0
      row_tpmos[n]  = $22 + 0
      prev_up = up
      prev_unplug = 0
    }
    END {
      if (n == 0 || s_cnt == 0) {
        if (mode == "live") printf "ID=none;;END=ok\n"
        exit
      }
      if (mode == "all") {
        for (s = 1; s <= s_cnt; s++) flush_session(s, s_start[s], s_end[s])
      } else {
        flush_session(s_cnt, s_start[s_cnt], s_end[s_cnt])
      }
    }
  ' "$TRACE_FILE" 2>/dev/null
}

archive_sessions_from_trace() {
  _as_mode="$1"
  [ "$_as_mode" = "all" ] || _as_mode="latest"
  [ -r "$TRACE_FILE" ] || return 0
  _new_rows="$(run_trace_sessions_awk "$_as_mode")"
  [ -n "$_new_rows" ] || return 0

  _tmp_in="$SESSIONS_FILE.in.$$"
  _tmp_out="$SESSIONS_FILE.out.$$"
  printf '%s\n' "$_new_rows" > "$_tmp_in" 2>/dev/null
  if [ -r "$SESSIONS_FILE" ]; then
    "$AWK_BIN" -F'\t' -v mx="$SESSIONS_MAX" '
      FNR == NR {
        if (NF >= 28) {
          id = $1
          if (!(id in seen)) { order[++cnt] = id; seen[id] = 1 }
          rec[id] = $0
        }
        next
      }
      {
        if (NF >= 28) {
          id = $1
          if (!(id in seen)) { order[++cnt] = id; seen[id] = 1 }
          rec[id] = $0
        }
      }
      END {
        st = cnt - mx + 1
        if (st < 1) st = 1
        for (i = st; i <= cnt; i++) print rec[order[i]]
      }
    ' "$SESSIONS_FILE" "$_tmp_in" > "$_tmp_out" 2>/dev/null
  else
    tail -n "$SESSIONS_MAX" "$_tmp_in" > "$_tmp_out" 2>/dev/null
  fi
  rm -f "$_tmp_in" 2>/dev/null
  if [ -s "$_tmp_out" ]; then
    chmod 600 "$_tmp_out" 2>/dev/null
    mv -f "$_tmp_out" "$SESSIONS_FILE" 2>/dev/null
  else
    rm -f "$_tmp_out" 2>/dev/null
  fi
}

do_sessions_ui() {
  ensure_hw_cache
  if [ ! -s "$SESSIONS_FILE" ] && [ -s "$TRACE_FILE" ]; then
    archive_sessions_from_trace all
  fi
  _online=0; read_plugged_online && _online=1
  _live_item=""
  if [ "$_online" = "1" ] && [ -s "$TRACE_FILE" ]; then
    _lr="$(run_trace_sessions_awk latest)"
    if [ -n "$_lr" ]; then
      _live_item="$(printf '%s\n' "$_lr" | "$AWK_BIN" -F'\t' 'NF>=28{ printf "live|%s|%s|%s|%s|%s|%s|%s|%s|%s|1", $2, $3, $4, $5, $6, $14, $10, $9, $25 }')"
    fi
  fi
  _list=""
  _cnt=0
  if [ -n "$_live_item" ]; then
    _list="$_live_item"
    _cnt=1
  fi
  if [ -r "$SESSIONS_FILE" ]; then
    _hist_list="$("$AWK_BIN" -F'\t' '
      NF >= 28 { rows[++n] = $1 "|" $2 "|" $3 "|" $4 "|" $5 "|" $6 "|" $14 "|" $10 "|" $9 "|" $25 "|0" }
      END {
        out = ""
        for (i = n; i >= 1; i--) out = (out == "" ? rows[i] : out ";" rows[i])
        printf "%d\t%s\n", n, out
      }
    ' "$SESSIONS_FILE" 2>/dev/null)"
    _hcnt="${_hist_list%%	*}"
    _hstr="${_hist_list#*	}"
    if is_uint "$_hcnt" && [ "$_hcnt" -gt 0 ] && [ -n "$_hstr" ]; then
      _cnt=$((_cnt + _hcnt))
      _list="${_list:+${_list};}${_hstr}"
    fi
  fi
  printf 'COUNT=%s;;LIST=%s;;END=ok\n' "$_cnt" "$_list"
}

do_session_detail_ui() {
  ensure_hw_cache
  _req_id="$1"
  if [ ! -s "$SESSIONS_FILE" ] && [ -s "$TRACE_FILE" ]; then
    archive_sessions_from_trace all
  fi
  if [ "$_req_id" = "live" ] || [ -z "$_req_id" ]; then
    _online=0; read_plugged_online && _online=1
    if [ "$_req_id" = "live" ] || [ "$_online" = "1" ] || [ ! -s "$SESSIONS_FILE" ]; then
      run_trace_sessions_awk live
      return 0
    fi
  fi
  if [ -r "$SESSIONS_FILE" ]; then
    "$AWK_BIN" -F'\t' -v tid="$_req_id" '
      NF >= 28 {
        last = $0
        if (tid != "" && $1 == tid) { hit = $0 }
      }
      END {
        row = (hit != "" ? hit : last)
        if (row == "") { printf "ID=none;;END=ok\n"; exit }
        split(row, a, "\t")
        printf "ID=%s;;STIME=%s;;ETIME=%s;;DUR=%s;;SSOC=%s;;ESOC=%s;;IN_WH=%s;;BAT_WH=%s;;CHG_MAH=%s;;EFF_ALL=%s;;EFF_OFF=%s;;AVG_IN=%s;;AVG_BAT=%s;;PEAK_IN=%s;;PEAK_OFF=%s;;PEAK_BAT=%s;;DT_B=%s;;DT_SUB=%s;;DT_SH=%s;;MAX_TB=%s;;MAX_TSUB=%s;;MAX_TSH=%s;;MAX_TUSB=%s;;MAX_TPMOS=%s;;GRADE=%s;;TAGS=%s;;SUMMARY=%s;;PTS=%s;;END=ok\n", \
          a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9], a[10], a[11], \
          a[12], a[13], a[14], a[15], a[16], a[17], a[18], a[19], \
          a[20], a[21], a[22], a[23], a[24], a[25], a[26], a[27], a[28]
      }
    ' "$SESSIONS_FILE" 2>/dev/null
  else
    run_trace_sessions_awk live
  fi
}

# ------------------------------------------------------------------------------
# 13. 顶层命令分发
# ------------------------------------------------------------------------------
case "$CMD" in
  daemon)
    run_charge_daemon
    ;;
  status_ui)
    do_status_ui
    ;;
  status_human|status)
    do_status_human
    ;;
  log_ui)
    do_log_ui
    ;;
  export_diag)
    do_export_diag
    ;;
  curve_ui)
    do_curve_ui "$ARG1"
    ;;
  health_ui)
    do_health_ui
    ;;
  health_snap)
    record_health_snap
    printf 'OK|已记录三轨电池健康度快照\n'
    ;;
  est_event)
    # 供事件触发或本地模拟测试：est_event plug|unplug|full [fallback_mah]
    ensure_hw_cache
    _ev_soc=0; rd_one "$PSY_ROOT/$PSY_BAT/capacity" && is_uint "$_V" && _ev_soc="$_V"
    _ev_cc="$(read_charge_counter_mah)"
    case "$ARG1" in
      plug) est_on_plug_in "$_ev_soc" "$_ev_cc" ;;
      unplug) est_on_unplug_or_full "unplug" "$_ev_soc" "$_ev_cc" "${ARG2:-0}" ;;
      full) est_on_unplug_or_full "full" "$_ev_soc" "$_ev_cc" "${ARG2:-0}" ;;
    esac
    printf 'OK|est_event=%s soc=%s cc=%s\n' "$ARG1" "$_ev_soc" "$_ev_cc"
    ;;
  sessions_ui)
    do_sessions_ui
    ;;
  session_detail_ui)
    do_session_detail_ui "$ARG1"
    ;;
  sync_sessions)
    archive_sessions_from_trace all
    printf 'OK|已同步历史充电场次\n'
    ;;
  boot_start|start|apply)
    if ! acquire_lock_dir "$CTL_LOCK" "charge_ctl.sh"; then
      printf 'ERR|控制操作正在进行中，请稍候\n'
      exit 1
    fi
    do_start_or_reload
    _rc=$?
    release_lock_dir "$CTL_LOCK"
    exit "$_rc"
    ;;
  revert|stop)
    if ! acquire_lock_dir "$CTL_LOCK" "charge_ctl.sh"; then
      printf 'ERR|控制操作正在进行中，请稍候\n'
      exit 1
    fi
    do_revert
    _rc=$?
    release_lock_dir "$CTL_LOCK"
    exit "$_rc"
    ;;
  set)
    if ! acquire_lock_dir "$CTL_LOCK" "charge_ctl.sh"; then
      printf 'ERR|控制操作正在进行中，请稍候\n'
      exit 1
    fi
    ensure_cfg
    case "$ARG1" in
      mode)
        case "$ARG2" in
          smart|turbo|cool|stock)
            cfg_set mode "$ARG2"
            do_start_or_reload
            _rc=$?
            ;;
          *)
            printf 'ERR|非法模式: %s\n' "$ARG2"
            _rc=1
            ;;
        esac
        ;;
      on_scale_0|on_scale_1|on_scale_2|on_scale_3|on_hard_scale|off_scale_0|off_scale_1|off_scale_2|off_scale_3|off_delay|opt_trace)
        if is_uint "$ARG2"; then
          cfg_set "$ARG1" "$ARG2"
          do_start_or_reload
          _rc=$?
        else
          printf 'ERR|参数需为正整数: %s\n' "$ARG2"
          _rc=1
        fi
        ;;
      *)
        printf 'ERR|未知配置项: %s\n' "$ARG1"
        _rc=1
        ;;
    esac
    release_lock_dir "$CTL_LOCK"
    exit "$_rc"
    ;;
  *)
    printf 'Usage: %s {start|apply|stop|revert|set <k> <v>|status_ui|health_ui|log_ui|daemon}\n' "$0"
    exit 1
    ;;
esac
