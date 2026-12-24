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
#  pd2303_smooth · bin/smooth_ctl.sh (v1.1.2)
#  vivo X Fold3 (PD2303 / SM8550 / Kernel 5.15) 专属运行时流畅、影像与游戏优化引擎（甜点封版）
#
#  核心设计原则：
#    1. 纯运行时节点调优：不改 system/vendor 分区，不碰只读 prop，重启完全还原
#    2. 默认 0 常驻守护：四档静态参数一次性写入即持久生效，0% 额外 CPU 开销
#    3. 12GB / 16GB RAM 自动适配：按本机物理内存自动匹配 swappiness 与缓存上限
#    4. WALT 双向防 -EINVAL 写入：自适应写序，彻底消除 vivo_rsc 瞬态切值引发的写失败
#    5. 可选【充电感知高温柔化】守护：零 fork 读温、双屏+AOD 感知，充电≥39°C/日常≥40°C/游戏≥43°C 自动柔化，附低频相机 HAL 掉组自愈
#    6. 跨软重启 100% 防堆叠：ctl.lock + daemon.lock + diag.lock 四重校验 (boot_id:pid:starttime:cmdline)
#    7. 防污染基线与精确还原：orig.conf 按 boot_id 增量备份 + tainted 标记 + touched.list
#    8. 冲突自动退让：检测 xfold3turbo / AppOpt / uperf / fas-rs 活进程即拒绝互殴，绝不触碰充电等其他模块
# ==============================================================================

PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"

# 入口第一时间保存顶层 CLI 参数（后续 proc_stat_info 等函数内部会使用 set --）
CMD="$1"
ARG1="$2"
ARG2="$3"

MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd)"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/pd2303_smooth"

STATEDIR="/data/adb/pd2303_smooth"
CFG="$STATEDIR/config.conf"
BAK="$STATEDIR/orig.conf"
TOUCHED="$STATEDIR/touched.list"
STATE="$STATEDIR/state.conf"
SOFT_FLAG="$STATEDIR/softened.flag"
LOG_FILE="$STATEDIR/run.log"
CTL_LOCK="$STATEDIR/ctl.lock"
DAEMON_LOCK="$STATEDIR/daemon.lock"
DIAG_LOCK="$STATEDIR/diag.lock"
LOG_MAX=262144
DIAG_MAX=524288

GAME_SCHED_LIBS="libunity.so, libUE4.so, libUnreal.so, libil2cpp.so, libGameCore.so, libfb.so"
STOCK_SCHED_LIBS="libunity.so, libfb.so"

mkdir -p "$STATEDIR" 2>/dev/null
chmod 700 "$STATEDIR" 2>/dev/null

# 启动期常量（仅初始化一次，热路径零 fork）
CR="$(printf '\r')"
TAB="$(printf '\t')"
_LOG_BYTES=0
if [ -f "$LOG_FILE" ]; then
  _LOG_BYTES="$(wc -c < "$LOG_FILE" 2>/dev/null)"
  _LOG_BYTES="${_LOG_BYTES##* }"
  case "$_LOG_BYTES" in ''|*[!0-9]*) _LOG_BYTES=0 ;; esac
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

# 读单行节点：/sys/* /dev/* 走零 fork 内建 read；/proc/sys/* 必须走缓冲读
# （Linux /proc/sys sysctl 仅响应 *ppos==0 的单次读，mksh 内建 read 逐字节读会截断为首字符！）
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

# 读原始整行（保留内部空格/Tab，用于 sched_upmigrate / sched_lib_name 等多值 sysctl 节点）
rd_raw() {
  _R=""
  [ -r "$1" ] || return 1
  case "$1" in
    /proc/sys/*)
      _R="$(cat "$1" 2>/dev/null)"
      _R="${_R%%
*}"
      _R="${_R%"$CR"}"
      ;;
    *)
      IFS= read -r _R < "$1" 2>/dev/null
      _R="${_R%"$CR"}"
      ;;
  esac
  [ -n "$_R" ]
}

# 零 fork 读取内核单调 uptime 秒
up_sec() {
  _UP=0
  IFS=". " read -r _UP _ < /proc/uptime 2>/dev/null
  is_uint "$_UP" || _UP=0
}

# 零 fork 字节估算 + 256KiB 自动轮转日志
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
# 2. 配置与状态管理（纯内建读写）
# ------------------------------------------------------------------------------
ensure_cfg() {
  if [ ! -f "$CFG" ]; then
    cat > "$CFG" <<'EOF'
mode=balanced
opt_memqos=1
opt_sched=1
opt_memio=1
opt_thermal_soft=0
opt_diag_log=0
EOF
    chmod 600 "$CFG" 2>/dev/null
    return 0
  fi
  for _kv in "mode=balanced" "opt_memqos=1" "opt_sched=1" "opt_memio=1" "opt_thermal_soft=0" "opt_diag_log=0"; do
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

# 零 fork 内建读取（供守护热路径直接读入 $_CFG_V，避免 subshell fork）
cfg_read_into() {
  _cri_key="$1"; _cri_def="$2"; _CFG_V=""
  if [ -r "$CFG" ]; then
    while IFS='=' read -r _cri_k _cri_v || [ -n "$_cri_k" ]; do
      if [ "$_cri_k" = "$_cri_key" ]; then
        _CFG_V="${_cri_v%"$CR"}"
        break
      fi
    done < "$CFG"
  fi
  [ -n "$_CFG_V" ] || _CFG_V="$_cri_def"
}

# 独立原子高温柔化标志文件（彻底隔离 state.conf 并发写竞态）
soft_get() {
  _SF_V="0"
  if [ -r "$SOFT_FLAG" ]; then
    IFS= read -r _SF_V < "$SOFT_FLAG" 2>/dev/null
    _SF_V="${_SF_V%"$CR"}"
  fi
  [ "$_SF_V" = "1" ] || _SF_V="0"
}

soft_set() {
  _sf_tmp="$SOFT_FLAG.tmp.$$"
  printf '%s\n' "$1" > "$_sf_tmp" 2>/dev/null && chmod 600 "$_sf_tmp" 2>/dev/null && mv -f "$_sf_tmp" "$SOFT_FLAG" 2>/dev/null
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

st_set() {
  _ss_k="$1"; _ss_v="$2"
  _ss_tmp="$STATE.tmp.$$"
  _ss_found=0
  : > "$_ss_tmp" 2>/dev/null || return 1
  if [ -r "$STATE" ]; then
    while IFS='=' read -r _ss_lk _ss_lv || [ -n "$_ss_lk" ]; do
      [ -z "$_ss_lk" ] && continue
      if [ "$_ss_lk" = "$_ss_k" ]; then
        printf '%s=%s\n' "$_ss_k" "$_ss_v" >> "$_ss_tmp"
        _ss_found=1
      else
        printf '%s=%s\n' "$_ss_lk" "${_ss_lv%"$CR"}" >> "$_ss_tmp"
      fi
    done < "$STATE"
  fi
  [ "$_ss_found" -eq 0 ] && printf '%s=%s\n' "$_ss_k" "$_ss_v" >> "$_ss_tmp"
  chmod 600 "$_ss_tmp" 2>/dev/null
  mv -f "$_ss_tmp" "$STATE" 2>/dev/null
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

  # 仅冷路径用 tr 读 cmdline（规避 mksh read 在 \0 截断的问题）
  _vo_cmd="$(tr '\0' ' ' < "/proc/$_vo_pid/cmdline" 2>/dev/null)"
  case "$_vo_cmd" in
    *"$_vo_tag"*) _VERIFIED_PID="$_vo_pid"; return 0 ;;
    *) return 1 ;;
  esac
}

acquire_lock_dir() {
  _al_ld="$1"
  _al_tag="$2"
  _al_wait="${3:-0}"
  _al_tries=0
  _al_waited=0
  while [ "$_al_tries" -lt 4 ]; do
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
      if [ "$_al_waited" -lt "$_al_wait" ]; then
        sleep 1
        _al_waited=$((_al_waited + 1))
        continue
      fi
      return 1
    fi

    _al_rec="${_al_ld}.recover"
    if ! mkdir "$_al_rec" 2>/dev/null; then
      sleep 1
      _al_tries=$((_al_tries + 1))
      continue
    fi
    if verify_owner_alive "$_al_ld/owner" "$_al_tag"; then
      rmdir "$_al_rec" 2>/dev/null
      if [ "$_al_waited" -lt "$_al_wait" ]; then
        sleep 1
        _al_waited=$((_al_waited + 1))
        continue
      fi
      return 1
    fi
    _al_stale="${_al_ld}.stale.$$"
    if mv "$_al_ld" "$_al_stale" 2>/dev/null; then
      rm -rf "$_al_stale" 2>/dev/null
      rmdir "$_al_rec" 2>/dev/null
      _al_tries=$((_al_tries + 1))
      continue
    fi
    rmdir "$_al_rec" 2>/dev/null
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
# 4. 硬件拓扑 / 12G-16G RAM 自适应探测 & 旧调度模块冲突检测
# ------------------------------------------------------------------------------
detect_topology() {
  _pols="$(ls -d /sys/devices/system/cpu/cpufreq/policy* 2>/dev/null | sort -t y -k 2 -n 2>/dev/null)"
  P_LIT="$(printf '%s\n' "$_pols" | head -n 1)"
  P_MID="$(printf '%s\n' "$_pols" | sed -n '2p')"
  P_BIG="$(printf '%s\n' "$_pols" | tail -n 1)"
  [ -z "$P_LIT" ] && P_LIT="/sys/devices/system/cpu/cpufreq/policy0"
  [ -z "$P_MID" ] && P_MID="/sys/devices/system/cpu/cpufreq/policy3"
  [ -z "$P_BIG" ] && P_BIG="/sys/devices/system/cpu/cpufreq/policy7"

  # 动态识别 /data 对应的底层块设备（如 dm-65）
  _ddev="$(mount 2>/dev/null | awk '$3=="/data"{print $1; exit}')"
  DATA_DEV="${_ddev##*/}"
  case "$DATA_DEV" in
    dm-*|sd*) ;;
    *) DATA_DEV="" ;;
  esac
}

# 自动识别 12GB / 16GB 内存版本（12G: MemTotal ~11.5M kB; 16G: ~15.4M kB）
detect_ram_tier() {
  RAM_KB=0
  if [ -r /proc/meminfo ]; then
    while IFS=" $TAB" read -r _rk _rv _ru; do
      if [ "$_rk" = "MemTotal:" ]; then
        is_uint "$_rv" && RAM_KB="$_rv"
        break
      fi
    done < /proc/meminfo
  fi
  if [ "$RAM_KB" -gt 13631488 ]; then
    RAM_TIER="16G"
    T_SWAP=60
    T_CACHED=36
  else
    RAM_TIER="12G"
    T_SWAP=80
    T_CACHED=24
  fi
}

# 检测竞品/旧调度模块是否仍在内存运行（轻量查询，绝不越权杀进程，绝不碰充电/网络模块）
detect_conflicts() {
  CONFLICTS=""
  _cf_add() {
    [ -n "$CONFLICTS" ] && CONFLICTS="${CONFLICTS},$1" || CONFLICTS="$1"
  }
  pgrep -f "xfold3turbo/bin/turbo.sh" >/dev/null 2>&1 && _cf_add "xfold3turbo"
  [ -n "$(pidof AppOpt 2>/dev/null)" ] && _cf_add "AppOpt"
  [ -n "$(pidof uperf 2>/dev/null)" ] && _cf_add "uperf"
  [ -n "$(pidof fas-rs 2>/dev/null)" ] && _cf_add "fas-rs"
}

