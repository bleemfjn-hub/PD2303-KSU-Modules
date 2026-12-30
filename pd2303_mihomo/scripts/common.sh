#!/system/bin/sh
# PD2303 Mihomo Common Library v1.3.0 (POSIX/mksh compatible)

MODDIR="${MODDIR:-/data/adb/modules/pd2303_mihomo}"
DATADIR="/data/adb/pd2303_mihomo"
PROFDIR="$DATADIR/profiles"
METADIR="$PROFDIR/.meta"
RUNDIR="$DATADIR/run"
LOGDIR="$DATADIR/logs"
CONF="$DATADIR/settings.conf"
LOCKDIR="$RUNDIR/ctl.lock"
STAMPFILE="$RUNDIR/mihomo.stamp"
WATCHDOG_STAMP="$RUNDIR/watchdog.stamp"
NETWATCH_PID="$RUNDIR/netwatch.pid"
VER_CACHE="$RUNDIR/ver.cache"
RUNTIME_CFG="$RUNDIR/config.yaml"
MIHOMO_BIN="$MODDIR/bin/mihomo"
UI_DIR="$MODDIR/ui"
MIHOMO_LOG="$LOGDIR/mihomo.log"
CTL_LOG="$LOGDIR/ctl.log"
NETWATCH_LOG="$LOGDIR/netwatch.log"
FAIL_SNAP_LOG="$LOGDIR/fail_snapshots.log"

# Default settings
AUTO_START=0
ACTIVE_PROFILE="self.yaml"
PROXY_MODE="rule"
IPV6_MODE="off"
TPROXY_PORT=7893
MIXED_PORT=7890
DNS_PORT=1053
CTRL_PORT=9090
MIHOMO_GID=3005
TPROXY_MARK="0x8fe"
ROUTING_TABLE=202
RULE_PREF=10020
MEM_LIMIT="96MiB"
GOGC_VAL="50"
OOM_ADJ="-500"
SUB_URL=""
SUB_NAME="airport.yaml"
BLOCK_QUIC=1
NETWATCH_AUTO=1

ensure_dirs() {
  mkdir -p "$DATADIR" "$PROFDIR" "$METADIR" "$RUNDIR" "$LOGDIR"
}

# Single-quote escape for safe POSIX shell sourcing
sq_esc() {
  printf '%s' "$1" | sed "s/'/'\\''/g"
}

# UTF-8 safe URL percent-encoder (handles spaces, Chinese, and Emoji)
urlencode() {
  printf '%s' "$1" | od -An -tx1 -v 2>/dev/null | tr -s ' \t\n' '\n' | awk '
    NF > 0 {
      h = toupper($1)
      b = 0
      c1 = substr(h, 1, 1); c2 = substr(h, 2, 1)
      v1 = index("0123456789ABCDEF", c1) - 1
      v2 = index("0123456789ABCDEF", c2) - 1
      if (v1 >= 0 && v2 >= 0) {
        b = v1 * 16 + v2
        # Unreserved RFC 3986 chars: A-Z a-z 0-9 - _ . ~
        if ((b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
            b == 45 || b == 95 || b == 46 || b == 126) {
          printf "%c", b
        } else {
          printf "%%%s", h
        }
      }
    }
  '
}

load_conf() {
  ensure_dirs
  if [ -f "$CONF" ]; then
    . "$CONF"
    # Normalize new boolean defaults when upgrading from older settings.conf
    case "$BLOCK_QUIC" in
      0|1) ;;
      *) BLOCK_QUIC=1 ;;
    esac
    case "$NETWATCH_AUTO" in
      0|1) ;;
      *) NETWATCH_AUTO=1 ;;
    esac
    # Auto-upgrade cramped v1.1.2 Go GC defaults (48MiB/20) to prevent GC thrashing
    if [ "$MEM_LIMIT" = "48MiB" ] && [ "$GOGC_VAL" = "20" ]; then
      MEM_LIMIT="96MiB"
      GOGC_VAL="50"
      save_conf
    fi
  else
    save_conf
  fi
}

