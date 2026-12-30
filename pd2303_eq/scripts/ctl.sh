#!/system/bin/sh
# PD2303 Speaker EQ Control Plane (CLI & KSU WebUI Backend v1.5.3)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODDIR="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/common.sh"

is_int_range() {
  _val="$1"
  _min="$2"
  _max="$3"
  case "$_val" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_val" -ge "$_min" ] 2>/dev/null && [ "$_val" -le "$_max" ] 2>/dev/null
}

is_number_range() {
  _val="$1"
  _min="$2"
  _max="$3"
  [ -n "$_val" ] || return 1
  awk -v v="$_val" -v lo="$_min" -v hi="$_max" '
    BEGIN {
      if (v !~ /^-?[0-9]+(\.[0-9]+)?$/) exit 1
      n = v + 0
      if (n < lo || n > hi) exit 1
      exit 0
    }
  '
}

is_bands_csv() {
  _csv="$1"
  [ -n "$_csv" ] || return 1
  awk -v s="$_csv" '
    BEGIN {
      n = split(s, a, ",")
      if (n != 10) exit 1
      for (i = 1; i <= 10; i++) {
        if (a[i] !~ /^-?[0-9]+(\.[0-9]+)?$/) exit 1
        v = a[i] + 0
        if (v < -12 || v > 12) exit 1
      }
      exit 0
    }
  '
}

kill_stray_daemon() {
  _pids="$(ps -A -o PID,ARGS 2>/dev/null | awk '
    $0 ~ /awk/ { next }
    index($0, "com.pd2303.eq.EqDaemon") > 0 { print $1 }
  ')"
  for p in $_pids; do kill "$p" 2>/dev/null; done
  [ -n "$_pids" ] && { sleep 0.2 2>/dev/null || sleep 1; }
  _pids2="$(ps -A -o PID,ARGS 2>/dev/null | awk '
    $0 ~ /awk/ { next }
    index($0, "com.pd2303.eq.EqDaemon") > 0 { print $1 }
  ')"
  for p in $_pids2; do kill -9 "$p" 2>/dev/null; done
}

do_stop_unlocked() {
  _pid="$(get_alive_pid)"
  clear_stamp
  if [ -n "$_pid" ]; then
    kill "$_pid" 2>/dev/null
    _w=0
    while [ "$_w" -lt 15 ] && [ -d "/proc/$_pid" ]; do
      sleep 0.1 2>/dev/null || sleep 1
      _w=$((_w + 1))
    done
    [ -d "/proc/$_pid" ] && kill -9 "$_pid" 2>/dev/null
  fi
  kill_stray_daemon
  rm -f "$STATEFILE"
  log_msg "STOP: EqDaemon stopped"
  return 0
}