# 探测并缓存温区路径（每冷开机只扫一次，大幅提速 WebUI 状态刷新）
TZ_CACHE="$STATEDIR/tz.cache"
ensure_tz_cache() {
  _tz_boot=""
  rd_one /proc/sys/kernel/random/boot_id && _tz_boot="$_V"
  if [ -r "$TZ_CACHE" ]; then
    _tz_h=""
    IFS= read -r _tz_h < "$TZ_CACHE" 2>/dev/null
    if [ "$_tz_h" = "BOOT=${_tz_boot}_v3" ]; then
      . "$TZ_CACHE" 2>/dev/null
      return 0
    fi
  fi
  _s_tmax=""; _s_shell=""; _s_skin=""; _cpus=""
  for _tz in /sys/class/thermal/thermal_zone*; do
    [ -r "$_tz/type" ] || continue
    rd_one "$_tz/type" || continue
    case "$_V" in
      tz_shell_tmax) _s_tmax="$_tz/temp" ;;
      tz_shell|shell_therm) [ -z "$_s_shell" ] && _s_shell="$_tz/temp" ;;
      skin-msm-therm|quiet_therm) [ -z "$_s_skin" ] && _s_skin="$_tz/temp" ;;
      cpu-*|cpuss-*) _cpus="${_cpus} $_tz/temp" ;;
    esac
  done
  TZ_SKIN_PATH="${_s_tmax:-${_s_shell:-$_s_skin}}"
  TZ_CPU_PATHS="${_cpus# }"
  {
    printf 'BOOT=%s_v3\n' "$_tz_boot"
    printf 'TZ_SKIN_PATH="%s"\n' "$TZ_SKIN_PATH"
    printf 'TZ_CPU_PATHS="%s"\n' "$TZ_CPU_PATHS"
  } > "$TZ_CACHE" 2>/dev/null
}

# ------------------------------------------------------------------------------
# 5. 防污染基线备份 (orig.conf) + touched.list 精确写入/还原 + WALT 双向安全写序
# ------------------------------------------------------------------------------
init_baseline_meta() {
  rd_one /proc/sys/kernel/random/boot_id || return 0
  _ib_boot="$_V"
  if [ -r "$BAK" ]; then
    IFS= read -r _ib_first < "$BAK" 2>/dev/null
    case "$_ib_first" in
      *"boot_id=$_ib_boot"*) return 0 ;;   # 同一次冷开机：追加模式，绝不重置！
    esac
    # boot_id 已变（真冷开机）：归档旧备份并清理跨重启残留状态
    mv -f "$BAK" "$BAK.prev" 2>/dev/null
    rm -f "$TOUCHED" 2>/dev/null
    soft_set 0
  fi

  # 检测环境纯净度（临时 Root 晚安装或旧模块残留则标 tainted=1）
  _ib_tainted=0
  _ib_reasons=""
  if [ -d "/dev/cpuset/AppOpt" ]; then
    _ib_tainted=1; _ib_reasons="${_ib_reasons}cpuset_AppOpt,"
  fi
  for _ib_m in xfold3turbo AppOpt uperf fas-rs; do
    if [ -d "/data/adb/modules/$_ib_m" ] && [ ! -f "/data/adb/modules/$_ib_m/disable" ]; then
      _ib_tainted=1; _ib_reasons="${_ib_reasons}mod_${_ib_m},"
    fi
  done
  if rd_one /proc/sys/vm/swappiness && [ "$_V" != "100" ]; then
    _ib_tainted=1; _ib_reasons="${_ib_reasons}swappiness_${_V},"
  fi
  if rd_one /sys/rsc/memqos/memqos_wait_time && [ "$_V" != "2000" ] && [ "$_V" != "2000 ms" ]; then
    _ib_tainted=1; _ib_reasons="${_ib_reasons}memqos_changed,"
  fi
  up_sec
  printf '# META boot_id=%s uptime=%s tainted=%s reasons=%s\n' \
    "$_ib_boot" "$_UP" "$_ib_tainted" "${_ib_reasons:-clean}" > "$BAK" 2>/dev/null
  chmod 600 "$BAK" 2>/dev/null
  log_msg "baseline init boot_id=$_ib_boot tainted=$_ib_tainted reasons=${_ib_reasons:-clean}"
}

bak_save_once() {
  _bs_p="$1"
  [ -r "$_bs_p" ] || return 0
  grep -q "^${_bs_p}=" "$BAK" 2>/dev/null && return 0
  rd_raw "$_bs_p" || return 0
  case "$_bs_p" in
    */memqos_wait_time) _R="${_R%% *}" ;;
  esac
  printf '%s=%s\n' "$_bs_p" "$_R" >> "$BAK" 2>/dev/null
}

mark_touched() {
  _mt_p="$1"
  grep -qxF "$_mt_p" "$TOUCHED" 2>/dev/null || printf '%s\n' "$_mt_p" >> "$TOUCHED" 2>/dev/null
}

wr_node() {
  _wn_p="$1"; _wn_v="$2"
  [ -e "$_wn_p" ] || return 1
  [ -w "$_wn_p" ] || return 1
  bak_save_once "$_wn_p"
  if printf '%s' "$_wn_v" > "$_wn_p" 2>/dev/null; then
    mark_touched "$_wn_p"
    return 0
  fi
  log_msg "WARN write failed: $_wn_p <- [$_wn_v]"
  return 1
}

# WALT 成对节点双向自适应写入：自动规避 up < down 导致的 -EINVAL（含 vivo_rsc 瞬态调低 up 的竞态）
# 用法: wr_walt_pair <up_node> <down_node> <target_up> <target_down> [track_flag=1]
wr_walt_pair() {
  _ww_up="$1"; _ww_dn="$2"; _ww_tup="$3"; _ww_tdn="$4"; _ww_trk="${5:-1}"
  [ -w "$_ww_up" ] && [ -w "$_ww_dn" ] || return 1
  if [ "$_ww_trk" = "1" ]; then
    bak_save_once "$_ww_up"
    bak_save_once "$_ww_dn"
  fi

  # 预判写序：比较当前 up 首值与目标 down 首值
  _ww_order="dn_first"
  if rd_raw "$_ww_up"; then
    _ww_cur1="${_R%%[$TAB ]*}"
    _ww_tdn1="${_ww_tdn%%[$TAB ]*}"
    if is_uint "$_ww_cur1" && is_uint "$_ww_tdn1" && [ "$_ww_cur1" -le "$_ww_tdn1" ]; then
      _ww_order="up_first"
    fi
  fi

  _ww_ok=0
  if [ "$_ww_order" = "up_first" ]; then
    if printf '%s' "$_ww_tup" > "$_ww_up" 2>/dev/null && printf '%s' "$_ww_tdn" > "$_ww_dn" 2>/dev/null; then
      _ww_ok=1
    elif printf '%s' "$_ww_tdn" > "$_ww_dn" 2>/dev/null && printf '%s' "$_ww_tup" > "$_ww_up" 2>/dev/null; then
      _ww_ok=1
    fi
  else
    if printf '%s' "$_ww_tdn" > "$_ww_dn" 2>/dev/null && printf '%s' "$_ww_tup" > "$_ww_up" 2>/dev/null; then
      _ww_ok=1
    elif printf '%s' "$_ww_tup" > "$_ww_up" 2>/dev/null && printf '%s' "$_ww_tdn" > "$_ww_dn" 2>/dev/null; then
      _ww_ok=1
    fi
  fi

  if [ "$_ww_ok" -eq 1 ]; then
    if [ "$_ww_trk" = "1" ]; then
      mark_touched "$_ww_up"
      mark_touched "$_ww_dn"
    fi
    return 0
  fi
  log_msg "WARN walt pair failed: $_ww_dn<-[$_ww_tdn] $_ww_up<-[$_ww_tup]"
  return 1
}

# PD2303 经本机实测验证的原厂安全兜底值表（仅在 orig.conf 缺失或 tainted=1 时使用）
pd2303_factory_default() {
  case "$1" in
    /sys/rsc/memqos/memqos_wait_time) printf '2000' ;;
    /dev/cpuctl/*/cpu.uclamp.min) printf '0' ;;
    /dev/cpuctl/*/cpu.uclamp.max) printf 'max' ;;
    /dev/cpuctl/*/cpu.uclamp.latency_sensitive) printf '0' ;;
    /dev/cpuctl/*/cpu.shares) printf '1024' ;;
    /proc/sys/walt/sched_upmigrate) printf '95 95' ;;
    /proc/sys/walt/sched_downmigrate) printf '85 85' ;;
    /proc/sys/walt/sched_group_upmigrate) printf '100' ;;
    /proc/sys/walt/sched_group_downmigrate) printf '85' ;;
    /proc/sys/walt/sched_lib_name) printf '%s' "$STOCK_SCHED_LIBS" ;;
    /proc/sys/walt/sched_lib_mask_force) printf '248' ;;
    /sys/class/kgsl/kgsl-3d0/idle_timer) printf '80' ;;
    /sys/devices/system/cpu/cpufreq/policy*/walt/hispeed_load) printf '90' ;;
    /sys/devices/system/cpu/cpufreq/policy*/walt/down_rate_limit_us) printf '0' ;;
    /proc/sys/vm/swappiness) printf '100' ;;
    /proc/sys/vm/page-cluster) printf '0' ;;
    /proc/sys/vm/vfs_cache_pressure) printf '100' ;;
    /proc/sys/vm/watermark_scale_factor) printf '48' ;;
    /sys/block/*/queue/read_ahead_kb) printf '256' ;;
    *) printf '' ;;
  esac
}

bak_is_clean() {
  [ -r "$BAK" ] || return 1
  rd_one /proc/sys/kernel/random/boot_id || return 1
  _bc_boot="$_V"
  IFS= read -r _bc_head < "$BAK" 2>/dev/null
  case "$_bc_head" in
    *"boot_id=$_bc_boot"*"tainted=0"*) return 0 ;;
    *) return 1 ;;
  esac
}

bak_lookup() {
  _bl_p="$1"
  [ -r "$BAK" ] || return 1
  while IFS= read -r _bl_line || [ -n "$_bl_line" ]; do
    case "$_bl_line" in
      "${_bl_p}="*)
        printf '%s' "${_bl_line#*=}"
        return 0
        ;;
    esac
  done < "$BAK"
  return 1
}

# 恢复游戏专属节点（切离 game 档或关闭调度项时调用；统一归位到安全原厂基线，防止 vperf 瞬态 2000ms 污染）
restore_game_nodes() {
  if grep -qxF "/proc/sys/walt/sched_lib_name" "$TOUCHED" 2>/dev/null || [ "$1" = "force" ]; then
    [ -w /proc/sys/walt/sched_lib_name ] && printf '%s' "$STOCK_SCHED_LIBS" > /proc/sys/walt/sched_lib_name 2>/dev/null
    [ -w /proc/sys/walt/sched_lib_mask_force ] && printf '248' > /proc/sys/walt/sched_lib_mask_force 2>/dev/null
  fi
  if grep -qxF "/sys/class/kgsl/kgsl-3d0/idle_timer" "$TOUCHED" 2>/dev/null || [ "$1" = "force" ]; then
    [ -w /sys/class/kgsl/kgsl-3d0/idle_timer ] && printf '80' > /sys/class/kgsl/kgsl-3d0/idle_timer 2>/dev/null
  fi
}

# ------------------------------------------------------------------------------
# 6. 核心调优动作（一次性静态写入 + 外科手术级进程归组与还原）
# ------------------------------------------------------------------------------
do_regroup_inner() {
  _rg_ok=0
  _rg_mode="$(cfg_get mode balanced)"

  # 1) 如有 AppOpt 残留 cpuset，先安全迁出其内进程
  if [ -d "/dev/cpuset/AppOpt" ]; then
    for _rg_f in /dev/cpuset/AppOpt/cgroup.procs /dev/cpuset/AppOpt/*/cgroup.procs; do
      [ -r "$_rg_f" ] || continue
      while read -r _rg_pid || [ -n "$_rg_pid" ]; do
        is_uint "$_rg_pid" || continue
        [ -d "/proc/$_rg_pid" ] || continue
        _rg_cl="$(tr '\0' ' ' < "/proc/$_rg_pid/cmdline" 2>/dev/null)"
        _rg_dst="/dev/cpuset/foreground/cgroup.procs"
        case "$_rg_cl" in
          *surfaceflinger*|*system_server*|*com.android.systemui*|*com.bbk.launcher2*)
            _rg_dst="/dev/cpuset/top-app/cgroup.procs" ;;
          *cameraserver*|*camera.provider*)
            _rg_dst="/dev/cpuset/camera-daemon/cgroup.procs" ;;
        esac
        printf '%s' "$_rg_pid" > "$_rg_dst" 2>/dev/null && _rg_ok=$((_rg_ok + 1))
      done < "$_rg_f"
    done
  fi

  # 2) SurfaceFlinger -> cpu:/top-app（本机 cpuset/foreground 原生已含全 8 核 0-7，不强抢系统锁定的 cpuset）
  for _rg_sf in $(pidof surfaceflinger 2>/dev/null); do
    is_uint "$_rg_sf" || continue
    printf '%s' "$_rg_sf" > /dev/cpuctl/top-app/cgroup.procs 2>/dev/null && _rg_ok=$((_rg_ok + 1))
  done

  # 3) 相机核心 HAL -> cpu:/camera-daemon + blkio:/fg
  for _rg_nm in cameraserver vendor.qti.camera.provider-service_64 vivocameraserver; do
    for _rg_cp in $(pidof "$_rg_nm" 2>/dev/null); do
      is_uint "$_rg_cp" || continue
      printf '%s' "$_rg_cp" > /dev/cpuctl/camera-daemon/cgroup.procs 2>/dev/null && _rg_ok=$((_rg_ok + 1))
      printf '%s' "$_rg_cp" > /dev/blkio/fg/cgroup.procs 2>/dev/null && _rg_ok=$((_rg_ok + 1))
    done
  done

  # 4) 媒体录像写盘链路：mediaserver 与 media.hwcodec -> blkio:/fg（零功耗代价）；
  #    media.hwcodec 仅在 camera 档临时归入 cpu:/camera-daemon，日常/游戏归回 cpu:/ 防看视频/投屏常驻耗电
  for _rg_ms in $(pidof mediaserver 2>/dev/null); do
    is_uint "$_rg_ms" || continue
    printf '%s' "$_rg_ms" > /dev/blkio/fg/cgroup.procs 2>/dev/null && _rg_ok=$((_rg_ok + 1))
  done
  for _rg_hw in $(pidof media.hwcodec 2>/dev/null); do
    is_uint "$_rg_hw" || continue
    printf '%s' "$_rg_hw" > /dev/blkio/fg/cgroup.procs 2>/dev/null && _rg_ok=$((_rg_ok + 1))
    if [ "$_rg_mode" = "camera" ]; then
      printf '%s' "$_rg_hw" > /dev/cpuctl/camera-daemon/cgroup.procs 2>/dev/null && _rg_ok=$((_rg_ok + 1))
    else
      printf '%s' "$_rg_hw" > /dev/cpuctl/cgroup.procs 2>/dev/null
    fi
  done

  # 5) 若旧 AppOpt 把 core_ctl/min_cpus 锁成了 0444，恢复可写与安全下限
  for _rg_c in 0 3 7; do
    _rg_mc="/sys/devices/system/cpu/cpu${_rg_c}/core_ctl/min_cpus"
    if [ -e "$_rg_mc" ] && [ ! -w "$_rg_mc" ]; then
      chmod 644 "$_rg_mc" 2>/dev/null
      case "$_rg_c" in
        0) printf '3' > "$_rg_mc" 2>/dev/null ;;
        3) printf '2' > "$_rg_mc" 2>/dev/null
           printf '500' > /sys/devices/system/cpu/cpu3/core_ctl/offline_delay_ms 2>/dev/null ;;
        7) printf '1' > "$_rg_mc" 2>/dev/null ;;
      esac
      log_msg "restored locked core_ctl cpu$_rg_c"
    fi
  done

  st_set LAST_REGROUP_CNT "$_rg_ok"
  return 0
}