save_conf() {
  ensure_dirs
  _e_prof="$(sq_esc "$ACTIVE_PROFILE")"
  _e_mode="$(sq_esc "$PROXY_MODE")"
  _e_v6="$(sq_esc "$IPV6_MODE")"
  _e_mem="$(sq_esc "$MEM_LIMIT")"
  _e_gc="$(sq_esc "$GOGC_VAL")"
  _e_oom="$(sq_esc "$OOM_ADJ")"
  _e_url="$(sq_esc "$SUB_URL")"
  _e_sn="$(sq_esc "$SUB_NAME")"
  cat > "$CONF.tmp" <<EOF
AUTO_START=$AUTO_START
ACTIVE_PROFILE='$_e_prof'
PROXY_MODE='$_e_mode'
IPV6_MODE='$_e_v6'
TPROXY_PORT=$TPROXY_PORT
MIXED_PORT=$MIXED_PORT
DNS_PORT=$DNS_PORT
CTRL_PORT=$CTRL_PORT
MEM_LIMIT='$_e_mem'
GOGC_VAL='$_e_gc'
OOM_ADJ='$_e_oom'
SUB_URL='$_e_url'
SUB_NAME='$_e_sn'
BLOCK_QUIC=$BLOCK_QUIC
NETWATCH_AUTO=$NETWATCH_AUTO
EOF
  mv -f "$CONF.tmp" "$CONF"
}

trim_log() {
  _f="$1"
  _max="${2:-262144}"
  _keep="${3:-120}"
  [ -f "$_f" ] || return 0
  _sz="$(wc -c < "$_f" 2>/dev/null | tr -d ' \r\n')"
  case "$_sz" in
    ''|*[!0-9]*) return 0 ;;
  esac
  if [ "$_sz" -gt "$_max" ]; then
    tail -n "$_keep" "$_f" > "$_f.tmp" 2>/dev/null && cat "$_f.tmp" > "$_f" 2>/dev/null
    rm -f "$_f.tmp"
  fi
}

log_msg() {
  ensure_dirs
  _ts="$(date '+%m-%d %H:%M:%S' 2>/dev/null)"
  printf '[%s] %s\n' "$_ts" "$*" >> "$CTL_LOG"
  trim_log "$CTL_LOG"
}

# Buffered read of boot_id (never byte-by-byte mksh read)
get_boot_id() {
  cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d ' \r\n'
}

get_proc_starttime() {
  _pid="$1"
  [ -r "/proc/$_pid/stat" ] || return 1
  awk -F') ' '{print $2}' "/proc/$_pid/stat" 2>/dev/null | awk '{print $20}'
}

is_mihomo_cmdline() {
  _pid="$1"
  [ -r "/proc/$_pid/cmdline" ] || return 1
  tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -q 'mihomo'
}

is_netwatch_alive() {
  [ -s "$NETWATCH_PID" ] || return 1
  _np="$(cat "$NETWATCH_PID" 2>/dev/null | tr -d ' \r\n')"
  case "$_np" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ -d "/proc/$_np" ] || return 1
  tr '\0' ' ' < "/proc/$_np/cmdline" 2>/dev/null | grep -q 'netwatch' || return 1
  printf '%s' "$_np"
  return 0
}

# 4-way alive check: <boot_id>:<pid>:<starttime> + cmdline
get_alive_pid() {
  [ -f "$STAMPFILE" ] || return 1
  _stamp="$(cat "$STAMPFILE" 2>/dev/null | tr -d '\r\n')"
  [ -n "$_stamp" ] || return 1
  _s_boot="${_stamp%%:*}"
  _rest="${_stamp#*:}"
  _s_pid="${_rest%%:*}"
  _s_start="${_rest#*:}"
  case "$_s_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  _cur_boot="$(get_boot_id)"
  [ "$_s_boot" = "$_cur_boot" ] || return 1
  [ -d "/proc/$_s_pid" ] || return 1
  _cur_start="$(get_proc_starttime "$_s_pid")"
  [ -n "$_cur_start" ] && [ "$_cur_start" = "$_s_start" ] || return 1
  is_mihomo_cmdline "$_s_pid" || return 1
  printf '%s' "$_s_pid"
  return 0
}