do_start_unlocked() {
  load_conf
  if [ "$OOM_ADJ" = "-500" ]; then
    OOM_ADJ="-1000"
    save_conf
    log_msg "MIGRATE: upgraded legacy OOM_ADJ -500 -> -1000"
  fi
  if [ ! -f "$DAEMON_JAR" ]; then
    log_msg "ERR: daemon jar missing: $DAEMON_JAR"
    echo "ERR:jar_missing"
    return 1
  fi
  chmod 0444 "$DAEMON_JAR" 2>/dev/null

  _alive="$(get_alive_pid)"
  if [ -n "$_alive" ]; then
    # Also verify engine is not stuck in Error state
    _eng="$(read_state_key engine)"
    if [ "$_eng" != "Error" ]; then
      printf '%s' "$OOM_ADJ" > "/proc/$_alive/oom_score_adj" 2>/dev/null
      echo "OK:already_running:$_alive"
      return 0
    fi
    log_msg "HEAL: pid=$_alive engine=Error, restarting..."
  fi

  do_stop_unlocked >/dev/null 2>&1
  trim_log "$DAEMON_LOG"

  if command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh -c '
      for _cg in /sys/fs/cgroup/cgroup.procs /acct/cgroup.procs /dev/cpuctl/cgroup.procs /dev/cpuset/cgroup.procs /dev/blkio/cgroup.procs /dev/memcg/cgroup.procs /dev/freezer/cgroup.procs; do
        [ -w "$_cg" ] && printf "%s" "$$" > "$_cg" 2>/dev/null
      done
      export CLASSPATH="$1"
      exec /system/bin/app_process64 -Xmx16m /system/bin com.pd2303.eq.EqDaemon
    ' _ "$DAEMON_JAR" </dev/null >> "$DAEMON_LOG" 2>&1 &
  else
    nohup /system/bin/sh -c '
      for _cg in /sys/fs/cgroup/cgroup.procs /acct/cgroup.procs /dev/cpuctl/cgroup.procs /dev/cpuset/cgroup.procs /dev/blkio/cgroup.procs /dev/memcg/cgroup.procs /dev/freezer/cgroup.procs; do
        [ -w "$_cg" ] && printf "%s" "$$" > "$_cg" 2>/dev/null
      done
      export CLASSPATH="$1"
      exec /system/bin/app_process64 -Xmx16m /system/bin com.pd2303.eq.EqDaemon
    ' _ "$DAEMON_JAR" </dev/null >> "$DAEMON_LOG" 2>&1 &
  fi
  _pid=$!
  detach_pid_from_app_cgroup "$_pid"

  _i=0
  while [ "$_i" -lt 30 ]; do
    if [ ! -d "/proc/$_pid" ]; then
      break
    fi
    if [ -s "$STATEFILE" ]; then
      break
    fi
    sleep 0.1 2>/dev/null || sleep 1
    _i=$((_i + 1))
  done

  if [ ! -d "/proc/$_pid" ]; then
    clear_stamp
    log_msg "ERR: EqDaemon exited prematurely (check daemon.log)"
    echo "ERR:start_failed"
    return 1
  fi

  detach_pid_from_app_cgroup "$_pid"
  printf '%s' "$OOM_ADJ" > "/proc/$_pid/oom_score_adj" 2>/dev/null
  write_stamp "$_pid"
  log_msg "START: EqDaemon v1.5.3 pid=$_pid preset=$PRESET as=$(get_audioserver_gen)"
  echo "OK:started:$_pid"
  return 0
}

cmd_start() {
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  do_start_unlocked
  _rc=$?
  release_lock
  trap - EXIT INT TERM
  return $_rc
}

cmd_stop() {
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  do_stop_unlocked
  release_lock
  trap - EXIT INT TERM
  echo "OK:stopped"
  return 0
}

cmd_restart() {
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  do_stop_unlocked >/dev/null 2>&1
  do_start_unlocked
  _rc=$?
  release_lock
  trap - EXIT INT TERM
  return $_rc
}

cmd_revert() {
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  do_stop_unlocked >/dev/null 2>&1
  load_conf
  ENABLED=0
  save_conf
  release_lock
  trap - EXIT INT TERM
  log_msg "REVERT: restored stock speaker audio (EqDaemon stopped, ENABLED=0)"
  echo "OK:reverted"
  return 0
}