# 一键还原时同步将定点迁移过的进程干净回迁至原厂 cgroup
do_regroup_revert() {
  for _rr_sf in $(pidof surfaceflinger 2>/dev/null); do
    is_uint "$_rr_sf" || continue
    printf '%s' "$_rr_sf" > /dev/cpuctl/foreground/cgroup.procs 2>/dev/null
    printf '%s' "$_rr_sf" > /dev/cpuset/foreground/cgroup.procs 2>/dev/null
  done
  for _rr_nm in cameraserver vendor.qti.camera.provider-service_64 vivocameraserver; do
    for _rr_p in $(pidof "$_rr_nm" 2>/dev/null); do
      is_uint "$_rr_p" || continue
      printf '%s' "$_rr_p" > /dev/cpuctl/foreground/cgroup.procs 2>/dev/null
      printf '%s' "$_rr_p" > /dev/blkio/normal/cgroup.procs 2>/dev/null
    done
  done
  for _rr_p in $(pidof mediaserver 2>/dev/null); do
    is_uint "$_rr_p" || continue
    printf '%s' "$_rr_p" > /dev/blkio/normal/cgroup.procs 2>/dev/null
  done
  for _rr_hw in $(pidof media.hwcodec 2>/dev/null); do
    is_uint "$_rr_hw" || continue
    printf '%s' "$_rr_hw" > /dev/cpuctl/cgroup.procs 2>/dev/null
    printf '%s' "$_rr_hw" > /dev/blkio/normal/cgroup.procs 2>/dev/null
  done
}

apply_profile_nodes() {
  _ap_mode="$(cfg_get mode balanced)"
  _ap_memqos="$(cfg_get opt_memqos 1)"
  _ap_sched="$(cfg_get opt_sched 1)"
  _ap_memio="$(cfg_get opt_memio 1)"
  _ap_cnt=0

  detect_topology
  detect_ram_tier
  init_baseline_meta

  if [ "$_ap_mode" = "stock" ]; then
    do_revert_inner
    return 0
  fi

  # 按档位设定目标值（balanced / camera / game）
  case "$_ap_mode" in
    game)
      _t_ta_min=25; _t_cd_min=22; _t_cs_min=28; _t_bg_max=12; _t_sbg_max=15
      _t_w_down="58 68"; _t_w_up="70 78"; _t_g_down=65; _t_g_up=80
      _t_hl_l=78; _t_dr_l=8000; _t_hl_mb=70; _t_dr_mb=20000
      ;;
    camera)
      _t_ta_min=15; _t_cd_min=25; _t_cs_min=30; _t_bg_max=15; _t_sbg_max=20
      _t_w_down="65 75"; _t_w_up="76 85"; _t_g_down=72; _t_g_up=88
      _t_hl_l=82; _t_dr_l=5000; _t_hl_mb=75; _t_dr_mb=12000
      ;;
    *)
      _ap_mode="balanced"
      _t_ta_min=12; _t_cd_min=22; _t_cs_min=28; _t_bg_max=18; _t_sbg_max=22
      _t_w_down="68 78"; _t_w_up="80 88"; _t_g_down=75; _t_g_up=90
      _t_hl_l=85; _t_dr_l=5000; _t_hl_mb=80; _t_dr_mb=10000
      ;;
  esac

  # A. mem_qos 防 2 秒冻屏
  if [ "$_ap_memqos" = "1" ]; then
    wr_node /sys/rsc/memqos/memqos_wait_time 100 && _ap_cnt=$((_ap_cnt + 1))
  else
    wr_node /sys/rsc/memqos/memqos_wait_time 2000 >/dev/null 2>&1
  fi

  # B. 外科手术级 uclamp + WALT（双向自适应写序，绝无 -EINVAL）
  if [ "$_ap_sched" = "1" ]; then
    wr_node /dev/cpuctl/top-app/cpu.uclamp.min "$_t_ta_min" && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 1 && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/camera-daemon/cpu.uclamp.min "$_t_cd_min" && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/camera-daemon/cpu.uclamp.latency_sensitive 1 && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/camera-daemon/cpu.shares 4096 && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/camera-snap/cpu.uclamp.min "$_t_cs_min" && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/camera-snap/cpu.uclamp.latency_sensitive 1 && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/camera-snap/cpu.shares 4096 && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/background/cpu.uclamp.max "$_t_bg_max" && _ap_cnt=$((_ap_cnt + 1))
    wr_node /dev/cpuctl/system-background/cpu.uclamp.max "$_t_sbg_max" && _ap_cnt=$((_ap_cnt + 1))

    wr_walt_pair /proc/sys/walt/sched_upmigrate /proc/sys/walt/sched_downmigrate "$_t_w_up" "$_t_w_down" 1 && _ap_cnt=$((_ap_cnt + 2))
    wr_walt_pair /proc/sys/walt/sched_group_upmigrate /proc/sys/walt/sched_group_downmigrate "$_t_g_up" "$_t_g_down" 1 && _ap_cnt=$((_ap_cnt + 2))

    wr_node "$P_LIT/walt/hispeed_load" "$_t_hl_l" && _ap_cnt=$((_ap_cnt + 1))
    wr_node "$P_LIT/walt/down_rate_limit_us" "$_t_dr_l" && _ap_cnt=$((_ap_cnt + 1))
    wr_node "$P_MID/walt/hispeed_load" "$_t_hl_mb" && _ap_cnt=$((_ap_cnt + 1))
    wr_node "$P_MID/walt/down_rate_limit_us" "$_t_dr_mb" && _ap_cnt=$((_ap_cnt + 1))
    wr_node "$P_BIG/walt/hispeed_load" "$_t_hl_mb" && _ap_cnt=$((_ap_cnt + 1))
    wr_node "$P_BIG/walt/down_rate_limit_us" "$_t_dr_mb" && _ap_cnt=$((_ap_cnt + 1))

    # 游戏专属：WALT 引擎识别扩展 + Adreno GPU 减抖动保活；非游戏档自动干净归位
    if [ "$_ap_mode" = "game" ]; then
      wr_node /proc/sys/walt/sched_lib_name "$GAME_SCHED_LIBS" && _ap_cnt=$((_ap_cnt + 1))
      wr_node /proc/sys/walt/sched_lib_mask_force 248 && _ap_cnt=$((_ap_cnt + 1))
      wr_node /sys/class/kgsl/kgsl-3d0/idle_timer 120 && _ap_cnt=$((_ap_cnt + 1))
    else
      restore_game_nodes
    fi

    do_regroup_inner
  else
    wr_walt_pair /proc/sys/walt/sched_upmigrate /proc/sys/walt/sched_downmigrate "95 95" "85 85" 1 >/dev/null 2>&1
    wr_walt_pair /proc/sys/walt/sched_group_upmigrate /proc/sys/walt/sched_group_downmigrate 100 85 1 >/dev/null 2>&1
    wr_node /dev/cpuctl/top-app/cpu.uclamp.min 0 >/dev/null 2>&1
    wr_node /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 0 >/dev/null 2>&1
    wr_node /dev/cpuctl/camera-daemon/cpu.uclamp.min 0 >/dev/null 2>&1
    wr_node /dev/cpuctl/camera-daemon/cpu.uclamp.latency_sensitive 0 >/dev/null 2>&1
    wr_node /dev/cpuctl/camera-daemon/cpu.shares 1024 >/dev/null 2>&1
    wr_node /dev/cpuctl/camera-snap/cpu.uclamp.min 0 >/dev/null 2>&1
    wr_node /dev/cpuctl/camera-snap/cpu.uclamp.latency_sensitive 0 >/dev/null 2>&1
    wr_node /dev/cpuctl/camera-snap/cpu.shares 1024 >/dev/null 2>&1
    wr_node /dev/cpuctl/background/cpu.uclamp.max max >/dev/null 2>&1
    wr_node /dev/cpuctl/system-background/cpu.uclamp.max max >/dev/null 2>&1
    for _ap_p in "$P_LIT" "$P_MID" "$P_BIG"; do
      wr_node "$_ap_p/walt/hispeed_load" 90 >/dev/null 2>&1
      wr_node "$_ap_p/walt/down_rate_limit_us" 0 >/dev/null 2>&1
    done
    restore_game_nodes
    do_regroup_revert
  fi

  # C. 内存缓存上限与 IO 安全项（12G/16G 自动适配，保持原厂安全水位 48）
  if [ "$_ap_memio" = "1" ]; then
    wr_node /proc/sys/vm/swappiness "$T_SWAP" && _ap_cnt=$((_ap_cnt + 1))
    wr_node /proc/sys/vm/page-cluster 0 && _ap_cnt=$((_ap_cnt + 1))
    wr_node /proc/sys/vm/vfs_cache_pressure 100 && _ap_cnt=$((_ap_cnt + 1))
    wr_node /proc/sys/vm/watermark_scale_factor 48 && _ap_cnt=$((_ap_cnt + 1))
    wr_node /sys/block/sda/queue/read_ahead_kb 128 && _ap_cnt=$((_ap_cnt + 1))
    [ -n "$DATA_DEV" ] && wr_node "/sys/block/$DATA_DEV/queue/read_ahead_kb" 128 && _ap_cnt=$((_ap_cnt + 1))
    device_config put activity_manager max_cached_processes "$T_CACHED" >/dev/null 2>&1 && mark_touched "device_config:max_cached_processes"
  else
    wr_node /proc/sys/vm/swappiness 100 >/dev/null 2>&1
    wr_node /proc/sys/vm/watermark_scale_factor 48 >/dev/null 2>&1
    wr_node /sys/block/sda/queue/read_ahead_kb 256 >/dev/null 2>&1
    [ -n "$DATA_DEV" ] && wr_node "/sys/block/$DATA_DEV/queue/read_ahead_kb" 256 >/dev/null 2>&1
    device_config delete activity_manager max_cached_processes >/dev/null 2>&1
  fi

  st_set ACTIVE 1
  soft_set 0
  st_set CONFLICT ""
  st_set APPLIED_CNT "$_ap_cnt"
  st_set LAST_APPLY "$(date '+%m-%d %H:%M:%S' 2>/dev/null)"
  log_msg "apply ok mode=$_ap_mode ram=$RAM_TIER count=$_ap_cnt memqos=$_ap_memqos sched=$_ap_sched memio=$_ap_memio"

  refresh_mod_desc
  return 0
}

