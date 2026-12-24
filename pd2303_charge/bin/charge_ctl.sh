#!/system/bin/sh

# Copyright (C) 2026 bleem (酷安 @skyfjn)
# SPDX-License-Identifier: GPL-3.0-only
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, version 3 of the License.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

# ==============================================================================
#  pd2303_charge · bin/charge_ctl.sh (v1.1.0)
#  vivo X Fold3 (PD2303 / SM8550 / Kernel 5.15) 专属双态智能充电引擎
#
#  核心设计原则：
#    1. 严格模块隔离：仅操作充电子系统 (pmic-votable/USER_IBAT)，绝不触碰任何 CPU / WALT / uclamp / 内存 / F2FS 节点
#    2. 精准控流：实证 PD2303 USER_IBAT 单位为 batt_scale 百分比 (100 = 5400mA)，绝不误当 mA
#    3. 不破硬保护：不碰 DCHG_FCC、不碰 4.500V CV 物理截止压、不碰 USB/NTC 硬件保护、不改 persist.vivo.* 属性
#    4. 双态分治：亮屏温和控温 (守 tz_shell_tmax < 40°C 防杀 X3 大核)；熄屏 3s 解除软限流冲 80W 物理极限 + 四传感器硬红线
#    5. 跨软重启防堆叠：ctl.lock + daemon.lock 四重校验 (boot_id:pid:starttime:cmdline)
#    6. 零 fork 热路径：纯内建 read/printf，拔线立刻归零 force_active=0 并转入低唤醒待机
# ==============================================================================

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"

CMD="$1"
ARG1="$2"
ARG2="$3"

SCRIPT_PATH="$0"
MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd)"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/pd2303_charge"

STATEDIR="/data/adb/pd2303_charge"
CFG="$STATEDIR/config.conf"
STATE="$STATEDIR/state.conf"
TZ_CACHE="$STATEDIR/tz.cache"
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