cmd_apply_preset() {
  _p="$1"
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  case "$_p" in
    xfold3_natural)
      PRESET="xfold3_natural"
      BANDS="-6.0,-3.5,2.0,4.0,3.0,-0.5,0.0,1.5,2.5,2.0"
      INPUT_GAIN="1.0"
      MBC_ENABLED=1
      LIMITER_ENABLED=1
      DYN_LOUDNESS=1
      SCENE_AUTO=1
      POSTURE_AUTO=1
      LOUDNESS_ENH=0
      LOUDNESS_MB="100"
      ;;
    xfold3_warm)
      PRESET="xfold3_warm"
      BANDS="-5.5,-2.5,3.5,5.5,3.5,-1.0,-0.5,1.0,2.0,1.5"
      INPUT_GAIN="1.0"
      MBC_ENABLED=1
      LIMITER_ENABLED=1
      DYN_LOUDNESS=1
      SCENE_AUTO=1
      POSTURE_AUTO=1
      LOUDNESS_ENH=0
      LOUDNESS_MB="100"
      ;;
    xfold3_vocal)
      PRESET="xfold3_vocal"
      BANDS="-7.0,-5.0,0.5,2.5,3.0,0.5,1.0,2.5,2.5,1.0"
      INPUT_GAIN="1.0"
      MBC_ENABLED=1
      LIMITER_ENABLED=1
      DYN_LOUDNESS=1
      SCENE_AUTO=1
      POSTURE_AUTO=1
      LOUDNESS_ENH=0
      LOUDNESS_MB="100"
      ;;
    xfold3_bright)
      PRESET="xfold3_bright"
      BANDS="-6.0,-3.5,1.5,3.5,2.5,-0.5,0.5,2.5,4.0,3.0"
      INPUT_GAIN="1.0"
      MBC_ENABLED=1
      LIMITER_ENABLED=1
      DYN_LOUDNESS=1
      SCENE_AUTO=1
      POSTURE_AUTO=1
      LOUDNESS_ENH=0
      LOUDNESS_MB="100"
      ;;
    harman)
      PRESET="harman"
      BANDS="-6.0,-3.5,3.0,4.5,3.0,-1.0,0.5,2.2,3.5,3.0"
      INPUT_GAIN="1.0"
      MBC_ENABLED=1
      LIMITER_ENABLED=1
      DYN_LOUDNESS=1
      SCENE_AUTO=1
      POSTURE_AUTO=1
      LOUDNESS_ENH=0
      LOUDNESS_MB="100"
      ;;
    bose)
      PRESET="bose"
      BANDS="-5.0,-3.0,3.5,5.0,3.2,0.0,0.0,0.5,1.0,-0.5"
      INPUT_GAIN="0.5"
      MBC_ENABLED=1
      LIMITER_ENABLED=1
      DYN_LOUDNESS=1
      SCENE_AUTO=1
      POSTURE_AUTO=1
      LOUDNESS_ENH=0
      LOUDNESS_MB="100"
      ;;
    bw)
      PRESET="bw"
      BANDS="-6.5,-4.5,1.0,3.0,2.0,-0.5,1.0,2.2,3.8,3.5"
      INPUT_GAIN="1.5"
      MBC_ENABLED=1
      LIMITER_ENABLED=1
      DYN_LOUDNESS=1
      SCENE_AUTO=1
      POSTURE_AUTO=1
      LOUDNESS_ENH=0
      LOUDNESS_MB="100"
      ;;
    sony)
      PRESET="sony"
      BANDS="-6.0,-3.5,2.0,3.5,3.0,0.5,1.5,2.0,1.5,2.0"
      INPUT_GAIN="1.0"
      MBC_ENABLED=1
      LIMITER_ENABLED=1
      DYN_LOUDNESS=1
      SCENE_AUTO=1
      POSTURE_AUTO=1
      LOUDNESS_ENH=0
      LOUDNESS_MB="100"
      ;;
    flat)
      PRESET="flat"
      BANDS="0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0"
      INPUT_GAIN="0.0"
      MBC_ENABLED=0
      LIMITER_ENABLED=0
      NIGHT_MODE=0
      DYN_LOUDNESS=0
      SCENE_AUTO=0
      POSTURE_AUTO=0
      LOUDNESS_ENH=0
      LOUDNESS_MB="0"
      ;;
    *)
      release_lock
      trap - EXIT INT TERM
      echo "ERR:unknown_preset"
      return 1
      ;;
  esac
  ENABLED=1
  save_conf
  if [ "$PRESET" != "flat" ] && [ -z "$(get_alive_pid)" ]; then
    do_start_unlocked >/dev/null 2>&1
  fi
  release_lock
  trap - EXIT INT TERM
  log_msg "PRESET: applied $PRESET"
  echo "OK:preset:$PRESET"
}

cmd_set_eq() {
  _b="$1"
  _ig="$2"
  _mbc="$3"
  _lim="$4"
  _lmb="$5"
  is_bands_csv "$_b" || { echo "ERR:bad_args"; return 1; }
  if [ -n "$_ig" ] && ! is_number_range "$_ig" -6 10; then
    echo "ERR:bad_args"
    return 1
  fi
  if [ -n "$_lmb" ] && ! is_int_range "$_lmb" 0 600; then
    echo "ERR:bad_args"
    return 1
  fi
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  PRESET="custom"
  BANDS="$_b"
  [ -n "$_ig" ] && INPUT_GAIN="$_ig"
  [ "$_mbc" = "0" ] && MBC_ENABLED=0 || MBC_ENABLED=1
  [ "$_lim" = "0" ] && LIMITER_ENABLED=0 || LIMITER_ENABLED=1
  [ -n "$_lmb" ] && LOUDNESS_MB="$_lmb"
  save_conf
  release_lock
  trap - EXIT INT TERM
  echo "OK:eq_updated"
}