refresh_mod_desc() {
  detect_ram_tier
  _rm_mode="$(cfg_get mode balanced)"
  [ "$_rm_mode" = "stock" ] && return 0
  _rm_mq="$(cfg_get opt_memqos 1)"
  _rm_sc="$(cfg_get opt_sched 1)"
  _rm_mi="$(cfg_get opt_memio 1)"
  _rm_lbl="均衡顺滑"
  [ "$_rm_mode" = "camera" ] && _rm_lbl="影像高响应"
  [ "$_rm_mode" = "game" ] && _rm_lbl="游戏性能"
  _rm_dtxt="0常驻"
  _rm_ts="$(cfg_get opt_thermal_soft 0)"
  _rm_dg="$(cfg_get opt_diag_log 0)"
  if [ "$_rm_ts" = "1" ] && [ "$_rm_dg" = "1" ]; then
    _rm_dtxt="高温柔化+诊断采集"
  elif [ "$_rm_ts" = "1" ]; then
    _rm_dtxt="高温柔化守护"
  elif [ "$_rm_dg" = "1" ]; then
    _rm_dtxt="1天诊断采集中"
  fi
  update_mod_desc "[运行中·${_rm_lbl}·${RAM_TIER}·${_rm_dtxt}] mem_qos=${_rm_mq}(100ms) | 调度=${_rm_sc} | 缓存IO=${_rm_mi} | 点「打开」进入WebUI"
}

# 精确还原（使用自适应 WALT 写序 + 清理游戏节点，绝无 -EINVAL）
do_revert_inner() {
  _rv_n=0
  _rv_use_bak=0
  bak_is_clean && _rv_use_bak=1

  if [ -r "$TOUCHED" ]; then
    # 第一轮：成对安全还原 WALT 迁移阈值
    if grep -qxF "/proc/sys/walt/sched_upmigrate" "$TOUCHED" 2>/dev/null || grep -qxF "/proc/sys/walt/sched_downmigrate" "$TOUCHED" 2>/dev/null; then
      _rv_u=""; _rv_d=""
      [ "$_rv_use_bak" -eq 1 ] && _rv_u="$(bak_lookup /proc/sys/walt/sched_upmigrate)" && _rv_d="$(bak_lookup /proc/sys/walt/sched_downmigrate)"
      [ -z "$_rv_u" ] && _rv_u="95 95"
      [ -z "$_rv_d" ] && _rv_d="85 85"
      wr_walt_pair /proc/sys/walt/sched_upmigrate /proc/sys/walt/sched_downmigrate "$_rv_u" "$_rv_d" 0 && _rv_n=$((_rv_n + 2))
    fi
    if grep -qxF "/proc/sys/walt/sched_group_upmigrate" "$TOUCHED" 2>/dev/null || grep -qxF "/proc/sys/walt/sched_group_downmigrate" "$TOUCHED" 2>/dev/null; then
      _rv_gu=""; _rv_gd=""
      [ "$_rv_use_bak" -eq 1 ] && _rv_gu="$(bak_lookup /proc/sys/walt/sched_group_upmigrate)" && _rv_gd="$(bak_lookup /proc/sys/walt/sched_group_downmigrate)"
      [ -z "$_rv_gu" ] && _rv_gu="100"
      [ -z "$_rv_gd" ] && _rv_gd="85"
      wr_walt_pair /proc/sys/walt/sched_group_upmigrate /proc/sys/walt/sched_group_downmigrate "$_rv_gu" "$_rv_gd" 0 && _rv_n=$((_rv_n + 2))
    fi

    # 第二轮：恢复其余所有被触碰过的节点
    while IFS= read -r _rv_p || [ -n "$_rv_p" ]; do
      _rv_p="${_rv_p%"$CR"}"
      [ -z "$_rv_p" ] && continue
      case "$_rv_p" in
        /proc/sys/walt/sched_upmigrate|/proc/sys/walt/sched_downmigrate|/proc/sys/walt/sched_group_upmigrate|/proc/sys/walt/sched_group_downmigrate)
          continue ;;
        "device_config:max_cached_processes")
          device_config delete activity_manager max_cached_processes >/dev/null 2>&1 && _rv_n=$((_rv_n + 1))
          continue ;;
      esac
      _rv_val=""
      [ "$_rv_use_bak" -eq 1 ] && _rv_val="$(bak_lookup "$_rv_p")"
      [ -z "$_rv_val" ] && _rv_val="$(pd2303_factory_default "$_rv_p")"
      if [ -n "$_rv_val" ] && [ -w "$_rv_p" ]; then
        printf '%s' "$_rv_val" > "$_rv_p" 2>/dev/null && _rv_n=$((_rv_n + 1))
      fi
    done < "$TOUCHED"
  fi

  do_regroup_revert
  [ -f "$TOUCHED" ] && : > "$TOUCHED" 2>/dev/null

  st_set ACTIVE 0
  soft_set 0
  log_msg "revert ok restored=$_rv_n clean_bak=$_rv_use_bak"
  _rv_dtxt="0 常驻进程"
  verify_owner_alive "$DIAG_LOCK/owner" "smooth_ctl.sh diag_daemon" && _rv_dtxt="诊断采集中"
  update_mod_desc "[原厂观察] 已安全还原 ${_rv_n} 项节点与核心进程分组（${_rv_dtxt}）| 点「打开」随时重新启用"
  return 0
}

# ------------------------------------------------------------------------------
# 7. 可选【充电感知高温自动柔化】零 fork 守护（默认关闭；10s 亮屏 / 30s 息屏）
#    - 充电态：≥39.0°C 柔化 / <36.0°C 恢复（与 pd2303_charge 亮屏控温无缝接力）
#    - 离电日常/影像：≥40.0°C 柔化 / <37.0°C 恢复
#    - 离电游戏档：≥43.0°C 柔化 / <39.0°C 恢复
#    - 附带低频（60s）相机 HAL 掉组静默自愈，零新增守护进程
# ------------------------------------------------------------------------------
stop_daemon_verified() {
  if verify_owner_alive "$DAEMON_LOCK/owner" "smooth_ctl.sh daemon"; then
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
    log_msg "stopped thermal daemon pid=$_sd_pid"
    rm -rf "$DAEMON_LOCK" 2>/dev/null
  fi
}

start_daemon_if_enabled() {
  _sde_en="$(cfg_get opt_thermal_soft 0)"
  _sde_mode="$(cfg_get mode balanced)"
  if [ "$_sde_en" != "1" ] || [ "$_sde_mode" = "stock" ]; then
    stop_daemon_verified
    return 0
  fi
  stop_daemon_verified
  if command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh "$MODDIR/bin/smooth_ctl.sh" daemon </dev/null >/dev/null 2>&1 &
  else
    /system/bin/sh "$MODDIR/bin/smooth_ctl.sh" daemon </dev/null >/dev/null 2>&1 &
  fi
}