VOT_ROOT="/sys/kernel/debug/pmic-votable"
VOT_IBAT="$VOT_ROOT/USER_IBAT"
VOT_ACT="$VOT_IBAT/force_active"
VOT_VAL="$VOT_IBAT/force_val"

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
    /proc/sys/*)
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

up_sec() {
  _UP=0
  IFS=". " read -r _UP _ < /proc/uptime 2>/dev/null
  is_uint "$_UP" || _UP=0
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

  _tr_soc=0; rd_one /sys/class/power_supply/battery/capacity && _tr_soc="$_V"
  _tr_uv=0; rd_one /sys/class/power_supply/usb/voltage_now && is_int "$_V" && _tr_uv="$_V"
  _tr_ui=0; rd_one /sys/class/power_supply/usb/current_now && is_int "$_V" && _tr_ui="$_V"
  _tr_bv=0; rd_one /sys/class/power_supply/battery/voltage_now && is_int "$_V" && _tr_bv="$_V"
  _tr_bi=0; rd_one /sys/class/power_supply/battery/current_now && is_int "$_V" && _tr_bi="$_V"
  _tr_si=0; rd_one /sys/class/power_supply/sm_bms_sub/current_now && is_int "$_V" && _tr_si="$_V"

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
# 2. 配置与运行态管理
# ------------------------------------------------------------------------------
ensure_cfg() {
  if [ ! -f "$CFG" ]; then
    cat > "$CFG" <<'EOF'
mode=smart
on_scale_0=100
on_scale_1=75
on_scale_2=55
on_scale_3=35
on_hard_scale=25
off_scale_0=300
off_scale_1=180
off_scale_2=120
off_scale_3=50
off_delay=3
opt_trace=1
EOF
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
  cat > "$_ws_tmp" <<EOF
MODE=$1
PHASE=$2
SCREEN=$3
STAGE=$4
TARGET_ACT=$5
TARGET_VAL=$6
ONLINE=$7
FCHG=$8
CONFLICT=$9
TS=${10}
EOF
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
  [ -r "$MODDIR/module.prop.tpl" ] || return 0
  _umd_tmp="$MODDIR/module.prop.tmp.$$"
  {
    cat "$MODDIR/module.prop.tpl"
    printf 'description=%s\n' "$_umd_text"
  } > "$_umd_tmp" 2>/dev/null && mv -f "$_umd_tmp" "$MODDIR/module.prop" 2>/dev/null
}

# ------------------------------------------------------------------------------
# 3. 跨软重启四重校验单实例锁 (boot_id + pid + starttime + cmdline)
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

  rd_one /proc/sys/kernel/random/boot_id || return 1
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
      rd_one /proc/sys/kernel/random/boot_id || { rmdir "$_al_ld" 2>/dev/null; return 1; }
      _al_boot="$_V"
      proc_stat_info "$$" || { rmdir "$_al_ld" 2>/dev/null; return 1; }
      printf '%s:%s:%s\n' "$_al_boot" "$$" "$_PSTART" > "$_al_ld/owner.$$" 2>/dev/null \
        && mv -f "$_al_ld/owner.$$" "$_al_ld/owner" 2>/dev/null
      IFS= read -r _al_chk < "$_al_ld/owner" 2>/dev/null
      _al_chk="${_al_chk%"$CR"}"
      if [ "$_al_chk" = "$_al_boot:$$:$_PSTART" ]; then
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
# 4. 硬件温区缓存、冲突检测与 pmic-votable 原语
# ------------------------------------------------------------------------------
ensure_debugfs() {
  if [ ! -d "$VOT_ROOT" ]; then
    mount -t debugfs none /sys/kernel/debug 2>/dev/null
  fi
  [ -w "$VOT_ACT" ] && [ -w "$VOT_VAL" ]
}

ensure_tz_cache() {
  _tz_boot=""
  rd_one /proc/sys/kernel/random/boot_id && _tz_boot="$_V"
  if [ -r "$TZ_CACHE" ]; then
    _tz_h=""
    IFS= read -r _tz_h < "$TZ_CACHE" 2>/dev/null
    if [ "$_tz_h" = "BOOT=$_tz_boot" ]; then
      . "$TZ_CACHE" 2>/dev/null
      return 0
    fi
  fi
  _s_tmax=""; _s_shell=""; _s_skin=""; _u_therm=""; _u_zone=""
  for _tz in /sys/class/thermal/thermal_zone*; do
    [ -r "$_tz/type" ] || continue
    rd_one "$_tz/type" || continue
    case "$_V" in
      tz_shell_tmax) _s_tmax="$_tz/temp" ;;
      tz_shell|shell_therm) [ -z "$_s_shell" ] && _s_shell="$_tz/temp" ;;
      skin-msm-therm|quiet_therm) [ -z "$_s_skin" ] && _s_skin="$_tz/temp" ;;
      usb-therm) _u_therm="$_tz/temp" ;;
      usb) [ -z "$_u_zone" ] && _u_zone="$_tz/temp" ;;
    esac
  done
  TZ_SHELL_PATH="${_s_tmax:-${_s_shell:-$_s_skin}}"
  TZ_USB_PATH="${_u_therm:-$_u_zone}"
  {
    printf 'BOOT=%s\n' "$_tz_boot"
    printf 'TZ_SHELL_PATH="%s"\n' "$TZ_SHELL_PATH"
    printf 'TZ_USB_PATH="%s"\n' "$TZ_USB_PATH"
  } > "$TZ_CACHE" 2>/dev/null
}

detect_conflicts() {
  CONFLICTS=""
  if [ -n "$(pidof vfcsd 2>/dev/null)" ]; then
    CONFLICTS="x200pro_charge_boost(vfcsd)"
  elif pgrep -f "x200pro_charge_boost/service.sh" >/dev/null 2>&1; then
    CONFLICTS="x200pro_charge_boost(service)"
  fi
  # 只读巡检：若外部工具强锁了 DCHG_FCC/force_active=1，会屏蔽 USER_IBAT 限流（绝不越权写 DCHG_FCC，仅告警）
  if rd_one "$VOT_ROOT/DCHG_FCC/force_active" && [ "$_V" = "1" ]; then
    [ -n "$CONFLICTS" ] && CONFLICTS="${CONFLICTS},DCHG_FCC_LOCKED" || CONFLICTS="DCHG_FCC_LOCKED(外部锁死)"
  fi
}

# 安全释放 USER_IBAT（任何退出/拔线/原厂模式/超温红线必调）
vot_release() {
  [ -w "$VOT_ACT" ] || return 0
  _cur_a=""
  rd_one "$VOT_ACT" && _cur_a="$_V"
  if [ "$_cur_a" != "0" ]; then
    printf '0' > "$VOT_ACT" 2>/dev/null
  fi
}

# 清理旧模块残留的 factory_mode_state=1 与 USER_INPUT 强注（仅写一次，恢复正常零售态）
sanitize_cms_factory_mode() {
  if rd_one /sys/class/cms_class/factory_mode_state && [ "$_V" = "1" ]; then
    printf '0' > /sys/class/cms_class/factory_mode_state 2>/dev/null
    log_msg "sanitized leftover cms_class/factory_mode_state: 1 -> 0"
  fi
  if [ -w "$VOT_ROOT/USER_INPUT/force_active" ] && rd_one "$VOT_ROOT/USER_INPUT/force_active" && [ "$_V" != "0" ]; then
    printf '0' > "$VOT_ROOT/USER_INPUT/force_active" 2>/dev/null
    log_msg "sanitized leftover USER_INPUT/force_active -> 0"
  fi
}

# 安全写入 USER_IBAT（先写 force_val 再写 force_active=1 以触发 pmic-votable rerun_election；值未变不写）
vot_apply() {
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
# 5. 双屏 + 节流 AOD 亮息屏判定（零 fork 热路径）
# ------------------------------------------------------------------------------
init_screen_detect() {
  _AOD_THRESH=160
  if rd_one /sys/class/backlight/panel1-backlight/max_brightness && is_uint "$_V" && [ "$_V" -gt 1000 ]; then
    _AOD_THRESH=$((_V * 4 / 100))
    [ "$_AOD_THRESH" -lt 120 ] && _AOD_THRESH=120
  fi
  _AOD_NEXT_CHK=0
  _AOD_CACHED_ON=0
}

check_screen_awake() {
  _on0=0; _on1=0; _b0=0; _b1=0
  if rd_one /sys/class/drm/card0-DSI-1/dpms && [ "$_V" = "On" ]; then
    if rd_one /sys/class/backlight/panel0-backlight/brightness && is_uint "$_V" && [ "$_V" -gt 0 ]; then
      _on0=1; _b0="$_V"
    fi
  fi
  if rd_one /sys/class/drm/card0-DSI-2/dpms && [ "$_V" = "On" ]; then
    if rd_one /sys/class/backlight/panel1-backlight/brightness && is_uint "$_V" && [ "$_V" -gt 0 ]; then
      _on1=1; _b1="$_V"
    fi
  fi

  _AWAKE=0
  if [ "$_on0" -eq 0 ] && [ "$_on1" -eq 0 ]; then
    _AOD_CACHED_ON=0
    _AWAKE=0
  elif [ "$_b0" -gt "$_AOD_THRESH" ] || [ "$_b1" -gt "$_AOD_THRESH" ]; then
    _AOD_CACHED_ON=1
    _AWAKE=1
  else
    # 低亮区（如亮度 14 或 AOD）：每 6s 节流复核一次 screen_state（2=真亮屏, 1=灭, 3/4=AOD）
    up_sec
    if [ "$_UP" -ge "$_AOD_NEXT_CHK" ]; then
      _AOD_NEXT_CHK=$((_UP + 6))
      _ss="$(getprop debug.tracing.screen_state 2>/dev/null)"
      [ "$_ss" = "2" ] && _AOD_CACHED_ON=1 || _AOD_CACHED_ON=0
    fi
    _AWAKE="$_AOD_CACHED_ON"
  fi
}

# ------------------------------------------------------------------------------
# 6. 零 fork 双态充电守护主循环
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

run_charge_daemon() {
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
  ensure_debugfs
  sanitize_cms_factory_mode
  ensure_tz_cache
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

  log_msg "daemon started pid=$$ mode=$_MODE shell_tz=${TZ_SHELL_PATH:-none} usb_tz=${TZ_USB_PATH:-none}"

  while [ "$_D_STOP" -eq 0 ]; do
    # 零 fork 自检 config.conf：即使 SIGHUP 未唤醒 sleep，也能在下一拍自动同步最新模式/参数
    _live_m="$(cfg_get mode smart)"
    if [ "$_live_m" != "$_MODE" ]; then
      _D_RELOAD=1
    fi
    if [ "$_D_RELOAD" -eq 1 ]; then
      _D_RELOAD=0
      load_runtime_cfg
      _LAST_PHASE=""
      log_msg "config loaded mode=$_MODE on=[$_ON_S0,$_ON_S1,$_ON_S2,$_ON_S3,hard=$_ON_SH] off=[$_OFF_S0,$_OFF_S1,$_OFF_S2,hard=$_OFF_S3] delay=${_OFF_DELAY}s"
    fi

    up_sec

    # 每 60s 轻量复核冲突进程（绝不与旧 vfcsd 互殴）
    if [ "$_UP" -ge "$_CONFLICT_NEXT_CHK" ]; then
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

    # 读取插线状态
    _online=0
    if rd_one /sys/class/power_supply/usb/online && [ "$_V" = "1" ]; then
      _online=1
    fi

    # 判定双屏亮息屏
    check_screen_awake

    # 冲突或原厂模式：立即释放并休眠
    if [ "$_CONFLICT_STR" != "none" ] || [ "$_MODE" = "stock" ]; then
      vot_release
      _LAST_ACT=0; _LAST_VAL=0
      _phase="stock"
      [ "$_CONFLICT_STR" != "none" ] && _phase="conflict"
      if [ "$_phase" != "$_LAST_PHASE" ]; then
        _LAST_PHASE="$_phase"
        write_state_snap "$_MODE" "$_phase" "$_AWAKE" 0 0 0 "$_online" 0 "$_CONFLICT_STR" "$_UP"
      fi
      _iv=15
      [ "$_D_STOP" -ne 0 ] && break
      sleep "$_iv" &
      _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
      continue
    fi

    # 未插线：立刻归零释放 + 低频休眠
    if [ "$_online" -eq 0 ]; then
      if [ "$_WAS_ONLINE" -eq 1 ] || [ "$_LAST_ACT" -ne 0 ]; then
        vot_release
        log_msg "unplugged -> released USER_IBAT force_active=0"
        if [ "$_WAS_ONLINE" -eq 1 ]; then
          _u_tb=0; rd_one /sys/class/power_supply/battery/temp && is_int "$_V" && _u_tb=$((_V * 100))
          _u_tsub=0; rd_one /sys/class/power_supply/sm_bms_sub/temp && is_int "$_V" && _u_tsub=$((_V * 100))
          _u_tsh=0; [ -n "$TZ_SHELL_PATH" ] && rd_one "$TZ_SHELL_PATH" && is_int "$_V" && _u_tsh="$_V"
          _u_tusb=0; [ -n "$TZ_USB_PATH" ] && rd_one "$TZ_USB_PATH" && is_int "$_V" && _u_tusb="$_V"
          _u_tpmos=0; rd_one /sys/class/cms_class/chg_pmos_temp && is_int "$_V" && _u_tpmos=$((_V * 100))
          trace_row "$_OPT_TRACE" "$_AWAKE" "unplugged" 0 0 "$_u_tb" "$_u_tsub" "$_u_tsh" "$_u_tusb" "$_u_tpmos" 0 0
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

    # 刚插电：清零系统可能重置的 factory_mode_state=1，记录时刻并等待 2s 握手稳定
    if [ "$_WAS_ONLINE" -eq 0 ]; then
      sanitize_cms_factory_mode
      _WAS_ONLINE=1
      _PLUG_UP="$_UP"
      _SCR_OFF_UP=0
      _ON_STAGE=0; _ON_COOL_CNT=0
      _OFF_STAGE=0; _OFF_COOL_CNT=0
      log_msg "plugged in (awake=$_AWAKE), waiting protocol handshake"
    fi

    # 协议门禁与满电深睡退避（砍掉过夜与 5V 慢充无效唤醒）
    _fchg=0
    if rd_one /sys/class/cms_class/fastchg_is_ok && [ "$_V" = "1" ]; then
      _fchg=1
    fi
    _vbus=0
    if rd_one /sys/class/power_supply/usb/voltage_now && is_uint "$_V"; then
      _vbus="$_V"
    fi
    _bst=""
    rd_one /sys/class/power_supply/battery/status && _bst="$_V"
    _soc_now=0
    rd_one /sys/class/power_supply/battery/capacity && is_uint "$_V" && _soc_now="$_V"
    _bi_now=0
    rd_one /sys/class/power_supply/battery/current_now && is_int "$_V" && _bi_now="$_V"
    _bma_abs=$((_bi_now / 1000))
    [ "$_bma_abs" -lt 0 ] && _bma_abs=$((- _bma_abs))

    # 满电态：Battery Status == Full 或 (SOC>=99 且 电流<500mA 且非快充) -> 释放 USER_IBAT 并 30s 深睡
    if [ "$_bst" = "Full" ] || { [ "$_soc_now" -ge 99 ] && [ "$_bma_abs" -lt 500 ] && [ "$_fchg" -eq 0 ]; }; then
      vot_release
      _LAST_ACT=0; _LAST_VAL=0
      if [ "$_LAST_PHASE" != "full_done" ]; then
        _LAST_PHASE="full_done"
        log_msg "battery full (soc=${_soc_now}% status=${_bst:-none}) -> released USER_IBAT, 30s sleep"
        write_state_snap "$_MODE" "full_done" "$_AWAKE" 0 0 0 1 0 "none" "$_UP"
        _f_tb=0; rd_one /sys/class/power_supply/battery/temp && is_int "$_V" && _f_tb=$((_V * 100))
        _f_tsub=0; rd_one /sys/class/power_supply/sm_bms_sub/temp && is_int "$_V" && _f_tsub=$((_V * 100))
        _f_tsh=0; [ -n "$TZ_SHELL_PATH" ] && rd_one "$TZ_SHELL_PATH" && is_int "$_V" && _f_tsh="$_V"
        _f_tusb=0; [ -n "$TZ_USB_PATH" ] && rd_one "$TZ_USB_PATH" && is_int "$_V" && _f_tusb="$_V"
        _f_tpmos=0; rd_one /sys/class/cms_class/chg_pmos_temp && is_int "$_V" && _f_tpmos=$((_V * 100))
        trace_row "$_OPT_TRACE" "$_AWAKE" "full_done" 0 0 "$_f_tb" "$_f_tsub" "$_f_tsh" "$_f_tusb" "$_f_tpmos" 1 0
        archive_sessions_from_trace latest
        record_health_snap
      fi
      [ "$_D_STOP" -ne 0 ] && break
      sleep 30 &
      _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
      continue
    fi

    if [ $((_UP - _PLUG_UP)) -lt 2 ] || { [ "$_fchg" -eq 0 ] && [ "$_vbus" -lt 7500000 ]; }; then
      vot_release
      _LAST_ACT=0; _LAST_VAL=0
      if [ "$_LAST_PHASE" != "wait_proto" ]; then
        _LAST_PHASE="wait_proto"
        write_state_snap "$_MODE" "wait_proto" "$_AWAKE" 0 0 0 1 "$_fchg" "none" "$_UP"
      fi
      _wiv=2
      [ $((_UP - _PLUG_UP)) -ge 30 ] && _wiv=15
      [ "$_D_STOP" -ne 0 ] && break
      sleep "$_wiv" &
      _D_SPID=$!; wait "$_D_SPID" 2>/dev/null; _D_SPID=""
      continue
    fi

    # 读取四路温度（全零 fork，单位统一为 m°C）
    _t_batt=0
    if rd_one /sys/class/power_supply/battery/temp && is_int "$_V"; then
      _t_batt=$((_V * 100))
    fi
    _t_sub=0
    if rd_one /sys/class/power_supply/sm_bms_sub/temp && is_int "$_V"; then
      _t_sub=$((_V * 100))
    fi
    _t_shell=0
    if [ -n "$TZ_SHELL_PATH" ] && rd_one "$TZ_SHELL_PATH" && is_int "$_V"; then
      _t_shell="$_V"
    fi
    _t_usb=0
    if [ -n "$TZ_USB_PATH" ] && rd_one "$TZ_USB_PATH" && is_int "$_V"; then
      _t_usb="$_V"
    elif rd_one /sys/class/power_supply/usb/temp && is_int "$_V"; then
      _t_usb=$((_V * 100))
    fi
    _t_pmos=0
    if rd_one /sys/class/cms_class/chg_pmos_temp && is_int "$_V"; then
      _t_pmos=$((_V * 100))
    fi

    # 判定有效熄屏（必须连续灭屏 >= off_delay 秒，亮屏 0 延迟即时切换）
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

    _tgt_act=0
    _tgt_val=0
    _phase=""
    _stage=0

    if [ "$_MODE" != "turbo" ] && [ "$_eff_awake" -eq 1 ]; then
      # ---------- 亮屏模式：温和防卡（守 tz_shell_tmax < 40°C + 副芯纳入 + 硬红线强压不撤阀）----------
      _OFF_STAGE=0; _OFF_COOL_CNT=0

      # 硬红线优先：绝不撤阀放飞原厂快充！强压最低保护档 (on_hard_scale=25, ~1.35A / 6-10W)
      if [ "$_t_batt" -ge 44500 ] || [ "$_t_sub" -ge 48000 ] || [ "$_t_usb" -ge 56000 ]; then
        _ON_STAGE=3; _ON_COOL_CNT=0
        _tgt_act=1; _tgt_val="$_ON_SH"; _stage=9; _phase="on_hard_cap"
      else
        # 综合外壳、主芯、副芯(折算 -3.0°C) 三路取最高，防副芯先烫手
        _t_use="$_t_shell"
        [ "$_t_batt" -gt "$_t_use" ] && _t_use="$_t_batt"
        _t_sub_adj=$((_t_sub - 3000))
        [ "$_t_sub_adj" -gt "$_t_use" ] && _t_use="$_t_sub_adj"

        # 立即升级档位（0 延迟防温升冲过头）
        _want_st="$_ON_STAGE"
        if [ "$_t_use" -ge 39800 ]; then
          [ "$_want_st" -lt 3 ] && _want_st=3
        elif [ "$_t_use" -ge 38800 ]; then
          [ "$_want_st" -lt 2 ] && _want_st=2
        elif [ "$_t_use" -ge 37500 ]; then
          [ "$_want_st" -lt 1 ] && _want_st=1
        fi

        if [ "$_want_st" -gt "$_ON_STAGE" ]; then
          _ON_STAGE="$_want_st"
          _ON_COOL_CNT=0
        elif [ "$_ON_STAGE" -gt 0 ]; then
          # 降温滞回 1.5°C 且持续 4 拍（8s）才回升一档
          _cool_ok=0
          case "$_ON_STAGE" in
            3) [ "$_t_use" -lt 38300 ] && _cool_ok=1 ;;
            2) [ "$_t_use" -lt 37300 ] && _cool_ok=1 ;;
            1) [ "$_t_use" -lt 36000 ] && _cool_ok=1 ;;
          esac
          if [ "$_cool_ok" -eq 1 ]; then
            _ON_COOL_CNT=$((_ON_COOL_CNT + 1))
            if [ "$_ON_COOL_CNT" -ge 4 ]; then
              _ON_STAGE=$((_ON_STAGE - 1))
              _ON_COOL_CNT=0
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
      # ---------- 熄屏模式 / 全极速模式 (turbo) ----------
      _ON_STAGE=0; _ON_COOL_CNT=0

      if [ "$_MODE" = "cool" ]; then
        # 仅亮屏防卡模式：熄屏交回原厂
        _tgt_act=0; _tgt_val=0; _stage=0; _phase="screen_off_stock"
      else
        # 智能双态熄屏 / 全极速模式：拉满 80W + 四传感器梯度压流（3级红线强压低档，绝不撤阀反飙）
        _want_st="$_OFF_STAGE"
        if [ "$_t_batt" -ge 45500 ] || [ "$_t_sub" -ge 48500 ] || [ "$_t_usb" -ge 58000 ] || [ "$_t_pmos" -ge 68000 ]; then
          [ "$_want_st" -lt 3 ] && _want_st=3
        elif [ "$_t_batt" -ge 44000 ] || [ "$_t_sub" -ge 47000 ] || [ "$_t_usb" -ge 55000 ] || [ "$_t_pmos" -ge 64000 ]; then
          [ "$_want_st" -lt 2 ] && _want_st=2
        elif [ "$_t_batt" -ge 42500 ] || [ "$_t_sub" -ge 45500 ] || [ "$_t_usb" -ge 52000 ] || [ "$_t_pmos" -ge 60000 ]; then
          [ "$_want_st" -lt 1 ] && _want_st=1
        fi

        if [ "$_want_st" -gt "$_OFF_STAGE" ]; then
          _OFF_STAGE="$_want_st"
          _OFF_COOL_CNT=0
        elif [ "$_OFF_STAGE" -gt 0 ]; then
          # 降温滞回 1.8°C 且持续 6 拍（12s）平滑回升
          _cool_ok=0
          case "$_OFF_STAGE" in
            3) [ "$_t_batt" -lt 43700 ] && [ "$_t_sub" -lt 46700 ] && [ "$_t_usb" -lt 55500 ] && [ "$_t_pmos" -lt 65000 ] && _cool_ok=1 ;;
            2) [ "$_t_batt" -lt 42200 ] && [ "$_t_sub" -lt 45200 ] && [ "$_t_usb" -lt 52500 ] && [ "$_t_pmos" -lt 61000 ] && _cool_ok=1 ;;
            1) [ "$_t_batt" -lt 40700 ] && [ "$_t_sub" -lt 43700 ] && [ "$_t_usb" -lt 49500 ] && [ "$_t_pmos" -lt 57000 ] && _cool_ok=1 ;;
          esac
          if [ "$_cool_ok" -eq 1 ]; then
            _OFF_COOL_CNT=$((_OFF_COOL_CNT + 1))
            if [ "$_OFF_COOL_CNT" -ge 6 ]; then
              _OFF_STAGE=$((_OFF_STAGE - 1))
              _OFF_COOL_CNT=0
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

    # 执行写入（仅状态/目标变化或被内核改写时才写）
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
  log_msg "daemon exited cleanly pid=$$ (USER_IBAT released)"
  exit 0
}

# ------------------------------------------------------------------------------
# 7. CLI 控制动作（严格串行 ctl.lock）
# ------------------------------------------------------------------------------
do_start_or_reload() {
  ensure_cfg
  ensure_debugfs || {
    printf 'ERR|未检测到 pmic-votable/USER_IBAT 节点\n'
    return 1
  }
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
    update_mod_desc "[原厂直通] 已安全释放 USER_IBAT，完全由系统原厂控充（0 常驻）"
    printf 'OK|已切换至原厂直通并释放 USER_IBAT\n'
    return 0
  fi

  if verify_owner_alive "$DAEMON_LOCK/owner" "charge_ctl.sh daemon"; then
    kill -HUP "$_VERIFIED_PID" 2>/dev/null
    _lbl="智能双态"
    [ "$_m" = "turbo" ] && _lbl="全极速满血"
    [ "$_m" = "cool" ] && _lbl="仅亮屏防卡"
    update_mod_desc "[运行中·${_lbl}] 亮屏稳压/全极速可选 | 四路硬件安全红线 | PID $_VERIFIED_PID"
    printf 'OK|配置已热更新（守护 PID=%s）\n' "$_VERIFIED_PID"
    return 0
  fi

  stop_daemon_verified
  start_daemon_bg
  _w=0
  while [ "$_w" -lt 10 ]; do
    if verify_owner_alive "$DAEMON_LOCK/owner" "charge_ctl.sh daemon"; then
      _lbl="智能双态"
      [ "$_m" = "turbo" ] && _lbl="全极速满血"
      [ "$_m" = "cool" ] && _lbl="仅亮屏防卡"
      update_mod_desc "[运行中·${_lbl}] 亮屏稳压/全极速可选 | 四路硬件安全红线 | PID $_VERIFIED_PID"
      printf 'OK|双态充电守护已启动（PID=%s）\n' "$_VERIFIED_PID"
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
  cfg_set mode stock
  stop_daemon_verified
  sanitize_cms_factory_mode
  vot_release
  write_state_snap "stock" "stock" 0 0 0 0 0 0 "none" 0
  log_msg "revert -> stock mode, USER_IBAT force_active=0"
  update_mod_desc "[已恢复原厂] 已停止守护并彻底释放 USER_IBAT（0 常驻）"
  printf 'OK|已安全恢复原厂充电控制\n'
}

# 格式化 0.1°C 或 m°C 为 xx.x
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

do_status_ui() {
  ensure_cfg
  ensure_tz_cache
  detect_conflicts
  _mode="$(cfg_get mode smart)"
  _dpid=0
  if verify_owner_alive "$DAEMON_LOCK/owner" "charge_ctl.sh daemon"; then
    _dpid="$_VERIFIED_PID"
  fi

  _online=0; rd_one /sys/class/power_supply/usb/online && _online="$_V"
  _fchg=0; rd_one /sys/class/cms_class/fastchg_is_ok && _fchg="$_V"
  _adap=0; rd_one /sys/class/cms_class/adapter_power && _adap="$_V"
  _soc=0; rd_one /sys/class/power_supply/battery/capacity && _soc="$_V"
  _bst="-"; rd_one /sys/class/power_supply/battery/status && _bst="$_V"

  _uv=0; rd_one /sys/class/power_supply/usb/voltage_now && is_int "$_V" && _uv="$_V"
  _ui=0; rd_one /sys/class/power_supply/usb/current_now && is_int "$_V" && _ui="$_V"
  _bv=0; rd_one /sys/class/power_supply/battery/voltage_now && is_int "$_V" && _bv="$_V"
  _bi=0; rd_one /sys/class/power_supply/battery/current_now && is_int "$_V" && _bi="$_V"
  _subi=0; rd_one /sys/class/power_supply/sm_bms_sub/current_now && is_int "$_V" && _subi="$_V"

  # 功率计算（0.1W 精度，防 32 位溢出先转 mV/mA）
  _umv=$((_uv / 1000))
  _uma=$((_ui / 1000))
  [ "$_uma" -lt 0 ] && _uma=$((- _uma))
  _in_mw=$((_umv * _uma / 1000))
  _in_w="$((_in_mw / 1000)).$(( (_in_mw % 1000) / 100 ))"

  _bmv=$((_bv / 1000))
  _bma=$((_bi / 1000))
  _bma_abs="$_bma"
  [ "$_bma_abs" -lt 0 ] && _bma_abs=$((- _bma_abs))
  _bat_mw=$((_bmv * _bma_abs / 1000))
  _bat_w="$((_bat_mw / 1000)).$(( (_bat_mw % 1000) / 100 ))"

  _tb=0; rd_one /sys/class/power_supply/battery/temp && is_int "$_V" && _tb=$((_V * 100))
  _tsub=0; rd_one /sys/class/power_supply/sm_bms_sub/temp && is_int "$_V" && _tsub=$((_V * 100))
  _tsh=0; [ -n "$TZ_SHELL_PATH" ] && rd_one "$TZ_SHELL_PATH" && is_int "$_V" && _tsh="$_V"
  _tusb=0
  if [ -n "$TZ_USB_PATH" ] && rd_one "$TZ_USB_PATH" && is_int "$_V"; then
    _tusb="$_V"
  elif rd_one /sys/class/power_supply/usb/temp && is_int "$_V"; then
    _tusb=$((_V * 100))
  fi
  _tpmos=0; rd_one /sys/class/cms_class/chg_pmos_temp && is_int "$_V" && _tpmos=$((_V * 100))

  _va="-"; rd_one "$VOT_ACT" && _va="$_V"
  _vv="-"; rd_one "$VOT_VAL" && _vv="$_V"
  _fcc="-"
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

  printf 'MODE=%s;;DPID=%s;;CONFLICT=%s;;ONLINE=%s;;FCHG=%s;;ADAP=%s;;SOC=%s;;BST=%s;;UMV=%s;;UMA=%s;;INW=%s;;BMV=%s;;BMA=%s;;BATW=%s;;SUBMA=%s;;TB=%s;;TSUB=%s;;TSH=%s;;TUSB=%s;;TPMOS=%s;;VA=%s;;VV=%s;;FCC=%s;;PHASE=%s;;SCR=%s;;ONS0=%s;;OFFS0=%s;;TR=%s;;TRROWS=%s;;END=ok\n' \
    "$_mode" "$_dpid" "${CONFLICTS:-none}" "$_online" "$_fchg" "$_adap" "$_soc" "$_bst" \
    "$_umv" "$_uma" "$_in_w" "$_bmv" "$_bma" "$_bat_w" "$((_subi / 1000))" \
    "$(fmt_mc "$_tb")" "$(fmt_mc "$_tsub")" "$(fmt_mc "$_tsh")" "$(fmt_mc "$_tusb")" "$(fmt_mc "$_tpmos")" \
    "$_va" "$_vv" "${_fcc:-0}" "$_phase" "$_scr" "$_on_s0" "$_off_s0" "$_opt_tr" "$_tr_rows"
}

do_status_human() {
  _raw="$(do_status_ui)"
  eval "$(printf '%s' "$_raw" | sed 's/;;/\n/g' | grep -E '^[A-Z0-9_]+=' | sed 's/=/="/;s/$/"/')"
  echo "=============================================="
  echo "  X Fold3 双态智能充电 (pd2303_charge v1.1.0)"
  echo "=============================================="
  echo "运行模式 : ${MODE:-smart} | 守护 PID: ${DPID:-0} | 冲突: ${CONFLICT:-none}"
  echo "充电阶段 : ${PHASE:-idle} | 屏幕态: $([ "${SCR:-0}" = "1" ] && echo 亮屏 || echo 熄屏) | 协议: $([ "${FCHG:-0}" = "1" ] && echo VFCP快充 || echo 普通) (${ADAP:-0}W)"
  echo "实时输入 : ${INW:-0.0}W (${UMV:-0}mV × ${UMA:-0}mA) | 电量: ${SOC:-0}% (${BST:--})"
  echo "电池端   : ${BATW:-0.0}W (${BMV:-0}mV, 总 ${BMA:-0}mA / 副芯 ${SUBMA:-0}mA)"
  echo "四路温度 : 主芯 ${TB:--}°C | 副芯 ${TSUB:--}°C | 外壳 ${TSH:--}°C | USB ${TUSB:--}°C | PMOS ${TPMOS:--}°C"
  echo "投票真值 : USER_IBAT(active=${VA:--}, scale=${VV:--}%) | DCHG_FCC=${FCC:--}mA"
  echo "曲线采样 : $([ "${TR:-1}" = "1" ] && echo 开启 || echo 关闭) (${TRROWS:-0} 条 -> /data/adb/pd2303_charge/charge_trace.csv)"
}

do_log_ui() {
  if [ -r "$LOG_FILE" ]; then
    _lines="$(tail -n 40 "$LOG_FILE" 2>/dev/null | tr '\n' '|' | sed 's/|/||/g')"
    printf 'LOG=%s;;END=ok\n' "$_lines"
  else
    printf 'LOG=暂无日志;;END=ok\n'
  fi
}

# 充电功率/温度曲线数据接口（专供 WebUI 离线绘图，支持 session=最近一场全程 / recent=最近60点约10分钟）
do_curve_ui() {
  _scope="$1"
  [ "$_scope" = "recent" ] || _scope="session"
  if [ ! -r "$TRACE_FILE" ]; then
    printf 'COUNT=0;;END=ok\n'
    return 0
  fi
  /system/bin/awk -F',' -v scope="$_scope" '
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
        if (row_inw[i] > peak_in) { peak_in = row_inw[i]; peak_idx = i }
        if (row_scr[i] == "0" && row_inw[i] > peak_off) peak_off = row_inw[i]
        if (row_batw[i] > peak_bat) peak_bat = row_batw[i]
        if (row_tsh[i] > max_tsh) max_tsh = row_tsh[i]
        if (row_tb[i] > max_tb) max_tb = row_tb[i]
        if (row_tsub[i] > max_tsub) max_tsub = row_tsub[i]
      }
      dur = (row_up[en] - row_up[st]) / 60.0
      # 均匀抽样至最多 120 点，强制保留起点、峰值点与终点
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
# 7.5 精准双电芯电池健康度、一致性体检与长期趋势快照 (v1.1.0)
# ------------------------------------------------------------------------------
read_health_metrics() {
  _H_DESIGN_TYP=5500
  _H_DESIGN_RATED=5400

  _H_SYS_SOH="$(getprop persist.vivo.ui_battery_capacity_value 2>/dev/null)"
  is_uint "$_H_SYS_SOH" || _H_SYS_SOH=0

  _H_LEARN_SOH=0
  rd_one /sys/class/cms_class/battery_health_learning_soh && is_uint "$_V" && _H_LEARN_SOH="$_V"
  [ "$_H_SYS_SOH" -eq 0 ] && _H_SYS_SOH="$_H_LEARN_SOH"

  _H_CYCLES=0
  if rd_one /sys/class/power_supply/battery/cycle_count && is_uint "$_V"; then
    _H_CYCLES="$_V"
  elif rd_one /sys/class/cms_class/battery_health_cyclecount && is_uint "$_V"; then
    _H_CYCLES="$_V"
  fi
  _H_BOARD_CYC=0
  rd_one /sys/class/cms_class/cycle_count_from_board && is_uint "$_V" && _H_BOARD_CYC="$_V"

  _H_VFLOAT=0
  if rd_one /sys/class/cms_class/vfloat_voltage && is_uint "$_V" && [ "$_V" -gt 3500 ]; then
    _H_VFLOAT="$_V"
  elif rd_one /sys/class/power_supply/battery/voltage_max && is_uint "$_V" && [ "$_V" -gt 3500000 ]; then
    _H_VFLOAT=$((_V / 1000))
  fi

  # 双电芯 BMS 实时满充容量（避坑：battery/charge_full_design=4391000 为 QRD 占位值，绝不采用；sm_bms_sub 单位为 mAh）
  _H_BMS_FCC=0
  if rd_one /sys/class/power_supply/battery/charge_full && is_uint "$_V" && [ "$_V" -gt 0 ]; then
    [ "$_V" -gt 100000 ] && _H_BMS_FCC=$((_V / 1000)) || _H_BMS_FCC="$_V"
  elif rd_one /sys/class/power_supply/battery/bat_fcc && is_uint "$_V"; then
    _H_BMS_FCC="$_V"
  fi

  _H_SUB_FCC=0
  if rd_one /sys/class/power_supply/sm_bms_sub/charge_full && is_uint "$_V" && [ "$_V" -gt 0 ]; then
    [ "$_V" -gt 100000 ] && _H_SUB_FCC=$((_V / 1000)) || _H_SUB_FCC="$_V"
  fi

  _H_MAIN_FCC=0
  if [ "$_H_BMS_FCC" -gt "$_H_SUB_FCC" ] && [ "$_H_SUB_FCC" -gt 0 ]; then
    _H_MAIN_FCC=$((_H_BMS_FCC - _H_SUB_FCC))
  fi

  # 内核库仑计深度放电实测反推容量 (fg_common_info)
  _H_FG_CAP=0; _H_FG_CAP_H=0; _H_FG_DSOC=0; _H_FG_PASS=0
  if [ -r /sys/class/power_supply/fg_common/fg_common_info ]; then
    _fg_raw=""
    IFS= read -r _fg_raw < /sys/class/power_supply/fg_common/fg_common_info 2>/dev/null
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

  # 计算百分比（0.1% 精度字符串）
  _H_FG_PCT_T="0.0"; _H_FG_PCT_R="0.0"; _H_BMS_PCT_T="0.0"
  if [ "$_H_FG_CAP" -gt 0 ]; then
    _t=$((_H_FG_CAP * 1000 / _H_DESIGN_TYP))
    _H_FG_PCT_T="$((_t / 10)).$((_t % 10))"
    _r=$((_H_FG_CAP * 1000 / _H_DESIGN_RATED))
    _H_FG_PCT_R="$((_r / 10)).$((_r % 10))"
  fi
  if [ "$_H_BMS_FCC" -gt 0 ]; then
    _b=$((_H_BMS_FCC * 1000 / _H_DESIGN_TYP))
    _H_BMS_PCT_T="$((_b / 10)).$((_b % 10))"
  fi

  # 双电芯实时压差 / 温差 / SOC 一致性体检
  _H_MV=0; _H_SV=0; _H_MI=0; _H_SI=0; _H_MT=0; _H_ST=0; _H_MSOC=0; _H_SSOC=0
  if rd_one /sys/class/cms_class/masterbq27426_voltage_now && is_uint "$_V" && [ "$_V" -gt 2000 ]; then
    _H_MV="$_V"
  elif rd_one /sys/class/power_supply/sm_bms_main/voltage_now && is_uint "$_V"; then
    _H_MV=$((_V / 1000))
  fi
  if rd_one /sys/class/cms_class/slavebq27426_voltage_now && is_uint "$_V" && [ "$_V" -gt 2000 ]; then
    _H_SV="$_V"
  elif rd_one /sys/class/power_supply/sm_bms_sub/voltage_now && is_uint "$_V"; then
    _H_SV=$((_V / 1000))
  fi
  if rd_one /sys/class/cms_class/masterbq27426_current_now && is_int "$_V"; then
    _H_MI="$_V"
  elif rd_one /sys/class/power_supply/sm_bms_main/current_now && is_int "$_V"; then
    _H_MI=$((_V / 1000))
  fi
  if rd_one /sys/class/cms_class/slavebq27426_current_now && is_int "$_V"; then
    _H_SI="$_V"
  elif rd_one /sys/class/power_supply/sm_bms_sub/current_now && is_int "$_V"; then
    _H_SI=$((_V / 1000))
  fi
  if rd_one /sys/class/cms_class/masterbq27426_temp && is_int "$_V"; then
    _H_MT="$_V"
  elif rd_one /sys/class/power_supply/battery/temp && is_int "$_V"; then
    _H_MT="$_V"
  fi
  if rd_one /sys/class/cms_class/slavebq27426_temp && is_int "$_V"; then
    _H_ST="$_V"
  elif rd_one /sys/class/power_supply/sm_bms_sub/temp && is_int "$_V"; then
    _H_ST="$_V"
  fi
  rd_one /sys/class/cms_class/master_batt_raw_soc && is_uint "$_V" && _H_MSOC="$_V"
  rd_one /sys/class/cms_class/slave_batt_raw_soc && is_uint "$_V" && _H_SSOC="$_V"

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
}

record_health_snap() {
  read_health_metrics
  [ "$_H_SYS_SOH" -eq 0 ] && [ "$_H_BMS_FCC" -eq 0 ] && return 0
  _today="$(date '+%Y-%m-%d' 2>/dev/null)"
  [ -n "$_today" ] || return 0
  _row="${_today}${TAB}${_H_CYCLES}${TAB}${_H_SYS_SOH}${TAB}${_H_FG_CAP}${TAB}${_H_BMS_FCC}${TAB}${_H_VFLOAT}"
  _tmp="$HEALTH_HIST.tmp.$$"
  if [ -r "$HEALTH_HIST" ]; then
    /system/bin/awk -F'\t' -v d="$_today" -v r="$_row" -v mx="$HEALTH_HIST_MAX" '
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
  if [ -r "$HEALTH_HIST" ]; then
    _hist_str="$(/system/bin/awk -F'\t' 'NF>=6{ s=(s==""?"":s ";") $1 "|" $2 "|" $3 "|" $4 "|" $5 "|" $6 } END{ print s }' "$HEALTH_HIST" 2>/dev/null)"
  fi
  printf 'SYS_SOH=%s;;LEARN_SOH=%s;;CYCLES=%s;;BOARD_CYC=%s;;VFLOAT=%s;;DESIGN_TYP=%s;;DESIGN_RATED=%s;;BMS_FCC=%s;;MAIN_FCC=%s;;SUB_FCC=%s;;BMS_PCT=%s;;FG_CAP=%s;;FG_CAP_H=%s;;FG_DSOC=%s;;FG_PASS=%s;;FG_PCT_T=%s;;FG_PCT_R=%s;;MV=%s;;SV=%s;;DV=%s;;MT=%s;;ST=%s;;DT=%s;;MSOC=%s;;SSOC=%s;;DSOC=%s;;MI=%s;;SI=%s;;CONSIST=%s;;HIST=%s;;END=ok\n' \
    "$_H_SYS_SOH" "$_H_LEARN_SOH" "$_H_CYCLES" "$_H_BOARD_CYC" "$_H_VFLOAT" \
    "$_H_DESIGN_TYP" "$_H_DESIGN_RATED" "$_H_BMS_FCC" "$_H_MAIN_FCC" "$_H_SUB_FCC" "$_H_BMS_PCT_T" \
    "$_H_FG_CAP" "$_H_FG_CAP_H" "$_H_FG_DSOC" "$_H_FG_PASS" "$_H_FG_PCT_T" "$_H_FG_PCT_R" \
    "$_H_MV" "$_H_SV" "$_H_DV" "$(fmt_mc $((_H_MT * 100)))" "$(fmt_mc $((_H_ST * 100)))" "$(fmt_mc $((_H_DT * 100)))" \
    "$_H_MSOC" "$_H_SSOC" "$_H_DSOC" "$_H_MI" "$_H_SI" "$_H_CONSIST" "$_hist_str"
}

# ------------------------------------------------------------------------------
# 7.6 单次充电历史归档、效率能量积分与智能总结引擎 (v1.1.0)
# ------------------------------------------------------------------------------
run_trace_sessions_awk() {
  _ts_mode="$1"
  [ -r "$TRACE_FILE" ] || return 0
  /system/bin/awk -F',' -v mode="$_ts_mode" '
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
      fchg_cnt = 0

      for (i = st; i <= en; i++) {
        if (i == st) {
          dt = (en > st ? row_up[st+1] - row_up[st] : 10)
        } else {
          dt = row_up[i] - row_up[i-1]
        }
        if (dt < 1) dt = 1
        if (dt > 30) dt = 30

        if (row_inw[i] > peak_in) { peak_in = row_inw[i]; peak_idx = i }
        if (row_scr[i] == "0" && row_inw[i] > peak_off) peak_off = row_inw[i]
        if (row_batw[i] > peak_bat) peak_bat = row_batw[i]
        if (row_tb[i] > max_tb) max_tb = row_tb[i]
        if (row_tsub[i] > max_tsub) max_tsub = row_tsub[i]
        if (row_tsh[i] > max_tsh) max_tsh = row_tsh[i]
        if (row_tusb[i] > max_tusb) max_tusb = row_tusb[i]
        if (row_tpmos[i] > max_tpmos) max_tpmos = row_tpmos[i]
        if (row_fchg[i] == "1") fchg_cnt++

        # 仅统计真实充电态 (bat_ma < 0 且 in_w > 1.0W) 的能量与效率积分
        if (row_bma[i] < 0 && row_inw[i] > 1.0) {
          in_wh += row_inw[i] * dt / 3600.0
          bat_wh += row_batw[i] * dt / 3600.0
          chg_mah += (-row_bma[i]) * dt / 3600.0
          sum_in_w += row_inw[i] * dt
          sum_bat_w += row_batw[i] * dt
          sum_t += dt
          if (row_scr[i] == "0") {
            off_in_wh += row_inw[i] * dt / 3600.0
            off_bat_wh += row_batw[i] * dt / 3600.0
          }
        }

        # 限流与阶段归因时长统计
        t_tot += dt
        ph = row_ph[i]
        if (ph == "screen_off_boost" || ph == "turbo_boost") {
          if ((row_soc[i] + 0) >= 85 && row_inw[i] < 18.0) {
            t_trickle += dt
          } else {
            t_boost += dt
          }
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
      p_slow = int(t_slow * 100 / t_tot + 0.5)
      p_trickle = int(t_trickle * 100 / t_tot + 0.5)

      # 生成限流归因标签（最多 4 个）
      tags = ""
      if (p_boost >= 10) tags = (tags == "" ? "" : tags ",") "熄屏满速 " p_boost "%"
      if (p_scron >= 10) tags = (tags == "" ? "" : tags ",") "亮屏控温 " p_scron "%"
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
          tags = (tags == "" ? "" : tags ",") "主芯温控 " p_therm "%"
      }
      if (p_trickle >= 15) tags = (tags == "" ? "" : tags ",") "高电涓流 " p_trickle "%"
      if (fchg_cnt == 0 && peak_in < 20.0) tags = (tags == "" ? "" : tags ",") "非VFCP协议"
      if (tags == "") tags = "平稳充电"

      # 充电表现评级与人话总结
      if (fchg_cnt == 0 && peak_in < 18.0) {
        grade = "常规慢充"
        reason = "全程未握上 VFCP 快充协议，功率受限于常规充电"
      } else if (p_scron >= 55 && eff_all < 84.0) {
        grade = "亮屏分流"
        reason = sprintf("亮屏使用占比 %d%%，屏幕与SoC分流拉低了入池效率，但外壳峰值守在 %.1f°C", p_scron, max_tsh)
      } else if (p_therm >= 35) {
        grade = "温控保守"
        reason = sprintf("温控降档占比 %d%%（主芯峰 %.1f°C / 副芯峰 %.1f°C），散热环境偏热", p_therm, max_tb, max_tsub)
      } else if (peak_in >= 45.0 && eff_all >= 88.0) {
        grade = "极速优秀"
        reason = sprintf("熄屏峰值冲至 %.1fW，电荷泵转换高效且温升平稳（外壳峰 %.1f°C）", (peak_off > 0 ? peak_off : peak_in), max_tsh)
      } else if (eff_all >= 85.0 || p_trickle >= 40) {
        grade = "均衡高效"
        reason = (p_trickle >= 40 ? sprintf("高电量涓流阶段占 %d%%，保护电芯寿命", p_trickle) : sprintf("平均功率 %.1fW，温升控制均衡（主芯 %+.1f°C）", avg_in, dt_b))
      } else {
        grade = "亮屏温和"
        reason = sprintf("以亮屏防卡稳温为主（外壳峰 %.1f°C），边充边用不降频", max_tsh)
      }

      summ = sprintf("本次 %d%%→%d%% 用时 %.1f 分钟，入池 %.0fmAh (%.2fWh)，综合效率 %.1f%%%s；%s。", \
        s_soc, e_soc, dur_m, chg_mah, bat_wh, eff_all, \
        (eff_off > 0 && p_scron >= 15 ? sprintf("（熄屏效率 %.1f%%）", eff_off) : ""), reason)

      # 压缩曲线点（最多 60 点，强制保留起点、峰值、终点）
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
      row_up[n]    = up
      row_time[n]  = $2
      row_soc[n]   = $3
      row_fchg[n]  = $5
      row_scr[n]   = $6
      row_ph[n]    = ph
      row_scale[n] = $9
      row_inw[n]   = $13 + 0
      row_bma[n]   = $15 + 0
      row_batw[n]  = $17 + 0
      row_tb[n]    = $18 + 0
      row_tsub[n]  = $19 + 0
      row_tsh[n]   = $20 + 0
      row_tusb[n]  = $21 + 0
      row_tpmos[n] = $22 + 0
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
    /system/bin/awk -F'\t' -v mx="$SESSIONS_MAX" '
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
  if [ ! -s "$SESSIONS_FILE" ] && [ -s "$TRACE_FILE" ]; then
    archive_sessions_from_trace all
  fi
  _online=0; rd_one /sys/class/power_supply/usb/online && _online="$_V"
  _live_item=""
  if [ "$_online" = "1" ] && [ -s "$TRACE_FILE" ]; then
    _lr="$(run_trace_sessions_awk latest)"
    if [ -n "$_lr" ]; then
      _live_item="$(printf '%s\n' "$_lr" | /system/bin/awk -F'\t' 'NF>=28{ printf "live|%s|%s|%s|%s|%s|%s|%s|%s|%s|1", $2, $3, $4, $5, $6, $14, $10, $9, $25 }')"
    fi
  fi
  _list=""
  _cnt=0
  if [ -n "$_live_item" ]; then
    _list="$_live_item"
    _cnt=1
  fi
  if [ -r "$SESSIONS_FILE" ]; then
    _hist_list="$(/system/bin/awk -F'\t' '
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
  _req_id="$1"
  if [ ! -s "$SESSIONS_FILE" ] && [ -s "$TRACE_FILE" ]; then
    archive_sessions_from_trace all
  fi
  if [ "$_req_id" = "live" ] || [ -z "$_req_id" ]; then
    _online=0; rd_one /sys/class/power_supply/usb/online && _online="$_V"
    if [ "$_req_id" = "live" ] || [ "$_online" = "1" ] || [ ! -s "$SESSIONS_FILE" ]; then
      run_trace_sessions_awk live
      return 0
    fi
  fi
  if [ -r "$SESSIONS_FILE" ]; then
    /system/bin/awk -F'\t' -v tid="$_req_id" '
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
# 8. 顶层命令分发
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
  curve_ui)
    do_curve_ui "$ARG1"
    ;;
  health_ui)
    do_health_ui
    ;;
  health_snap)
    record_health_snap
    printf 'OK|已记录电池健康度快照\n'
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
    printf 'Usage: %s {start|apply|stop|revert|set <k> <v>|status_ui|log_ui|daemon}\n' "$0"
    exit 1
    ;;
esac