cmd_set_opt() {
  _k="$1"
  _v="$2"
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  case "$_k" in
    enabled) [ "$_v" = "1" ] && ENABLED=1 || ENABLED=0 ;;
    auto_speaker) [ "$_v" = "1" ] && AUTO_SPEAKER=1 || AUTO_SPEAKER=0 ;;
    autostart) [ "$_v" = "1" ] && AUTO_START=1 || AUTO_START=0 ;;
    mbc) [ "$_v" = "1" ] && MBC_ENABLED=1 || MBC_ENABLED=0 ;;
    limiter) [ "$_v" = "1" ] && LIMITER_ENABLED=1 || LIMITER_ENABLED=0 ;;
    night_mode) [ "$_v" = "1" ] && NIGHT_MODE=1 || NIGHT_MODE=0 ;;
    dyn_loudness) [ "$_v" = "1" ] && DYN_LOUDNESS=1 || DYN_LOUDNESS=0 ;;
    scene_auto) [ "$_v" = "1" ] && SCENE_AUTO=1 || SCENE_AUTO=0 ;;
    posture_auto) [ "$_v" = "1" ] && POSTURE_AUTO=1 || POSTURE_AUTO=0 ;;
    loudness_enh) [ "$_v" = "1" ] && LOUDNESS_ENH=1 || LOUDNESS_ENH=0 ;;
    loudness_mb)
      if ! is_int_range "$_v" 0 600; then
        release_lock
        trap - EXIT INT TERM
        echo "ERR:bad_args"
        return 1
      fi
      LOUDNESS_MB="$_v"
      ;;
    *)
      release_lock
      trap - EXIT INT TERM
      echo "ERR:unknown_opt"
      return 1
      ;;
  esac
  save_conf
  release_lock
  trap - EXIT INT TERM
  log_msg "OPT: $_k=$_v"
  echo "OK:opt:$_k=$_v"
}

read_state_key() {
  [ -f "$STATEFILE" ] || return 0
  awk -F= -v k="$1" '$1==k {sub(/^[^=]*=/,""); print; exit}' "$STATEFILE" 2>/dev/null | tr -d '\r\n'
}

cmd_status_ui() {
  load_conf
  _pid="$(get_alive_pid)"
  _running=0
  _rss_mb="0.0"
  _engine="Stopped"
  _route="unknown"
  _active=0
  _vol_idx="-1"
  _vol_max="150"
  _dyn_gain="0.0"
  _morph="0.00"
  _eff_lmb="0"
  _le_ready="0"
  _scene="default"
  _scene_src="none"
  _app_pkg=""
  _posture="folded"
  _rot="0"
  _screen_on="1"
  _playing="0"
  _power_mode="stopped"
  _err=""
  if [ -n "$_pid" ]; then
    _running=1
    _rss_kb="$(awk '/^VmRSS:/{print $2}' "/proc/$_pid/status" 2>/dev/null)"
    [ -z "$_rss_kb" ] && _rss_kb=0
    _rss_mb="$(awk -v k="$_rss_kb" 'BEGIN{printf "%.1f", k/1024}')"
    _engine="$(read_state_key engine)"
    _route="$(read_state_key route)"
    _active="$(read_state_key effect_active)"
    _vol_idx="$(read_state_key vol_idx)"
    _vol_max="$(read_state_key vol_max)"
    _dyn_gain="$(read_state_key dyn_gain)"
    _morph="$(read_state_key morph)"
    _eff_lmb="$(read_state_key eff_loudness_mb)"
    _le_ready="$(read_state_key le_ready)"
    _scene="$(read_state_key scene)"
    _scene_src="$(read_state_key scene_src)"
    _app_pkg="$(read_state_key app_pkg)"
    _posture="$(read_state_key posture)"
    _rot="$(read_state_key rot)"
    _screen_on="$(read_state_key screen_on)"
    _playing="$(read_state_key playing)"
    _power_mode="$(read_state_key power_mode)"
    _err="$(read_state_key err)"
    [ -z "$_engine" ] && _engine="Initializing"
    [ -z "$_route" ] && _route="unknown"
    [ -z "$_active" ] && _active=0
    [ -z "$_vol_idx" ] && _vol_idx="-1"
    [ -z "$_vol_max" ] && _vol_max="150"
    [ -z "$_dyn_gain" ] && _dyn_gain="0.0"
    [ -z "$_morph" ] && _morph="0.00"
    [ -z "$_eff_lmb" ] && _eff_lmb="0"
    [ -z "$_le_ready" ] && _le_ready="0"
    [ -z "$_scene" ] && _scene="default"
    [ -z "$_scene_src" ] && _scene_src="none"
    [ -z "$_posture" ] && _posture="folded"
    [ -z "$_rot" ] && _rot="0"
    [ -z "$_screen_on" ] && _screen_on="1"
    [ -z "$_playing" ] && _playing="0"
    [ -z "$_power_mode" ] && _power_mode="idle"
  fi

  printf 'running=%s;;pid=%s;;rss_mb=%s;;engine=%s;;route=%s;;effect_active=%s;;enabled=%s;;auto_speaker=%s;;autostart=%s;;mbc=%s;;limiter=%s;;night_mode=%s;;dyn_loudness=%s;;scene_auto=%s;;posture_auto=%s;;loudness_enh=%s;;loudness_mb=%s;;preset=%s;;input_gain=%s;;bands=%s;;vol_idx=%s;;vol_max=%s;;dyn_gain=%s;;morph=%s;;eff_loudness_mb=%s;;le_ready=%s;;scene=%s;;scene_src=%s;;app_pkg=%s;;posture=%s;;rot=%s;;screen_on=%s;;playing=%s;;power_mode=%s;;err=%s\n' \
    "$_running" "${_pid:-0}" "$_rss_mb" "$_engine" "$_route" "$_active" \
    "$ENABLED" "$AUTO_SPEAKER" "$AUTO_START" "$MBC_ENABLED" "$LIMITER_ENABLED" "$NIGHT_MODE" \
    "$DYN_LOUDNESS" "$SCENE_AUTO" "$POSTURE_AUTO" "$LOUDNESS_ENH" "$LOUDNESS_MB" \
    "$PRESET" "$INPUT_GAIN" "$BANDS" \
    "$_vol_idx" "$_vol_max" "$_dyn_gain" "$_morph" "$_eff_lmb" "$_le_ready" \
    "$_scene" "$_scene_src" "$_app_pkg" "$_posture" "$_rot" \
    "$_screen_on" "$_playing" "$_power_mode" "$_err"
}