run_thermal_daemon() {
  if ! acquire_lock_dir "$DAEMON_LOCK" "smooth_ctl.sh daemon"; then
    exit 0
  fi

  _D_STOP=0
  _D_SPID=""
  _d_on_exit() {
    _D_STOP=1
    [ -n "$_D_SPID" ] && kill "$_D_SPID" 2>/dev/null
  }
  trap '_d_on_exit' TERM INT HUP
  trap '' PIPE

  # 启动冷路径：预缓存真实外壳温区（优先 tz_shell_tmax）与背光阈值，热路径零目录遍历
  ensure_tz_cache
  _TZ_SKIN="$TZ_SKIN_PATH"
  _TZ_BATT="/sys/class/cms_class/main_batt_temp"
  _BATT_SCALE=100
  if [ ! -r "$_TZ_BATT" ]; then
    _TZ_BATT="/sys/class/power_supply/battery/temp"
    _BATT_SCALE=100
  fi

  _AOD_THRESH=160
  if rd_one /sys/class/backlight/panel1-backlight/max_brightness && is_uint "$_V" && [ "$_V" -gt 1000 ]; then
    _AOD_THRESH=$((_V * 4 / 100))
    [ "$_AOD_THRESH" -lt 120 ] && _AOD_THRESH=120
  fi
  _AOD_NEXT_CHK=0
  _AOD_CACHED_ON=0

  _D_SOFT=0
  _D_HI_CNT=0
  _D_LO_CNT=0
  _D_TICK=0

  log_msg "thermal softener daemon started pid=$$ skin=${_TZ_SKIN:-none} aod_thresh=$_AOD_THRESH"

  while [ "$_D_STOP" -eq 0 ]; do
    # 1) 零 fork 双屏 + 节流 AOD 亮息屏判定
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

    _awake=0
    if [ "$_on0" -eq 0 ] && [ "$_on1" -eq 0 ]; then
      _AOD_CACHED_ON=0; _awake=0
    elif [ "$_b0" -gt "$_AOD_THRESH" ] || [ "$_b1" -gt "$_AOD_THRESH" ]; then
      _AOD_CACHED_ON=1; _awake=1
    else
      if [ "$SECONDS" -ge "$_AOD_NEXT_CHK" ]; then
        _AOD_NEXT_CHK=$((SECONDS + 30))
        _ss="$(getprop debug.tracing.screen_state 2>/dev/null)"
        [ "$_ss" = "2" ] && _AOD_CACHED_ON=1 || _AOD_CACHED_ON=0
      fi
      _awake="$_AOD_CACHED_ON"
    fi

    if [ "$_awake" -eq 1 ]; then
      _D_TICK=$((_D_TICK + 1))

      _skin_mc=0
      if [ -n "$_TZ_SKIN" ] && rd_one "$_TZ_SKIN" && is_uint "$_V"; then
        _skin_mc="$_V"
      fi
      _batt_mc=0
      if [ -r "$_TZ_BATT" ] && rd_one "$_TZ_BATT" && is_uint "$_V"; then
        _batt_mc=$((_V * _BATT_SCALE))
      fi
      _d_chg=0
      if rd_one /sys/class/power_supply/battery/status; then
        case "$_V" in Charging|Full|Finishing) _d_chg=1 ;; esac
      fi
      cfg_read_into mode balanced; _dm="$_CFG_V"

      # 场景双温分档阈值（独立比较外壳与电池，避免电池冰凉时外壳微热误柔化）
      # 充电态: 外壳≥40.5°C 或 电池≥39.0°C (退出 <37.0°C 且 <36.5°C)
      # 离电游戏: 外壳≥44.0°C 或 电池≥41.5°C (退出 <40.0°C 且 <38.5°C)
      # 离电日常/影像: 外壳≥42.0°C 或 电池≥40.0°C (退出 <38.0°C 且 <37.5°C)
      if [ "$_d_chg" -eq 1 ]; then
        _th_s_hi=40500; _th_b_hi=39000; _th_s_lo=37000; _th_b_lo=36500
      elif [ "$_dm" = "game" ]; then
        _th_s_hi=44000; _th_b_hi=41500; _th_s_lo=40000; _th_b_lo=38500
      else
        _th_s_hi=42000; _th_b_hi=40000; _th_s_lo=38000; _th_b_lo=37500
      fi

      if [ "$_D_SOFT" -eq 0 ]; then
        if [ "$_skin_mc" -ge "$_th_s_hi" ] || [ "$_batt_mc" -ge "$_th_b_hi" ]; then
          _D_HI_CNT=$((_D_HI_CNT + 1))
        else
          _D_HI_CNT=0
        fi
        if [ "$_D_HI_CNT" -ge 3 ]; then
          _D_HI_CNT=0; _D_LO_CNT=0
          cfg_read_into opt_sched 1
          if [ "$_CFG_V" = "1" ] && [ "$_dm" != "stock" ]; then
            _D_SOFT=1
            # 柔和减负：释放前台算力地板与 WALT 迁移阈值；保留 memqos=100ms、后台封顶与核心归组
            printf '0' > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null
            printf '0' > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null
            wr_walt_pair /proc/sys/walt/sched_upmigrate /proc/sys/walt/sched_downmigrate "95 95" "85 85" 0 >/dev/null 2>&1
            wr_walt_pair /proc/sys/walt/sched_group_upmigrate /proc/sys/walt/sched_group_downmigrate 100 85 0 >/dev/null 2>&1
            [ "$_dm" = "game" ] && printf '80' > /sys/class/kgsl/kgsl-3d0/idle_timer 2>/dev/null
            if [ "$_dm" = "camera" ]; then
              for _dhw in $(pidof media.hwcodec 2>/dev/null); do
                is_uint "$_dhw" && printf '%s' "$_dhw" > /dev/cpuctl/cgroup.procs 2>/dev/null
              done
            fi
            soft_set 1
            log_msg "thermal soften ENTER mode=$_dm chg=$_d_chg th=${_th_s_hi}/${_th_b_hi}mC skin=${_skin_mc}mC batt=${_batt_mc}mC"
          fi
        fi
      else
        if [ "$_skin_mc" -lt "$_th_s_lo" ] && [ "$_batt_mc" -lt "$_th_b_lo" ]; then
          _D_LO_CNT=$((_D_LO_CNT + 1))
        else
          _D_LO_CNT=0
        fi
        if [ "$_D_LO_CNT" -ge 2 ]; then
          _D_SOFT=0; _D_LO_CNT=0; _D_HI_CNT=0
          cfg_read_into opt_sched 1
          if [ "$_CFG_V" = "1" ] && [ "$_dm" != "stock" ]; then
            case "$_dm" in
              game)
                printf '25' > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null
                printf '1' > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null
                wr_walt_pair /proc/sys/walt/sched_upmigrate /proc/sys/walt/sched_downmigrate "70 78" "58 68" 0 >/dev/null 2>&1
                wr_walt_pair /proc/sys/walt/sched_group_upmigrate /proc/sys/walt/sched_group_downmigrate 80 65 0 >/dev/null 2>&1
                printf '120' > /sys/class/kgsl/kgsl-3d0/idle_timer 2>/dev/null
                ;;
              camera)
                printf '15' > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null
                printf '1' > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null
                wr_walt_pair /proc/sys/walt/sched_upmigrate /proc/sys/walt/sched_downmigrate "76 85" "65 75" 0 >/dev/null 2>&1
                wr_walt_pair /proc/sys/walt/sched_group_upmigrate /proc/sys/walt/sched_group_downmigrate 88 72 0 >/dev/null 2>&1
                for _dhw in $(pidof media.hwcodec 2>/dev/null); do
                  is_uint "$_dhw" && printf '%s' "$_dhw" > /dev/cpuctl/camera-daemon/cgroup.procs 2>/dev/null
                done
                ;;
              *)
                printf '12' > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null
                printf '1' > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null
                wr_walt_pair /proc/sys/walt/sched_upmigrate /proc/sys/walt/sched_downmigrate "80 88" "68 78" 0 >/dev/null 2>&1
                wr_walt_pair /proc/sys/walt/sched_group_upmigrate /proc/sys/walt/sched_group_downmigrate 90 75 0 >/dev/null 2>&1
                ;;
            esac
          fi
          soft_set 0
          log_msg "thermal soften EXIT mode=$_dm chg=$_d_chg th=${_th_s_lo}/${_th_b_lo}mC skin=${_skin_mc}mC batt=${_batt_mc}mC"
        fi
      fi

      # 低频（每 60s 亮屏）静默检测全部相机核心服务及录像 IO 链路是否重启掉组并自动归位
      if [ $((_D_TICK % 6)) -eq 0 ]; then
        cfg_read_into opt_sched 1
        if [ "$_CFG_V" = "1" ] && [ "$_dm" != "stock" ]; then
          for _cnm in vendor.qti.camera.provider-service_64 cameraserver vivocameraserver; do
            for _cp_heal in $(pidof "$_cnm" 2>/dev/null); do
              if is_uint "$_cp_heal" && [ -r "/proc/$_cp_heal/cgroup" ]; then
                if ! grep -q "cpu:/camera-daemon" "/proc/$_cp_heal/cgroup" 2>/dev/null; then
                  printf '%s' "$_cp_heal" > /dev/cpuctl/camera-daemon/cgroup.procs 2>/dev/null
                  printf '%s' "$_cp_heal" > /dev/blkio/fg/cgroup.procs 2>/dev/null
                  log_msg "auto-regroup $_cnm pid=$_cp_heal"
                fi
              fi
            done
          done
          for _hw_heal in $(pidof media.hwcodec 2>/dev/null); do
            if is_uint "$_hw_heal" && [ -r "/proc/$_hw_heal/cgroup" ]; then
              if ! grep -q "blkio:/fg" "/proc/$_hw_heal/cgroup" 2>/dev/null; then
                printf '%s' "$_hw_heal" > /dev/blkio/fg/cgroup.procs 2>/dev/null
              fi
              if [ "$_dm" = "camera" ] && [ "$_D_SOFT" -eq 0 ]; then
                grep -q "cpu:/camera-daemon" "/proc/$_hw_heal/cgroup" 2>/dev/null || printf '%s' "$_hw_heal" > /dev/cpuctl/camera-daemon/cgroup.procs 2>/dev/null
              fi
            fi
          done
        fi
      fi

      _iv=10
    else
      _iv=30
    fi

    [ "$_D_STOP" -ne 0 ] && break
    sleep "$_iv" &
    _D_SPID=$!
    wait "$_D_SPID" 2>/dev/null
    _D_SPID=""
  done

  release_lock_dir "$DAEMON_LOCK"
  log_msg "thermal softener daemon exited pid=$$"
  exit 0
}

# ------------------------------------------------------------------------------
# 7B. 可选【1 天轻量诊断采集】守护（默认关闭；息屏不采集不唤醒；严格 512KB 上限）
# ------------------------------------------------------------------------------
stop_diag_verified() {
  if verify_owner_alive "$DIAG_LOCK/owner" "smooth_ctl.sh diag_daemon"; then
    _dg_pid="$_VERIFIED_PID"
    _dg_old_start="$_PSTART"
    kill -TERM "$_dg_pid" 2>/dev/null
    _dg_w=0
    while [ "$_dg_w" -lt 4 ]; do
      if ! kill -0 "$_dg_pid" 2>/dev/null; then break; fi
      if ! proc_stat_info "$_dg_pid" || [ "$_PSTART" != "$_dg_old_start" ]; then break; fi
      sleep 1
      _dg_w=$((_dg_w + 1))
    done
    if kill -0 "$_dg_pid" 2>/dev/null && proc_stat_info "$_dg_pid" && [ "$_PSTART" = "$_dg_old_start" ]; then
      kill -9 "$_dg_pid" 2>/dev/null
    fi
    log_msg "stopped diag collector pid=$_dg_pid"
    rm -rf "$DIAG_LOCK" 2>/dev/null
  fi
}

start_diag_if_enabled() {
  if [ "$(cfg_get opt_diag_log 0)" != "1" ]; then
    stop_diag_verified
    return 0
  fi
  if verify_owner_alive "$DIAG_LOCK/owner" "smooth_ctl.sh diag_daemon"; then
    return 0
  fi
  if command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh "$MODDIR/bin/smooth_ctl.sh" diag_daemon </dev/null >/dev/null 2>&1 &
  else
    /system/bin/sh "$MODDIR/bin/smooth_ctl.sh" diag_daemon </dev/null >/dev/null 2>&1 &
  fi
}

