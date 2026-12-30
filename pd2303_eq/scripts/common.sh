#!/system/bin/sh
# PD2303 Speaker EQ Common Library (POSIX/mksh compatible, v1.5.2)

MODDIR="${MODDIR:-/data/adb/modules/pd2303_eq}"
DATADIR="/data/adb/pd2303_eq"
RUNDIR="$DATADIR/run"
LOGDIR="$DATADIR/logs"
CONF="$DATADIR/eq.conf"
LOCKDIR="$RUNDIR/ctl.lock"
STAMPFILE="$RUNDIR/daemon.stamp"
STATEFILE="$RUNDIR/state.kv"
DAEMON_JAR="$MODDIR/bin/pd2303_eq.jar"
CTL_LOG="$LOGDIR/ctl.log"
DAEMON_LOG="$LOGDIR/daemon.log"

# Calibrated X Fold3 acoustic defaults (100% preserved from measured v1.4.2)
AUTO_START=1
ENABLED=1
AUTO_SPEAKER=1
MBC_ENABLED=1
LIMITER_ENABLED=1
NIGHT_MODE=0
DYN_LOUDNESS=1
SCENE_AUTO=1
POSTURE_AUTO=1
LOUDNESS_ENH=0
LOUDNESS_MB="100"
PRESET="xfold3_natural"
INPUT_GAIN="1.0"
BANDS="-6.0,-3.5,2.0,4.0,3.0,-0.5,0.0,1.5,2.5,2.0"
OOM_ADJ="-1000"

ensure_dirs() {
  mkdir -p "$DATADIR" "$RUNDIR" "$LOGDIR"
}

sq_esc() {
  printf '%s' "$1" | sed "s/'/'\\''/g"
}

load_conf() {
  ensure_dirs
  if [ -f "$CONF" ]; then
    . "$CONF"
  else
    save_conf
  fi
}

save_conf() {
  ensure_dirs
  _e_pre="$(sq_esc "$PRESET")"
  _e_ig="$(sq_esc "$INPUT_GAIN")"
  _e_bd="$(sq_esc "$BANDS")"
  _e_oom="$(sq_esc "$OOM_ADJ")"
  _e_lmb="$(sq_esc "$LOUDNESS_MB")"
  cat > "$CONF.tmp" <<EOF
AUTO_START=$AUTO_START
ENABLED=$ENABLED
AUTO_SPEAKER=$AUTO_SPEAKER
MBC_ENABLED=$MBC_ENABLED
LIMITER_ENABLED=$LIMITER_ENABLED
NIGHT_MODE=$NIGHT_MODE
DYN_LOUDNESS=$DYN_LOUDNESS
SCENE_AUTO=$SCENE_AUTO
POSTURE_AUTO=$POSTURE_AUTO
LOUDNESS_ENH=$LOUDNESS_ENH
LOUDNESS_MB='$_e_lmb'
PRESET='$_e_pre'
INPUT_GAIN='$_e_ig'
BANDS='$_e_bd'
OOM_ADJ='$_e_oom'
EOF
  mv -f "$CONF.tmp" "$CONF"
}

trim_log() {
  _f="$1"
  [ -f "$_f" ] || return 0
  _sz="$(wc -c < "$_f" 2>/dev/null | tr -d ' \r\n')"
  case "$_sz" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$_sz" -gt 131072 ]; then
    tail -n 100 "$_f" > "$_f.tmp" 2>/dev/null && cat "$_f.tmp" > "$_f" 2>/dev/null
    rm -f "$_f.tmp"
  fi
}

log_msg() {
  ensure_dirs
  _ts="$(date '+%m-%d %H:%M:%S' 2>/dev/null)"
  printf '[%s] %s\n' "$_ts" "$*" >> "$CTL_LOG"
  trim_log "$CTL_LOG"
}

# Rule 1: buffered cat read for /proc/sys/* (never mksh built-in read)
get_boot_id() {
  cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d ' \r\n'
}

get_proc_starttime() {
  _pid="$1"
  [ -r "/proc/$_pid/stat" ] || return 1
  awk -F') ' '{print $2}' "/proc/$_pid/stat" 2>/dev/null | awk '{print $20}'
}

get_audioserver_gen() {
  _ap="$(pidof audioserver 2>/dev/null | awk '{print $1}')"
  case "$_ap" in
    ''|*[!0-9]*) printf '0'; return 0 ;;
  esac
  _as="$(get_proc_starttime "$_ap")"
  printf '%s@%s' "$_ap" "${_as:-0}"
}

is_eq_cmdline() {
  _pid="$1"
  [ -r "/proc/$_pid/cmdline" ] || return 1
  tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -q 'com.pd2303.eq.EqDaemon'
}

# Rule 2: 4-factor check (boot_id + pid + starttime + cmdline) + audioserver generation check
# Prevents stale Binder / AttributionSource loops across soft reboots
get_alive_pid() {
  [ -f "$STAMPFILE" ] || return 1
  _stamp="$(cat "$STAMPFILE" 2>/dev/null | tr -d '\r\n')"
  [ -n "$_stamp" ] || return 1
  _oifs="$IFS"; IFS=':'; set -- $_stamp; IFS="$_oifs"
  _s_boot="$1"
  _s_pid="$2"
  _s_start="$3"
  _s_asgen="$4"
  case "$_s_pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_s_boot" = "$(get_boot_id)" ] || return 1
  [ -d "/proc/$_s_pid" ] || return 1
  _cur_start="$(get_proc_starttime "$_s_pid")"
  [ -n "$_cur_start" ] && [ "$_cur_start" = "$_s_start" ] || return 1
  is_eq_cmdline "$_s_pid" || return 1
  # Soft-reboot guard: if audioserver restarted after EqDaemon started, treat as stale
  _cur_asgen="$(get_audioserver_gen)"
  if [ -n "$_s_asgen" ] && [ "$_cur_asgen" != "0" ] && [ "$_s_asgen" != "$_cur_asgen" ]; then
    return 1
  fi
  if [ -z "$_s_asgen" ] && [ "$_cur_asgen" != "0" ]; then
    # Upgrade from legacy 3-field stamp: compare starttime against audioserver
    _as_st="${_cur_asgen#*@}"
    case "$_as_st" in
      ''|*[!0-9]*) ;;
      *) [ "$_as_st" -gt "$_cur_start" ] 2>/dev/null && return 1 ;;
    esac
  fi
  printf '%s' "$_s_pid"
  return 0
}

write_stamp() {
  _pid="$1"
  printf '%s:%s:%s:%s\n' "$(get_boot_id)" "$_pid" "$(get_proc_starttime "$_pid")" "$(get_audioserver_gen)" > "$STAMPFILE"
}

clear_stamp() {
  rm -f "$STAMPFILE"
}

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
      _own="$(cat "$LOCKDIR/owner" 2>/dev/null | tr -d '\r\n')"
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
          _own2="$(cat "$LOCKDIR/owner" 2>/dev/null | tr -d '\r\n')"
          [ "$_own2" = "$_own" ] && rm -rf "$LOCKDIR" 2>/dev/null
          rmdir "$LOCKDIR.recover" 2>/dev/null
        fi
      fi
    elif [ "$_i" -ge 5 ]; then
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
  _own="$(cat "$LOCKDIR/owner" 2>/dev/null | tr -d '\r\n')"
  _or="${_own#*:}"
  _op="${_or%%:*}"
  if [ "$_op" = "$$" ]; then
    rm -rf "$LOCKDIR" 2>/dev/null
  fi
}

# Detach target PID (default $$) from caller app cgroup so swiping away KernelSU Manager won't SIGKILL EqDaemon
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