cmd_status_human() {
  load_conf
  _pid="$(get_alive_pid)"
  echo "========================================"
  echo "  PD2303 扬声器专属均衡器 (v1.5.3)"
  echo "========================================"
  if [ -n "$_pid" ]; then
    _oom="$(cat "/proc/$_pid/oom_score_adj" 2>/dev/null | tr -d '\r\n')"
    echo "运行状态 : 运行中 (PID=$_pid, OOM=${_oom:-?})"
    echo "音频引擎 : $(read_state_key engine)"
    echo "通道状态 : $(read_state_key route) (effect_active=$(read_state_key effect_active))"
    echo "节能状态 : $(read_state_key power_mode) (screen=$(read_state_key screen_on), playing=$(read_state_key playing))"
    echo "当前预设 : $PRESET (前置增益=${INPUT_GAIN}dB)"
    echo "场景姿态 : $(read_state_key scene) / $(read_state_key posture) $(read_state_key rot)°"
    _e="$(read_state_key err)"
    [ -n "$_e" ] && echo "异常信息 : $_e"
  else
    echo "运行状态 : 已停止 (原厂直通)"
    echo "当前预设 : $PRESET (ENABLED=$ENABLED, AUTO_START=$AUTO_START)"
  fi
}

cmd_log_ui() {
  ensure_dirs
  trim_log "$CTL_LOG"
  trim_log "$DAEMON_LOG"
  _ctl="$(tail -n 20 "$CTL_LOG" 2>/dev/null | tr '\r' ' ' | awk '{printf "%s||", $0}')"
  _dae="$(tail -n 30 "$DAEMON_LOG" 2>/dev/null | tr '\r' ' ' | awk '{printf "%s||", $0}')"
  printf 'CTL:%s###DAEMON:%s\n' "$_ctl" "$_dae"
}

case "$1" in
  start) cmd_start ;;
  stop) cmd_stop ;;
  restart) cmd_restart ;;
  revert) cmd_revert ;;
  apply_preset) cmd_apply_preset "$2" ;;
  set_eq) cmd_set_eq "$2" "$3" "$4" "$5" "$6" ;;
  set_opt) cmd_set_opt "$2" "$3" ;;
  status_ui|status) cmd_status_ui ;;
  status_human) cmd_status_human ;;
  log_ui|logs) cmd_log_ui ;;
  *) echo "Usage: $0 {start|stop|restart|revert|apply_preset|set_eq|set_opt|status_ui|status_human|log_ui}"; exit 1 ;;
esac