run_diag_daemon() {
  if ! acquire_lock_dir "$DIAG_LOCK" "smooth_ctl.sh diag_daemon"; then
    exit 0
  fi

  _DG_STOP=0
  _DG_SPID=""
  _dg_on_exit() {
    _DG_STOP=1
    [ -n "$_DG_SPID" ] && kill "$_DG_SPID" 2>/dev/null
  }
  trap '_dg_on_exit' TERM INT HUP
  trap '' PIPE

  detect_topology
  ensure_tz_cache

  # 启动冷路径：预缓存温控 pause-cpu* 节点（每分钟不再扫描目录）
  _PAUSE_CDS=""
  for _pcd in /sys/class/thermal/cooling_device*; do
    [ -r "$_pcd/type" ] || continue
    rd_one "$_pcd/type" || continue
    case "$_V" in
      pause-cpu*) _PAUSE_CDS="${_PAUSE_CDS} $_pcd/cur_state" ;;
    esac
  done
  _PAUSE_CDS="${_PAUSE_CDS# }"

  _DG_BATT="/sys/class/cms_class/main_batt_temp"
  [ -r "$_DG_BATT" ] || _DG_BATT="/sys/class/power_supply/battery/temp"

  _DG_AOD_TH=160
  if rd_one /sys/class/backlight/panel1-backlight/max_brightness && is_uint "$_V" && [ "$_V" -gt 1000 ]; then
    _DG_AOD_TH=$((_V * 4 / 100))
    [ "$_DG_AOD_TH" -lt 120 ] && _DG_AOD_TH=120
  fi
  _DG_AOD_NEXT=0
  _DG_AOD_ON=0

  _prev_as=""
  _prev_m3=""
  _prev_m7=""
  _prev_pkg=""
  _prev_tf=0
  _prev_jf=0
  _tick=0

  log_msg "diag collector started pid=$$"

  while [ "$_DG_STOP" -eq 0 ]; do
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

    _awake=0
    if [ "$_on0" -eq 0 ] && [ "$_on1" -eq 0 ]; then
      _DG_AOD_ON=0; _awake=0
    elif [ "$_b0" -gt "$_DG_AOD_TH" ] || [ "$_b1" -gt "$_DG_AOD_TH" ]; then
      _DG_AOD_ON=1; _awake=1
    else
      if [ "$SECONDS" -ge "$_DG_AOD_NEXT" ]; then
        _DG_AOD_NEXT=$((SECONDS + 30))
        _ss="$(getprop debug.tracing.screen_state 2>/dev/null)"
        [ "$_ss" = "2" ] && _DG_AOD_ON=1 || _DG_AOD_ON=0
      fi
      _awake="$_DG_AOD_ON"
    fi

    if [ "$_awake" -eq 1 ]; then
      _tick=$((_tick + 1))
      _csv="$STATEDIR/diag-$(date '+%Y%m%d' 2>/dev/null).csv"
      if [ ! -s "$_csv" ]; then
        printf 'time,batt_c,shell_c,cpu_c,chg,p0_max,p3_max,p7_max,cpucap,paused_cnt,load1,psi_cpu,psi_mem,psi_io,mem_av_mb,zram_mb,d_allocstall,d_mq3ms,d_mq7ms,top_app,d_frames,d_janky,p95,p99\n' > "$_csv" 2>/dev/null
      fi

      _tb="-"; rd_one "$_DG_BATT" && is_uint "$_V" && _tb="$((_V/10)).$((_V%10))"
      _ts="-"; [ -n "$TZ_SKIN_PATH" ] && rd_one "$TZ_SKIN_PATH" && is_uint "$_V" && _ts="$((_V/1000)).$((_V%1000/100))"
      _mc=0
      for _tp in $TZ_CPU_PATHS; do
        rd_one "$_tp" && is_uint "$_V" && [ "$_V" -gt "$_mc" ] && _mc="$_V"
      done
      [ "$_mc" -gt 0 ] && _tc="$((_mc/1000)).$((_mc%1000/100))" || _tc="-"
      _chg=0
      if rd_one /sys/class/power_supply/battery/status; then
        case "$_V" in Charging|Full|Finishing) _chg=1 ;; esac
      fi

      _m0=0; rd_one "$P_LIT/scaling_max_freq" && is_uint "$_V" && _m0=$((_V/1000))
      _m3=0; rd_one "$P_MID/scaling_max_freq" && is_uint "$_V" && _m3=$((_V/1000))
      _m7=0; rd_one "$P_BIG/scaling_max_freq" && is_uint "$_V" && _m7=$((_V/1000))
      _cap="-"; rd_one /sys/rsc/cpucap_notif && _cap="$_V"
      _pcnt=0
      for _pf in $_PAUSE_CDS; do
        rd_one "$_pf" && [ "$_V" = "1" ] && _pcnt=$((_pcnt + 1))
      done

      _ld="-"; IFS=' ' read -r _ld _ < /proc/loadavg 2>/dev/null
      _pc="$(awk '/^some/{for(i=1;i<=NF;i++) if($i~/^avg10=/){sub("avg10=","",$i);print $i;exit}}' /proc/pressure/cpu 2>/dev/null)"
      _pm="$(awk '/^some/{for(i=1;i<=NF;i++) if($i~/^avg10=/){sub("avg10=","",$i);print $i;exit}}' /proc/pressure/memory 2>/dev/null)"
      _pi="$(awk '/^some/{for(i=1;i<=NF;i++) if($i~/^avg10=/){sub("avg10=","",$i);print $i;exit}}' /proc/pressure/io 2>/dev/null)"
      _ma="$(awk '/^MemAvailable:/{printf "%d",$2/1024}' /proc/meminfo 2>/dev/null)"
      _zr="$(awk '{printf "%d",$3/1048576}' /sys/block/zram0/mm_stat 2>/dev/null)"

      _as="$(awk '/^allocstall_(normal|movable) /{s+=$2} END{print s+0}' /proc/vmstat 2>/dev/null)"
      _d_as=0
      if is_uint "$_as" && is_uint "$_prev_as" && [ "$_as" -ge "$_prev_as" ]; then
        _d_as=$((_as - _prev_as))
      fi
      is_uint "$_as" && _prev_as="$_as"

      _m3c=""; _m7c=""
      if [ -r /sys/rsc/mbd/slowpath_readable ]; then
        _sp_pair="$(awk '/^highqos_allocstall_ge_3ms:/{m3=$2} /^highqos_allocstall_ge_7ms:/{m7=$2} END{printf "%s %s", m3, m7}' /sys/rsc/mbd/slowpath_readable 2>/dev/null)"
        _m3c="${_sp_pair%% *}"
        _m7c="${_sp_pair#* }"
      fi
      _d_m3=0; _d_m7=0
      if is_uint "$_m3c" && is_uint "$_prev_m3" && [ "$_m3c" -ge "$_prev_m3" ]; then _d_m3=$((_m3c - _prev_m3)); fi
      if is_uint "$_m7c" && is_uint "$_prev_m7" && [ "$_m7c" -ge "$_prev_m7" ]; then _d_m7=$((_m7c - _prev_m7)); fi
      is_uint "$_m3c" && _prev_m3="$_m3c"
      is_uint "$_m7c" && _prev_m7="$_m7c"

      _pkg="-"; _dtf="-"; _djf="-"; _p95="-"; _p99="-"
      if [ "$_tick" -eq 1 ] || [ $((_tick % 3)) -eq 0 ]; then
        _pkg="$(dumpsys activity activities 2>/dev/null | grep -m1 -E 'topResumedActivity|mResumedActivity' | sed -n 's/.*[ {]\([a-zA-Z0-9_.]*\)\/.*/\1/p')"
        case "$_pkg" in ''|*[!a-zA-Z0-9_.]*) _pkg="-" ;; esac
        if [ "$_pkg" != "-" ]; then
          _gi="$(dumpsys gfxinfo "$_pkg" 2>/dev/null | head -n 25)"
          _tf="$(printf '%s\n' "$_gi" | sed -n 's/^Total frames rendered: *\([0-9]*\).*/\1/p' | head -n 1)"
          _jf="$(printf '%s\n' "$_gi" | sed -n 's/^Janky frames: *\([0-9]*\).*/\1/p' | head -n 1)"
          _p95="$(printf '%s\n' "$_gi" | sed -n 's/^95th percentile: *\([0-9]*\).*/\1/p' | head -n 1)"
          _p99="$(printf '%s\n' "$_gi" | sed -n 's/^99th percentile: *\([0-9]*\).*/\1/p' | head -n 1)"
          if is_uint "$_tf" && is_uint "$_jf"; then
            if [ "$_pkg" = "$_prev_pkg" ] && [ "$_tf" -ge "$_prev_tf" ]; then
              _dtf=$((_tf - _prev_tf))
              _djf=$((_jf - _prev_jf))
              [ "$_djf" -lt 0 ] && _djf=0
            else
              _dtf=0; _djf=0
            fi
            _prev_pkg="$_pkg"; _prev_tf="$_tf"; _prev_jf="$_jf"
          fi
        fi
      fi

      printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$(date '+%H:%M:%S' 2>/dev/null)" "$_tb" "$_ts" "$_tc" "$_chg" \
        "$_m0" "$_m3" "$_m7" "$_cap" "$_pcnt" "$_ld" \
        "${_pc:--}" "${_pm:--}" "${_pi:--}" "${_ma:--}" "${_zr:--}" \
        "$_d_as" "$_d_m3" "$_d_m7" "$_pkg" "${_dtf:--}" "${_djf:--}" "${_p95:--}" "${_p99:--}" >> "$_csv" 2>/dev/null

      if [ $((_tick % 30)) -eq 0 ]; then
        _csz="$(wc -c < "$_csv" 2>/dev/null)"
        _csz="${_csz##* }"
        if is_uint "$_csz" && [ "$_csz" -gt "$DIAG_MAX" ]; then
          { head -n 1 "$_csv"; tail -n 1500 "$_csv"; } > "$_csv.tmp" 2>/dev/null && mv -f "$_csv.tmp" "$_csv" 2>/dev/null
        fi
      fi
    fi

    [ "$_DG_STOP" -ne 0 ] && break
    sleep 60 &
    _DG_SPID=$!
    wait "$_DG_SPID" 2>/dev/null
    _DG_SPID=""
  done

  release_lock_dir "$DIAG_LOCK"
  log_msg "diag collector exited pid=$$"
  exit 0
}

# ------------------------------------------------------------------------------
# 8. 手动维护工具（fstrim / 核心包 4 重门禁 dexopt / 诊断 CSV 导出与清理）
# ------------------------------------------------------------------------------
cmd_compact() {
  _c_av0="$(awk '/^MemAvailable:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
  _c_ca0="$(awk '/^Cached:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
  _c_zr0="$(awk '{printf "%d", $3/1048576}' /sys/block/zram0/mm_stat 2>/dev/null)"
  is_uint "$_c_av0" || _c_av0=0
  is_uint "$_c_ca0" || _c_ca0=0
  is_uint "$_c_zr0" || _c_zr0=0

  # 仅触发内核物理页碎片规整（绝不 drop_caches 清热代码页，也绝不 am kill-all 杀后台）
  [ -w /proc/sys/vm/compact_memory ] && printf '1' > /proc/sys/vm/compact_memory 2>/dev/null

  _c_av1="$(awk '/^MemAvailable:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
  _c_ca1="$(awk '/^Cached:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
  _c_zr1="$(awk '{printf "%d", $3/1048576}' /sys/block/zram0/mm_stat 2>/dev/null)"
  is_uint "$_c_av1" || _c_av1=0
  is_uint "$_c_ca1" || _c_ca1=0
  is_uint "$_c_zr1" || _c_zr1=0

  _c_diff=$((_c_av1 - _c_av0))
  if [ "$_c_diff" -ge 0 ]; then
    _c_dstr="+${_c_diff}MB"
  else
    _c_dstr="${_c_diff}MB"
  fi

  log_msg "compact ok avail=${_c_av0}->${_c_av1}MB (${_c_dstr}) cached=${_c_ca0}->${_c_ca1}MB zram=${_c_zr0}->${_c_zr1}MB"
  printf 'OK|内存碎片整理完成 (可用: %s→%s MB, %s)\n' "$_c_av0" "$_c_av1" "$_c_dstr"
  return 0
}

cmd_fstrim() {
  detect_topology
  _ft_before="-"
  [ -n "$DATA_DEV" ] && [ -r "/sys/fs/f2fs/$DATA_DEV/pending_discard" ] && rd_one "/sys/fs/f2fs/$DATA_DEV/pending_discard" && _ft_before="$_V"
  sync 2>/dev/null
  _ft_ok=0
  if command -v busybox >/dev/null 2>&1 && busybox fstrim /data >/dev/null 2>&1; then
    _ft_ok=1
  elif command -v fstrim >/dev/null 2>&1 && fstrim /data >/dev/null 2>&1; then
    _ft_ok=1
  elif command -v sm >/dev/null 2>&1 && sm fstrim >/dev/null 2>&1; then
    _ft_ok=1
  fi
  _ft_after="-"
  [ -n "$DATA_DEV" ] && [ -r "/sys/fs/f2fs/$DATA_DEV/pending_discard" ] && rd_one "/sys/fs/f2fs/$DATA_DEV/pending_discard" && _ft_after="$_V"
  if [ "$_ft_ok" -eq 1 ]; then
    log_msg "fstrim /data ok pending_discard=${_ft_before}->${_ft_after}"
    printf 'OK|fstrim 已触发 (待回收块: %s -> %s，F2FS 异步队列将在息屏自动消化)\n' "$_ft_before" "$_ft_after"
  else
    log_msg "fstrim failed"
    printf 'ERR|系统未提供可用的 fstrim 命令\n'
    return 1
  fi
}

cmd_dexopt() {
  _dx_avail_kb="$(df -P -k /data 2>/dev/null | tail -n 1 | awk '{print $4}')"
  is_uint "$_dx_avail_kb" || _dx_avail_kb=0
  if [ "$_dx_avail_kb" -lt 6291456 ]; then
    log_msg "dexopt blocked: /data free ${_dx_avail_kb}KB < 6GB"
    printf 'ERR|空间不足（/data 剩余小于 6GB），已拦截编译\n'
    return 1
  fi
  ensure_tz_cache
  _dx_maxc=0
  for _tp in $TZ_CPU_PATHS; do
    rd_one "$_tp" && is_uint "$_V" && [ "$_V" -gt "$_dx_maxc" ] && _dx_maxc="$_V"
  done
  if [ "$_dx_maxc" -ge 65000 ]; then
    log_msg "dexopt blocked: cpu temp ${_dx_maxc}mC >= 65C"
    printf 'ERR|当前 CPU 温度较高(%s.%s°C ≥ 65°C)，请冷却后再试\n' "$((_dx_maxc/1000))" "$((_dx_maxc%1000/100))"
    return 1
  fi

  _dx_done=""
  for _dx_pkg in com.android.systemui com.bbk.launcher2 com.android.camera; do
    if cmd package compile -m speed-profile -f "$_dx_pkg" >/dev/null 2>&1; then
      _dx_done="${_dx_done}${_dx_pkg##*.},"
    fi
  done
  log_msg "dexopt speed-profile ok pkgs=${_dx_done:-none}"
  printf 'OK|核心包 speed-profile 编译完成 (%s)\n' "${_dx_done%,}"
}

cmd_diag_export() {
  _ex_dir="/sdcard/Download/pd2303_smooth_diag"
  mkdir -p "$_ex_dir" 2>/dev/null || { printf 'ERR|无法创建导出目录 %s\n' "$_ex_dir"; return 1; }
  _ex_cnt=0
  for _ef in "$STATEDIR"/diag-*.csv "$LOG_FILE"; do
    [ -f "$_ef" ] || continue
    if cp -f "$_ef" "$_ex_dir/" 2>/dev/null; then
      _ex_cnt=$((_ex_cnt + 1))
    fi
  done
  if [ "$_ex_cnt" -eq 0 ]; then
    printf 'ERR|暂无可导出的诊断 CSV 或运行日志\n'
    return 1
  fi
  log_msg "exported $_ex_cnt files to $_ex_dir"
  printf 'OK|已导出 %s 个文件到 Download/pd2303_smooth_diag\n' "$_ex_cnt"
}