write_stamp() {
  _pid="$1"
  _boot="$(get_boot_id)"
  _start="$(get_proc_starttime "$_pid")"
  printf '%s:%s:%s\n' "$_boot" "$_pid" "$_start" > "$STAMPFILE"
}

clear_stamp() {
  rm -f "$STAMPFILE"
}

# Atomic mkdir lock with boot_id:pid:starttime stale recovery & ownership verification
acquire_lock() {
  ensure_dirs
  _my_boot="$(get_boot_id)"
  _my_start="$(get_proc_starttime "$$")"
  _my_owner="${_my_boot}:$$:${_my_start}"
  _i=0
  while [ "$_i" -lt 30 ]; do
    if mkdir "$LOCKDIR" 2>/dev/null; then
      printf '%s\n' "$_my_owner" > "$LOCKDIR/owner"
      return 0
    fi
    if [ -f "$LOCKDIR/owner" ]; then
      _own="$(cat "$LOCKDIR/owner" 2>/dev/null | tr -d ' \r\n')"
      _ob="${_own%%:*}"
      _or="${_own#*:}"
      _op="${_or%%:*}"
      _os="${_or#*:}"
      _stale=0
      if [ "$_ob" != "$_my_boot" ]; then
        _stale=1
      else
        case "$_op" in
          ''|*[!0-9]*) _stale=1 ;;
          *)
            if [ ! -d "/proc/$_op" ]; then
              _stale=1
            else
              _cur_os="$(get_proc_starttime "$_op")"
              [ -n "$_os" ] && [ "$_cur_os" != "$_os" ] && _stale=1
            fi
            ;;
        esac
      fi
      if [ "$_stale" -eq 1 ]; then
        if mkdir "$LOCKDIR.recover" 2>/dev/null; then
          _own2="$(cat "$LOCKDIR/owner" 2>/dev/null | tr -d ' \r\n')"
          [ "$_own2" = "$_own" ] && rm -rf "$LOCKDIR" 2>/dev/null
          rmdir "$LOCKDIR.recover" 2>/dev/null
        fi
      fi
    elif [ "$_i" -ge 5 ]; then
      # Lock dir exists without owner file for >0.5s (crashed mid-acquire)
      if mkdir "$LOCKDIR.recover" 2>/dev/null; then
        [ ! -f "$LOCKDIR/owner" ] && rm -rf "$LOCKDIR" 2>/dev/null
        rmdir "$LOCKDIR.recover" 2>/dev/null
      fi
    fi
    sleep 0.1 2>/dev/null || sleep 1
    _i=$((_i + 1))
  done
  return 1
}

release_lock() {
  [ -d "$LOCKDIR" ] || return 0
  _own="$(cat "$LOCKDIR/owner" 2>/dev/null | tr -d ' \r\n')"
  _or="${_own#*:}"
  _op="${_or%%:*}"
  if [ "$_op" = "$$" ]; then
    rm -rf "$LOCKDIR" 2>/dev/null
  fi
}


# Detach target PID (default $$) from caller app cgroup so swiping away KernelSU Manager won't SIGKILL mihomo/netwatch
detach_pid_from_app_cgroup() {
  _dpid="${1:-$$}"
  for _dcg in \
    /sys/fs/cgroup/cgroup.procs \
    /acct/cgroup.procs \
    /dev/cpuctl/cgroup.procs \
    /dev/cpuset/cgroup.procs \
    /dev/blkio/cgroup.procs \
    /dev/memcg/cgroup.procs \
    /dev/freezer/cgroup.procs
  do
    [ -w "$_dcg" ] && printf '%s' "$_dpid" > "$_dcg" 2>/dev/null
  done
}