cmd_diag_clear() {
  _cl_cnt=0
  for _cf in "$STATEDIR"/diag-*.csv "$STATEDIR"/diag-*.csv.tmp; do
    [ -f "$_cf" ] || continue
    rm -f "$_cf" 2>/dev/null && _cl_cnt=$((_cl_cnt + 1))
  done
  log_msg "cleared $_cl_cnt diag csv files"
  printf 'OK|已清空 %s 个历史诊断 CSV\n' "$_cl_cnt"
}

# ------------------------------------------------------------------------------
# 9. 状态采集 & 本机瓶颈自检（WebUI 单行 status_ui / health_ui / log_ui）
# ------------------------------------------------------------------------------
collect_metrics() {
  detect_topology
  detect_ram_tier
  detect_conflicts

  M_MODE="$(cfg_get mode balanced)"
  M_OPT_MQ="$(cfg_get opt_memqos 1)"
  M_OPT_SC="$(cfg_get opt_sched 1)"
  M_OPT_MI="$(cfg_get opt_memio 1)"
  M_OPT_TS="$(cfg_get opt_thermal_soft 0)"
  M_OPT_DG="$(cfg_get opt_diag_log 0)"
  soft_get; M_SOFT="$_SF_V"
  M_LAST="$(st_get LAST_APPLY -)"
  M_DPID="0"
  verify_owner_alive "$DAEMON_LOCK/owner" "smooth_ctl.sh daemon" && M_DPID="$_VERIFIED_PID"
  M_DGPID="0"
  verify_owner_alive "$DIAG_LOCK/owner" "smooth_ctl.sh diag_daemon" && M_DGPID="$_VERIFIED_PID"
  M_DGROWS="0"
  _today_csv="$STATEDIR/diag-$(date '+%Y%m%d' 2>/dev/null).csv"
  if [ -r "$_today_csv" ]; then
    _r="$(wc -l < "$_today_csv" 2>/dev/null)"
    _r="${_r##* }"
    is_uint "$_r" && [ "$_r" -gt 0 ] && M_DGROWS=$((_r - 1))
  fi

  # 核心调优项实读
  M_MQ="-"; rd_raw /sys/rsc/memqos/memqos_wait_time && M_MQ="$_R"
  M_TA_MIN="-"; rd_one /dev/cpuctl/top-app/cpu.uclamp.min && M_TA_MIN="$_V"
  M_TA_LAT="-"; rd_one /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive && M_TA_LAT="$_V"
  M_CD_MIN="-"; rd_one /dev/cpuctl/camera-daemon/cpu.uclamp.min && M_CD_MIN="$_V"
  M_CS_MIN="-"; rd_one /dev/cpuctl/camera-snap/cpu.uclamp.min && M_CS_MIN="$_V"
  M_BG_MAX="-"; rd_one /dev/cpuctl/background/cpu.uclamp.max && M_BG_MAX="$_V"
  M_W_UP="-"; rd_raw /proc/sys/walt/sched_upmigrate && M_W_UP="$(printf '%s' "$_R" | tr '\t' ' ')"
  M_W_DN="-"; rd_raw /proc/sys/walt/sched_downmigrate && M_W_DN="$(printf '%s' "$_R" | tr '\t' ' ')"
  M_SWAP="-"; rd_one /proc/sys/vm/swappiness && M_SWAP="$_V"
  M_WMARK="-"; rd_one /proc/sys/vm/watermark_scale_factor && M_WMARK="$_V"
  M_RA="-"; rd_one /sys/block/sda/queue/read_ahead_kb && M_RA="$_V"
  M_MCACHED="$(device_config get activity_manager max_cached_processes 2>/dev/null | tr -d ' \r\n')"
  [ -z "$M_MCACHED" ] && M_MCACHED="default"
  M_GPU_IDLE="-"; rd_one /sys/class/kgsl/kgsl-3d0/idle_timer && M_GPU_IDLE="$_V"
  M_GLIB_CNT="0"
  if rd_raw /proc/sys/walt/sched_lib_name; then
    M_GLIB_CNT="$(printf '%s' "$_R" | awk -F',' '{n=0; for(i=1;i<=NF;i++) if($i ~ /[a-zA-Z0-9]/) n++; print n}')"
  fi

  # 进程归组核验（SF 核验 cpu:/top-app；相机同时核验全部在跑的核心服务）
  M_SF_OK="0"; M_SF_PID="-"
  _sfp="$(pidof surfaceflinger 2>/dev/null | awk '{print $1}')"
  if is_uint "$_sfp"; then
    M_SF_PID="$_sfp"
    grep -q "cpu:/top-app" "/proc/$_sfp/cgroup" 2>/dev/null && M_SF_OK="1"
  fi
  M_CAM_OK="1"; M_CAM_PID="-"; _cam_seen=0
  for _cnm in vendor.qti.camera.provider-service_64 cameraserver vivocameraserver; do
    _cp_chk="$(pidof "$_cnm" 2>/dev/null | awk '{print $1}')"
    if is_uint "$_cp_chk"; then
      _cam_seen=1
      [ "$_cnm" = "vendor.qti.camera.provider-service_64" ] && M_CAM_PID="$_cp_chk"
      grep -q "cpu:/camera-daemon" "/proc/$_cp_chk/cgroup" 2>/dev/null || M_CAM_OK="0"
    fi
  done
  [ "$_cam_seen" -eq 0 ] && M_CAM_OK="0"

  # CPU 实时频点 & cpucap（带 is_uint 保护）
  M_P0="-/-"; M_P3="-/-"; M_P7="-/-"
  _c0=0; _m0=0; _c3=0; _m3=0; _c7=0; _m7=0
  rd_one "$P_LIT/scaling_cur_freq" && is_uint "$_V" && _c0="$_V"
  rd_one "$P_LIT/scaling_max_freq" && is_uint "$_V" && _m0="$_V"
  M_P0="$((_c0/1000))/$((_m0/1000))"
  rd_one "$P_MID/scaling_cur_freq" && is_uint "$_V" && _c3="$_V"
  rd_one "$P_MID/scaling_max_freq" && is_uint "$_V" && _m3="$_V"
  M_P3="$((_c3/1000))/$((_m3/1000))"
  rd_one "$P_BIG/scaling_cur_freq" && is_uint "$_V" && _c7="$_V"
  rd_one "$P_BIG/scaling_max_freq" && is_uint "$_V" && _m7="$_V"
  M_P7="$((_c7/1000))/$((_m7/1000))"
  M_CAP="-"; rd_one /sys/rsc/cpucap_notif && M_CAP="$_V"

  # 温度（电池 / 真实外壳 tz_shell_tmax / CPU 最高；使用预缓存温区极速读取）
  ensure_tz_cache
  M_TB="-"
  if rd_one /sys/class/cms_class/main_batt_temp && is_uint "$_V"; then
    M_TB="$((_V/10)).$((_V%10))"
  elif rd_one /sys/class/power_supply/battery/temp && is_uint "$_V"; then
    M_TB="$((_V/10)).$((_V%10))"
  fi
  M_TS="-"; M_TS_MC=0
  if [ -n "$TZ_SKIN_PATH" ] && rd_one "$TZ_SKIN_PATH" && is_uint "$_V"; then
    M_TS_MC="$_V"
    M_TS="$((_V/1000)).$((_V%1000/100))"
  fi
  _mc=0
  for _tp in $TZ_CPU_PATHS; do
    if rd_one "$_tp" && is_uint "$_V" && [ "$_V" -gt "$_mc" ]; then
      _mc="$_V"
    fi
  done
  [ "$_mc" -gt 0 ] && M_TC="$((_mc/1000)).$((_mc%1000/100))" || M_TC="-"

  # 负载 / PSI / 内存 / ZRAM / /data
  M_LOAD="-"; IFS=' ' read -r _l1 _l5 _ < /proc/loadavg 2>/dev/null && M_LOAD="${_l1}/${_l5}"
  M_PSI_CPU="$(awk '/^some/{for(i=1;i<=NF;i++) if($i~/^avg10=/) {sub("avg10=","",$i); print $i; exit}}' /proc/pressure/cpu 2>/dev/null)"
  M_PSI_MEM="$(awk '/^some/{for(i=1;i<=NF;i++) if($i~/^avg10=/) {sub("avg10=","",$i); print $i; exit}}' /proc/pressure/memory 2>/dev/null)"
  M_MEM_AV="$(awk '/^MemAvailable:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
  M_ZRAM_USED="$(awk '{printf "%d", $3/1048576}' /sys/block/zram0/mm_stat 2>/dev/null)"
  _df_line="$(df -P -h /data 2>/dev/null | tail -n 1 | awk '{print $4, $5}')"
  M_DATA_AV="${_df_line%% *}"
  M_DATA_PCT="${_df_line##* }"
  M_DATA_PCT_NUM="${M_DATA_PCT%\%}"
  M_DATA_USE="${M_DATA_AV}(${M_DATA_PCT})"
  M_UNDISC="-"
  [ -n "$DATA_DEV" ] && [ -r "/sys/fs/f2fs/$DATA_DEV/pending_discard" ] && rd_one "/sys/fs/f2fs/$DATA_DEV/pending_discard" && M_UNDISC="$_V"

  # 直读 40B 内核 mem_qos 慢路径计数（彻底替代 4.8MB dmesg 全量扫描，零开销极速刷新）
  M_LAST_MQ="0/0次"
  if [ -r /sys/rsc/mbd/slowpath_readable ]; then
    _mq_stat="$(awk '/^highqos_allocstall_ge_3ms:/{m3=$2} /^highqos_allocstall_ge_7ms:/{m7=$2} END{if(m3!=""||m7!="") printf "≥7ms:%d次(≥3ms:%d)", m7+0, m3+0}' /sys/rsc/mbd/slowpath_readable 2>/dev/null)"
    [ -n "$_mq_stat" ] && M_LAST_MQ="$_mq_stat"
  fi
}

cmd_status_ui() {
  collect_metrics
  printf 'MODE=%s;;RAM=%s;;OPT_MQ=%s;;OPT_SC=%s;;OPT_MI=%s;;OPT_TS=%s;;OPT_DG=%s;;SOFT=%s;;DPID=%s;;DGPID=%s;;DGROWS=%s;;CONFLICT=%s;;LAST=%s;;MQ=%s;;TA=%s/%s;;CD=%s;;CS=%s;;BG=%s;;WUP=%s;;WDN=%s;;SWAP=%s;;WMARK=%s;;RA=%s;;MC=%s;;GIDLE=%s;;GLIB=%s;;SF=%s:%s;;CAM=%s:%s;;P0=%s;;P3=%s;;P7=%s;;CAP=%s;;TB=%s;;TS=%s;;TC=%s;;LOAD=%s;;PSIC=%s;;PSIM=%s;;MEM=%s;;ZRAM=%s;;DATA=%s;;UNDISC=%s;;LASTMQ=%s;;END=ok\n' \
    "$M_MODE" "$RAM_TIER" "$M_OPT_MQ" "$M_OPT_SC" "$M_OPT_MI" "$M_OPT_TS" "$M_OPT_DG" "$M_SOFT" "$M_DPID" "$M_DGPID" "$M_DGROWS" "${CONFLICTS:-none}" "$M_LAST" \
    "$M_MQ" "$M_TA_MIN" "$M_TA_LAT" "$M_CD_MIN" "$M_CS_MIN" "$M_BG_MAX" "$M_W_UP" "$M_W_DN" "$M_SWAP" "$M_WMARK" "$M_RA" "$M_MCACHED" "$M_GPU_IDLE" "$M_GLIB_CNT" \
    "$M_SF_OK" "$M_SF_PID" "$M_CAM_OK" "$M_CAM_PID" "$M_P0" "$M_P3" "$M_P7" "$M_CAP" "$M_TB" "$M_TS" "$M_TC" \
    "$M_LOAD" "${M_PSI_CPU:--}" "${M_PSI_MEM:--}" "${M_MEM_AV:--}" "${M_ZRAM_USED:--}" "${M_DATA_USE:--}" "$M_UNDISC" "$M_LAST_MQ"
}

cmd_health_ui() {
  collect_metrics
  _hl="ok"
  _hi=""
  _h_add() {
    # $1=lvl(ok|warn|err) $2=text
    if [ "$1" = "err" ]; then _hl="err"
    elif [ "$1" = "warn" ] && [ "$_hl" != "err" ]; then _hl="warn"
    fi
    [ -n "$_hi" ] && _hi="${_hi}||$1:$2" || _hi="$1:$2"
  }

  # 1) 冲突模块检测（显示实读 swap/cached 值，杜绝谎报）
  if [ -n "$CONFLICTS" ]; then
    _h_add "err" "检测到调度模块冲突(${CONFLICTS})，请禁用后重试"
  else
    _h_add "ok" "无调度模块冲突 · ${RAM_TIER} 实读 swap=${M_SWAP}/cached=${M_MCACHED}"
  fi

  # 2) /data 占用红线（录像掉帧头号硬件瓶颈）
  if is_uint "$M_DATA_PCT_NUM"; then
    if [ "$M_DATA_PCT_NUM" -ge 90 ]; then
      _h_add "err" "/data 已用 ${M_DATA_PCT}(仅剩 ${M_DATA_AV})，F2FS 写放大严重，强烈建议清理至 80% 以下"
    elif [ "$M_DATA_PCT_NUM" -ge 85 ]; then
      _h_add "warn" "/data 已用 ${M_DATA_PCT}(剩 ${M_DATA_AV})，建议保留 ≥20% 空闲空间保录像流畅"
    else
      _h_add "ok" "/data 空间健康 (${M_DATA_USE})"
    fi
  fi

  # 3) F2FS 待 Trim 积压
  if is_uint "$M_UNDISC" && [ "$M_UNDISC" -gt 15000 ]; then
    _h_add "warn" "F2FS 异步待回收块较高(${M_UNDISC})，由内核在息屏充电时自动消化（亮屏连点 fstrim 不会立刻清零）"
  elif is_uint "$M_UNDISC"; then
    _h_add "ok" "F2FS 待回收块正常(${M_UNDISC})"
  fi

  # 4) 温控限频与核心暂停检测
  _h_pcnt=0
  for _hpcd in /sys/class/thermal/cooling_device*; do
    [ -r "$_hpcd/type" ] || continue
    rd_one "$_hpcd/type" || continue
    case "$_V" in
      pause-cpu*) rd_one "$_hpcd/cur_state" && [ "$_V" = "1" ] && _h_pcnt=$((_h_pcnt + 1)) ;;
    esac
  done
  if [ "$_h_pcnt" -gt 0 ]; then
    _h_add "err" "系统温控已暂停 ${_h_pcnt} 颗核心 (外壳 ${M_TS}°C / cap=${M_CAP})，建议冷却或开启高温柔化"
  elif is_uint "$M_CAP" && [ "$M_CAP" -lt 650 ]; then
    _h_add "warn" "当前处于系统温控限频态 (cpucap=${M_CAP} / 外壳 ${M_TS}°C)"
  else
    _h_add "ok" "温度与温控状态良好 (外壳 ${M_TS}°C / cpucap=${M_CAP})"
  fi

  # 5) 核心归组状态
  if [ "$M_MODE" != "stock" ] && [ "$M_OPT_SC" = "1" ]; then
    if [ "$M_SF_OK" != "1" ] || [ "$M_CAM_OK" != "1" ]; then
      _h_add "warn" "SF 或 Camera HAL 不在目标分组 (SF=${M_SF_OK} Cam=${M_CAM_OK})，点「相机/SF 归组」秒归位"
    else
      _h_add "ok" "SurfaceFlinger 与 Camera HAL 归组均在位"
    fi
  fi

  printf 'LVL=%s;;ITEMS=%s;;END=ok\n' "$_hl" "$_hi"
}

cmd_status_human() {
  collect_metrics
  echo "=========================================="
  echo "  X Fold3 (PD2303) 流畅与影像优化 v1.1.2"
  echo "=========================================="
  echo "运行档位 : $M_MODE [内存自适应: $RAM_TIER] (高温守护: PID=$M_DPID 柔化=$M_SOFT | 诊断采集: PID=$M_DGPID 今日${M_DGROWS}行)"
  echo "冲突检测 : ${CONFLICTS:-无冲突 (OK)}"
  echo "上次应用 : $M_LAST"
  echo "------------------------------------------"
  echo "[核心生效核验 (当前值 vs 原厂)]"
  echo "  mem_qos 等待 : $M_MQ (原厂 2000 ms)"
  echo "  top-app/相机 : TA=$M_TA_MIN(lat=$M_TA_LAT) | CD=$M_CD_MIN | CS=$M_CS_MIN (原厂 0)"
  echo "  后台封顶     : bg=$M_BG_MAX (原厂 max)"
  echo "  WALT 迁移    : down=[$M_W_DN] up=[$M_W_UP] (原厂 85 85 / 95 95)"
  echo "  游戏引擎/GPU : sched_lib=${M_GLIB_CNT}库 | kgsl idle_timer=${M_GPU_IDLE}ms (原厂 2库/80ms)"
  echo "  核心归组     : SF(pid=$M_SF_PID ok=$M_SF_OK) | CamHAL(pid=$M_CAM_PID ok=$M_CAM_OK)"
  echo "  内存与 IO    : swap=$M_SWAP wmark=$M_WMARK ra=${M_RA}KB cached=$M_MCACHED"
  echo "------------------------------------------"
  echo "[实时遥测]"
  echo "  CPU 频点(MHz): 小=$M_P0 中=$M_P3 大=$M_P7 | cpucap=$M_CAP"
  echo "  温度(°C)     : 电池=$M_TB 外壳=$M_TS CPU最高=$M_TC"
  echo "  负载 / PSI   : load=$M_LOAD | cpu=${M_PSI_CPU}% mem=${M_PSI_MEM}%"
  echo "  内存 / 存储  : 可用=${M_MEM_AV}MB ZRAM=${M_ZRAM_USED}MB | /data=${M_DATA_USE} 待Trim=${M_UNDISC}"
  echo "  mem_qos 统计 : $M_LAST_MQ"
  echo "=========================================="
}

cmd_log_ui() {
  if [ ! -s "$LOG_FILE" ]; then
    printf 'LOG=暂无执行日志;;END=ok\n'
    return 0
  fi
  _lu_out="$(tail -n 35 "$LOG_FILE" 2>/dev/null | awk 'NR>1{printf "||"} {gsub(/;;/," ; "); gsub(/\|\|/," | "); printf "%s", $0}')"
  printf 'LOG=%s;;END=ok\n' "$_lu_out"
}

# ------------------------------------------------------------------------------
# 10. 顶层命令分发（所有写操作均受 ctl.lock 串行保护）
# ------------------------------------------------------------------------------
ensure_cfg

case "$CMD" in
  daemon)
    run_thermal_daemon
    ;;
  diag_daemon)
    run_diag_daemon
    ;;
  status_ui)
    cmd_status_ui
    ;;
  health_ui)
    cmd_health_ui
    ;;
  status|status_human)
    cmd_status_human
    ;;
  log_ui)
    cmd_log_ui
    ;;
  boot_start|apply|start)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中，请稍候\n'
      exit 1
    fi
    detect_conflicts
    if [ -n "$CONFLICTS" ]; then
      stop_daemon_verified
      st_set ACTIVE 0
      st_set CONFLICT "$CONFLICTS"
      log_msg "CONFLICT detected ($CONFLICTS), refusing to apply"
      update_mod_desc "[⚠️ 冲突暂停] 检测到调度模块 ${CONFLICTS} 仍在运行！请先在 KSU 禁用并停止后再应用"
      release_lock_dir "$CTL_LOCK"
      printf 'ERR|检测到调度模块冲突(%s)，请先禁用并停止冲突模块\n' "$CONFLICTS"
      exit 1
    fi
    apply_profile_nodes
    start_daemon_if_enabled
    start_diag_if_enabled
    release_lock_dir "$CTL_LOCK"
    printf 'OK|优化已生效 (模式: %s)\n' "$(cfg_get mode balanced)"
    ;;
  revert|stop)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中，请稍候\n'
      exit 1
    fi
    stop_daemon_verified
    stop_diag_verified
    cfg_set mode stock
    cfg_set opt_diag_log 0
    do_revert_inner
    release_lock_dir "$CTL_LOCK"
    printf 'OK|已安全还原为原厂默认状态\n'
    ;;
  set)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中，请稍候\n'
      exit 1
    fi
    case "$ARG1:$ARG2" in
      mode:balanced|mode:camera|mode:game|mode:stock|opt_memqos:0|opt_memqos:1|opt_sched:0|opt_sched:1|opt_memio:0|opt_memio:1|opt_thermal_soft:0|opt_thermal_soft:1|opt_diag_log:0|opt_diag_log:1)
        cfg_set "$ARG1" "$ARG2"
        detect_conflicts
        if [ "$ARG1" = "opt_diag_log" ]; then
          start_diag_if_enabled
          if [ -z "$CONFLICTS" ]; then
            refresh_mod_desc
          fi
          release_lock_dir "$CTL_LOCK"
          printf 'OK|诊断日志采集已%s\n' "$([ "$ARG2" = "1" ] && echo "开启(息屏休眠/60s一行)" || echo "关闭(回归0常驻)")"
          exit 0
        fi
        if [ "$ARG1" = "mode" ] && [ "$ARG2" = "stock" ]; then
          stop_daemon_verified
          do_revert_inner
          release_lock_dir "$CTL_LOCK"
          printf 'OK|已切至原厂观察档\n'
          exit 0
        fi
        if [ -n "$CONFLICTS" ]; then
          stop_daemon_verified
          st_set CONFLICT "$CONFLICTS"
          release_lock_dir "$CTL_LOCK"
          printf 'ERR|配置已保存，但检测到调度模块冲突(%s)暂停生效\n' "$CONFLICTS"
          exit 1
        fi
        apply_profile_nodes
        start_daemon_if_enabled
        start_diag_if_enabled
        release_lock_dir "$CTL_LOCK"
        printf 'OK|已更新 %s=%s 并实时生效\n' "$ARG1" "$ARG2"
        ;;
      *)
        release_lock_dir "$CTL_LOCK"
        printf 'ERR|无效参数: %s=%s\n' "$ARG1" "$ARG2"
        exit 1
        ;;
    esac
    ;;
  regroup)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中\n'
      exit 1
    fi
    do_regroup_inner
    log_msg "manual regroup done count=$(st_get LAST_REGROUP_CNT 0)"
    release_lock_dir "$CTL_LOCK"
    printf 'OK|已完成 SF 与相机 HAL 重新归组 (%s 项)\n' "$(st_get LAST_REGROUP_CNT 0)"
    ;;
  compact)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中，请稍候\n'
      exit 1
    fi
    cmd_compact
    _rc=$?
    release_lock_dir "$CTL_LOCK"
    exit "$_rc"
    ;;
  fstrim)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中\n'
      exit 1
    fi
    cmd_fstrim
    _rc=$?
    release_lock_dir "$CTL_LOCK"
    exit "$_rc"
    ;;
  dexopt)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中\n'
      exit 1
    fi
    cmd_dexopt
    _rc=$?
    release_lock_dir "$CTL_LOCK"
    exit "$_rc"
    ;;
  diag_export)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中\n'
      exit 1
    fi
    cmd_diag_export
    _rc=$?
    release_lock_dir "$CTL_LOCK"
    exit "$_rc"
    ;;
  diag_clear)
    trap 'release_lock_dir "$CTL_LOCK"' EXIT TERM INT
    if ! acquire_lock_dir "$CTL_LOCK" "smooth_ctl.sh" 3; then
      trap - EXIT TERM INT
      printf 'ERR|另一项操作正在进行中\n'
      exit 1
    fi
    cmd_diag_clear
    _rc=$?
    release_lock_dir "$CTL_LOCK"
    exit "$_rc"
    ;;
  *)
    printf '用法: %s {status|status_ui|health_ui|log_ui|apply|revert|set <k> <v>|regroup|compact|fstrim|dexopt|diag_export|diag_clear}\n' "$0"
    exit 1
    ;;
esac
