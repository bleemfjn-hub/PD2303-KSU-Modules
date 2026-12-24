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

# PD2303 Mihomo Control Plane v1.3.0 (CLI & KSU WebUI Backend)
# Strictly single-line output for all *_ui endpoints (ksu.exec safe)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODDIR="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/common.sh"

TPROXY_SH="$SCRIPT_DIR/tproxy.sh"
MERGE_SH="$SCRIPT_DIR/config_merge.sh"
NETWATCH_SH="$SCRIPT_DIR/netwatch.sh"

json_esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n\t' '   '
}

# Migrate legacy airport.yaml + SUB_URL into per-profile metadata once
migrate_legacy_meta() {
  ensure_dirs
  if [ -f "$PROFDIR/$SUB_NAME" ] && [ ! -f "$METADIR/$SUB_NAME.meta" ] && [ -n "$SUB_URL" ]; then
    _def_name="${SUB_NAME%.yaml}"
    _def_name="${_def_name%.yml}"
    _ts="$(date '+%m-%d %H:%M' 2>/dev/null)"
    printf '%s\n%s\n%s\n' "$_def_name" "$SUB_URL" "$_ts" > "$METADIR/$SUB_NAME.meta"
  fi
}

get_profile_meta_line() {
  _mf="$1"
  _mln="$2"
  [ -f "$METADIR/$_mf.meta" ] || return 1
  sed -n "${_mln}p" "$METADIR/$_mf.meta" 2>/dev/null | tr -d '\r\n'
}

get_profile_display_name() {
  _df="$1"
  _dn="$(get_profile_meta_line "$_df" 1)"
  if [ -n "$_dn" ]; then
    printf '%s' "$_dn"
  else
    _dn="${_df%.yaml}"
    _dn="${_dn%.yml}"
    printf '%s' "$_dn"
  fi
}

validate_sub_yaml() {
  _vf="$1"
  [ -s "$_vf" ] || return 1
  if head -n 5 "$_vf" 2>/dev/null | grep -Eiq '<!doctype|<html'; then
    return 1
  fi
  grep -Eq '^[[:space:]]*(proxies|proxy-providers)[[:space:]]*:' "$_vf" 2>/dev/null
}

find_busybox_setuidgid() {
  for _cand in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox "$(command -v busybox 2>/dev/null)"; do
    if [ -n "$_cand" ] && [ -x "$_cand" ]; then
      if "$_cand" --list 2>/dev/null | grep -qx 'setuidgid'; then
        printf '%s' "$_cand"
        return 0
      fi
    fi
  done
  return 1
}

is_vpn_conflict() {
  if ip link show tun0 >/dev/null 2>&1; then
    return 0
  fi
  if ps -A -o ARGS 2>/dev/null | grep -q '[c]om.github.metacubex.clash.meta:background'; then
    return 0
  fi
  return 1
}

stop_watchdog() {
  if [ -f "$WATCHDOG_STAMP" ]; then
    _wpid="$(cat "$WATCHDOG_STAMP" 2>/dev/null | tr -d ' \r\n')"
    case "$_wpid" in
      ''|*[!0-9]*) ;;
      *) [ -d "/proc/$_wpid" ] && kill "$_wpid" 2>/dev/null ;;
    esac
    rm -f "$WATCHDOG_STAMP"
  fi
}

start_netwatch() {
  [ "${NETWATCH_AUTO:-1}" = "1" ] || return 0
  [ -f "$NETWATCH_SH" ] || return 0
  if [ -n "$(is_netwatch_alive)" ]; then
    return 0
  fi
  nohup sh "$NETWATCH_SH" >/dev/null 2>&1 &
  return 0
}

stop_netwatch() {
  _np="$(is_netwatch_alive)"
  if [ -n "$_np" ]; then
    kill "$_np" 2>/dev/null
    _w=0
    while [ "$_w" -lt 10 ] && [ -d "/proc/$_np" ]; do
      sleep 0.1 2>/dev/null || sleep 1
      _w=$((_w + 1))
    done
    [ -d "/proc/$_np" ] && kill -9 "$_np" 2>/dev/null
  fi
  if [ -s "$RUNDIR/netwatch_mon.pid" ]; then
    _mp="$(cat "$RUNDIR/netwatch_mon.pid" 2>/dev/null | tr -d ' \r\n')"
    case "$_mp" in
      ''|*[!0-9]*) ;;
      *)
        for _cp in $(ps -A -o PID,PPID 2>/dev/null | awk -v p="$_mp" '$2==p {print $1}'); do
          kill "$_cp" 2>/dev/null
        done
        kill "$_mp" 2>/dev/null
        ;;
    esac
    rm -f "$RUNDIR/netwatch_mon.pid"
  fi
  rm -f "$NETWATCH_PID"
}

get_mihomo_version() {
  _bsz="$(wc -c < "$MIHOMO_BIN" 2>/dev/null | tr -d ' \r\n')"
  if [ -n "$_bsz" ] && [ -f "$VER_CACHE" ]; then
    _c_sz="$(sed -n '1p' "$VER_CACHE" 2>/dev/null | tr -d '\r\n')"
    _c_ver="$(sed -n '2p' "$VER_CACHE" 2>/dev/null | tr -d '\r\n')"
    if [ "$_c_sz" = "$_bsz" ] && [ -n "$_c_ver" ]; then
      printf '%s' "$_c_ver"
      return 0
    fi
  fi
  _ver="$("$MIHOMO_BIN" -v 2>/dev/null | head -n 1 | awk '{print $3}')"
  [ -z "$_ver" ] && _ver="unknown"
  if [ -n "$_bsz" ]; then
    printf '%s\n%s\n' "$_bsz" "$_ver" > "$VER_CACHE" 2>/dev/null
  fi
  printf '%s' "$_ver"
}

kill_stray_mihomo() {
  _pids="$(ps -A -o PID,ARGS 2>/dev/null | awk -v bin="$MIHOMO_BIN" -v dd="$DATADIR" '
    $0 ~ /awk/ { next }
    index($0, bin) > 0 || (index($0, "mihomo") > 0 && index($0, dd) > 0) { print $1 }
  ')"
  for p in $_pids; do
    kill "$p" 2>/dev/null
  done
  [ -n "$_pids" ] && { sleep 0.3 2>/dev/null || sleep 1; }
  _pids2="$(ps -A -o PID,ARGS 2>/dev/null | awk -v bin="$MIHOMO_BIN" -v dd="$DATADIR" '
    $0 ~ /awk/ { next }
    index($0, bin) > 0 || (index($0, "mihomo") > 0 && index($0, dd) > 0) { print $1 }
  ')"
  for p in $_pids2; do
    kill -9 "$p" 2>/dev/null
  done
}

do_stop_unlocked() {
  _keep_nw="${1:-0}"
  _pid="$(get_alive_pid)"
  clear_stamp
  stop_watchdog
  [ "$_keep_nw" = "1" ] || stop_netwatch
  sh "$TPROXY_SH" stop >/dev/null 2>&1
  if [ -n "$_pid" ]; then
    kill "$_pid" 2>/dev/null
    _w=0
    while [ "$_w" -lt 15 ] && [ -d "/proc/$_pid" ]; do
      sleep 0.1 2>/dev/null || sleep 1
      _w=$((_w + 1))
    done
    [ -d "/proc/$_pid" ] && kill -9 "$_pid" 2>/dev/null
  fi
  kill_stray_mihomo
  log_msg "STOP: mihomo stopped & TPROXY rules cleaned"
  return 0
}

# Clear 'fixed' pins on url-test / fallback groups via mihomo REST API (UTF-8 safe).
unfix_auto_groups() {
  _i=0
  while [ "$_i" -lt 20 ]; do
    curl -s -m 2 -o /dev/null "http://127.0.0.1:$CTRL_PORT/version" && break
    sleep 1; _i=$((_i + 1))
  done
  [ "$_i" -lt 20 ] || return 1
  awk '
    { sub(/\r$/, "") }
    /^- name:/ {
      n = $0
      sub(/^- name:[ \t]*/, "", n)
      gsub(/^["\047]|["\047]$/, "", n)
      next_is = n
      next
    }
    /^[ \t]+type:[ \t]*(url-test|fallback)[ \t]*$/ {
      if (next_is != "") { print next_is; next_is = "" }
      next
    }
    /^[ \t]+type:[ \t]*/ {
      next_is = ""
    }
  ' "$RUNTIME_CFG" 2>/dev/null | while IFS= read -r _g; do
    [ -n "$_g" ] || continue
    _enc="$(urlencode "$_g")"
    curl -s -m 3 -o /dev/null -X DELETE "http://127.0.0.1:$CTRL_PORT/proxies/$_enc"
  done
  log_msg "UNFIX: cleared fixed pins on auto groups"
}

do_start_unlocked() {
  _skip_stop=0
  [ "$1" = "--skip-stop" ] && _skip_stop=1

  load_conf
  migrate_legacy_meta
  if [ ! -x "$MIHOMO_BIN" ]; then
    chmod 0755 "$MIHOMO_BIN" 2>/dev/null
  fi
  if [ ! -x "$MIHOMO_BIN" ]; then
    log_msg "ERR: mihomo binary not executable: $MIHOMO_BIN"
    echo "ERR:mihomo_missing"
    return 1
  fi

  # Auto-pick first yaml if ACTIVE_PROFILE does not exist
  if [ ! -s "$PROFDIR/$ACTIVE_PROFILE" ]; then
    _first="$(ls "$PROFDIR"/*.yaml "$PROFDIR"/*.yml 2>/dev/null | head -n 1)"
    if [ -n "$_first" ] && [ -s "$_first" ]; then
      ACTIVE_PROFILE="$(basename "$_first")"
      save_conf
    else
      log_msg "ERR: no profile found in $PROFDIR"
      echo "ERR:no_profile"
      return 1
    fi
  fi

  # Check if already alive (anti-stacking)
  _alive="$(get_alive_pid)"
  if [ -n "$_alive" ]; then
    log_msg "INFO: mihomo already alive (pid=$_alive), refreshing TPROXY"
    sh "$TPROXY_SH" start || {
      log_msg "ERR: tproxy start failed"
      echo "ERR:tproxy_failed"
      return 1
    }
    start_netwatch
    echo "OK:already_running:$_alive"
    return 0
  fi

  # Block start if another VPN (e.g. Clash Meta App tun0) is active to prevent routing deadlock
  if is_vpn_conflict; then
    log_msg "ERR: active VPN / Clash Meta detected (tun0), refusing to stack TPROXY"
    echo "ERR:vpn_conflict"
    return 1
  fi

  # Require busybox with setuidgid; running as gid=0 without routing-mark causes instant TPROXY loop
  _bb="$(find_busybox_setuidgid)"
  if [ -z "$_bb" ]; then
    log_msg "ERR: busybox with setuidgid not found; aborting to prevent TPROXY loop"
    echo "ERR:busybox_missing"
    return 1
  fi

  # Clean any stale processes or rules before starting (skipped when called right after stop)
  if [ "$_skip_stop" -eq 0 ]; then
    do_stop_unlocked 1 >/dev/null 2>&1
  fi

  # Copy bundled geoip-lite.metadb if missing in DATADIR
  if [ ! -f "$DATADIR/geoip.metadb" ] && [ -f "$MODDIR/geo/geoip.metadb" ]; then
    cp "$MODDIR/geo/geoip.metadb" "$DATADIR/geoip.metadb" 2>/dev/null
  fi

  # Build runtime config overlay
  if ! sh "$MERGE_SH"; then
    echo "ERR:config_merge_failed"
    return 1
  fi

  # Dry-run validate config before touching iptables
  trim_log "$MIHOMO_LOG"
  if ! SAFE_PATHS="$UI_DIR" "$MIHOMO_BIN" -t -d "$DATADIR" -f "$RUNTIME_CFG" >> "$MIHOMO_LOG" 2>&1; then
    log_msg "ERR: mihomo config validation failed (see mihomo.log)"
    echo "ERR:config_invalid"
    return 1
  fi

  # Launch mihomo under dedicated GID 3005 wrapped in a zero-CPU blocking wait crash watchdog
  _mpid_file="$RUNDIR/mihomo.pid"
  rm -f "$_mpid_file"
  nohup sh -c '
    _bb="$1"; _gid="$2"; _bin="$3"; _dd="$4"; _cfg="$5"; _log="$6"
    _ui="$7"; _gc="$8"; _mem="$9"; _pf="${10}"; _sf="${11}"; _tp="${12}"; _cl="${13}"
    SAFE_PATHS="$_ui" GOGC="$_gc" GOMEMLIMIT="$_mem" TZ="Asia/Shanghai" \
      "$_bb" setuidgid "0:$_gid" "$_bin" -d "$_dd" -f "$_cfg" >> "$_log" 2>&1 &
    _mpid=$!
    printf "%s\n" "$_mpid" > "$_pf"
    wait "$_mpid"
    _rc=$?
    # If stamp still points to this PID, mihomo crashed unexpectedly -> immediately clean TPROXY
    if [ -f "$_sf" ]; then
      _st="$(cat "$_sf" 2>/dev/null | tr -d "\r\n")"
      _sr="${_st#*:}"
      _sp="${_sr%%:*}"
      if [ "$_sp" = "$_mpid" ]; then
        rm -f "$_sf"
        sh "$_tp" stop >/dev/null 2>&1
        _ts="$(date "+%m-%d %H:%M:%S" 2>/dev/null)"
        printf "[%s] WATCHDOG: mihomo pid=%s exited unexpectedly (rc=%s), cleaned TPROXY rules\n" "$_ts" "$_mpid" "$_rc" >> "$_cl"
      fi
    fi
  ' _ "$_bb" "$MIHOMO_GID" "$MIHOMO_BIN" "$DATADIR" "$RUNTIME_CFG" "$MIHOMO_LOG" \
    "$UI_DIR" "$GOGC_VAL" "$MEM_LIMIT" "$_mpid_file" "$STAMPFILE" "$TPROXY_SH" "$CTL_LOG" >/dev/null 2>&1 &
  _wpid=$!
  printf '%s\n' "$_wpid" > "$WATCHDOG_STAMP"

  # Wait up to 1.5s for watchdog wrapper to record mihomo PID
  _pid=""
  _w=0
  while [ "$_w" -lt 15 ]; do
    if [ -s "$_mpid_file" ]; then
      _pid="$(cat "$_mpid_file" 2>/dev/null | tr -d ' \r\n')"
      [ -n "$_pid" ] && break
    fi
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
  done
  if [ -z "$_pid" ]; then
    stop_watchdog
    log_msg "ERR: failed to capture mihomo PID"
    echo "ERR:start_failed"
    return 1
  fi

  # Wait up to 3s for TPROXY port to listen
  _ok=0
  _i=0
  while [ "$_i" -lt 30 ]; do
    if [ ! -d "/proc/$_pid" ]; then
      break
    fi
    if ss -lnt 2>/dev/null | grep -q ":$TPROXY_PORT "; then
      _ok=1
      break
    fi
    sleep 0.1 2>/dev/null || sleep 1
    _i=$((_i + 1))
  done

  if [ "$_ok" -ne 1 ]; then
    clear_stamp
    stop_watchdog
    kill -9 "$_pid" 2>/dev/null
    log_msg "ERR: mihomo failed to bind port $TPROXY_PORT"
    echo "ERR:bind_timeout"
    return 1
  fi

  # Apply OOM protection (-500)
  printf '%s' "$OOM_ADJ" > "/proc/$_pid/oom_score_adj" 2>/dev/null
  write_stamp "$_pid"

  # Apply TPROXY rules
  if ! sh "$TPROXY_SH" start; then
    do_stop_unlocked >/dev/null 2>&1
    log_msg "ERR: TPROXY rules failed, rolled back"
    echo "ERR:tproxy_failed"
    return 1
  fi

  log_msg "START: pid=$_pid profile=$ACTIVE_PROFILE mode=$PROXY_MODE ipv6=$IPV6_MODE quic=$BLOCK_QUIC oom=$OOM_ADJ"
  ( unfix_auto_groups >/dev/null 2>&1 & ) &
  start_netwatch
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
  do_stop_unlocked 0
  release_lock
  trap - EXIT INT TERM
  echo "OK:stopped"
  return 0
}

cmd_cleanup() {
  clear_stamp
  stop_watchdog
  stop_netwatch
  sh "$TPROXY_SH" stop >/dev/null 2>&1
  kill_stray_mihomo
  rm -rf "$LOCKDIR" "$LOCKDIR.recover" 2>/dev/null
  log_msg "CLEANUP: emergency route & process cleanup done"
  echo "OK:cleaned"
  return 0
}

cmd_restart() {
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  do_stop_unlocked 1 >/dev/null 2>&1
  do_start_unlocked --skip-stop
  _rc=$?
  release_lock
  trap - EXIT INT TERM
  return $_rc
}

cmd_reload() {
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  _pid="$(get_alive_pid)"
  if [ -z "$_pid" ]; then
    do_start_unlocked
    _rc=$?
    release_lock
    trap - EXIT INT TERM
    return $_rc
  fi
  if ! sh "$MERGE_SH"; then
    release_lock
    trap - EXIT INT TERM
    echo "ERR:config_merge_failed"
    return 1
  fi
  if ! SAFE_PATHS="$UI_DIR" "$MIHOMO_BIN" -t -d "$DATADIR" -f "$RUNTIME_CFG" >> "$MIHOMO_LOG" 2>&1; then
    release_lock
    trap - EXIT INT TERM
    log_msg "ERR: reload validation failed"
    echo "ERR:config_invalid"
    return 1
  fi
  _res="$(curl -s -o /dev/null -w '%{http_code}' -X PUT "http://127.0.0.1:$CTRL_PORT/configs?force=true" \
    -H 'Content-Type: application/json' \
    -d "{\"path\":\"$RUNTIME_CFG\"}" 2>/dev/null)"
  if [ "$_res" = "204" ] || [ "$_res" = "200" ]; then
    log_msg "RELOAD: hot-reloaded profile=$ACTIVE_PROFILE"
    release_lock
    trap - EXIT INT TERM
    echo "OK:reloaded"
    return 0
  fi
  do_stop_unlocked 1 >/dev/null 2>&1
  do_start_unlocked --skip-stop
  _rc=$?
  release_lock
  trap - EXIT INT TERM
  return $_rc
}

cmd_set_mode() {
  _m="$1"
  case "$_m" in
    rule|global|direct) ;;
    *) echo "ERR:invalid_mode"; return 1 ;;
  esac
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  PROXY_MODE="$_m"
  save_conf
  _pid="$(get_alive_pid)"
  if [ -n "$_pid" ]; then
    curl -s -X PATCH "http://127.0.0.1:$CTRL_PORT/configs" \
      -H 'Content-Type: application/json' \
      -d "{\"mode\":\"$_m\"}" >/dev/null 2>&1
  fi
  release_lock
  trap - EXIT INT TERM
  log_msg "MODE: switched to $_m"
  echo "OK:mode:$_m"
}

cmd_set_ipv6() {
  _v="$1"
  case "$_v" in
    off|tproxy) ;;
    *) echo "ERR:invalid_ipv6"; return 1 ;;
  esac
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  IPV6_MODE="$_v"
  save_conf
  _pid="$(get_alive_pid)"
  if [ -n "$_pid" ]; then
    do_stop_unlocked 1 >/dev/null 2>&1
    do_start_unlocked --skip-stop >/dev/null 2>&1
  fi
  release_lock
  trap - EXIT INT TERM
  log_msg "IPV6: switched to $_v"
  echo "OK:ipv6:$_v"
}

cmd_set_quic() {
  _v="$1"
  [ "$_v" = "1" ] && _v=1 || _v=0
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  BLOCK_QUIC=$_v
  save_conf
  if [ -n "$(get_alive_pid)" ]; then
    sh "$TPROXY_SH" start >/dev/null 2>&1
  fi
  release_lock
  trap - EXIT INT TERM
  log_msg "QUIC: block set to $_v"
  echo "OK:quic:$_v"
}

cmd_set_netwatch() {
  _v="$1"
  [ "$_v" = "1" ] && _v=1 || _v=0
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  NETWATCH_AUTO=$_v
  save_conf
  if [ "$_v" = "1" ] && [ -n "$(get_alive_pid)" ]; then
    start_netwatch
  elif [ "$_v" = "0" ]; then
    stop_netwatch
  fi
  release_lock
  trap - EXIT INT TERM
  log_msg "NETWATCH: auto set to $_v"
  echo "OK:netwatch:$_v"
}

cmd_set_autostart() {
  _v="$1"
  [ "$_v" = "1" ] && _v=1 || _v=0
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  AUTO_START=$_v
  save_conf
  release_lock
  trap - EXIT INT TERM
  log_msg "AUTO_START: set to $_v"
  echo "OK:autostart:$_v"
}

cmd_use_profile() {
  _file="$(basename "$1" 2>/dev/null)"
  if [ -z "$_file" ] || [ ! -s "$PROFDIR/$_file" ]; then
    echo "ERR:profile_not_found"
    return 1
  fi
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  ACTIVE_PROFILE="$_file"
  save_conf
  _pid="$(get_alive_pid)"
  release_lock
  trap - EXIT INT TERM
  if [ -n "$_pid" ]; then
    cmd_reload
    return $?
  fi
  log_msg "PROFILE: selected $_file"
  echo "OK:profile:$_file"
}

cmd_add_profile() {
  load_conf
  migrate_legacy_meta
  _aname="$(printf '%s' "$1" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  _aurl="$(printf '%s' "$2" | tr -d '\r\n ')"
  if [ -z "$_aurl" ]; then
    echo "ERR:empty_url"
    return 1
  fi
  [ -z "$_aname" ] && _aname="订阅_$(date '+%H%M')"

  _afile="p_$(date '+%s').yaml"
  while [ -e "$PROFDIR/$_afile" ]; do
    sleep 1
    _afile="p_$(date '+%s').yaml"
  done

  _atmp="$PROFDIR/$_afile.dl"
  if ! curl -fsSL --connect-timeout 10 --max-time 30 -A "clash-verge/v1.7.7" "$_aurl" -o "$_atmp" 2>/dev/null; then
    rm -f "$_atmp"
    log_msg "ERR: add_profile download failed ($_aname)"
    echo "ERR:download_failed"
    return 1
  fi
  if ! validate_sub_yaml "$_atmp"; then
    rm -f "$_atmp"
    log_msg "ERR: downloaded content is not valid Clash YAML ($_aname)"
    echo "ERR:invalid_yaml"
    return 1
  fi

  acquire_lock || { rm -f "$_atmp"; echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  mv -f "$_atmp" "$PROFDIR/$_afile"
  _ats="$(date '+%m-%d %H:%M' 2>/dev/null)"
  printf '%s\n%s\n%s\n' "$_aname" "$_aurl" "$_ats" > "$METADIR/$_afile.meta"
  ACTIVE_PROFILE="$_afile"
  save_conf
  release_lock
  trap - EXIT INT TERM
  log_msg "PROFILE: added $_aname ($_afile)"

  if [ -n "$(get_alive_pid)" ]; then
    cmd_reload >/dev/null 2>&1
  fi
  echo "OK:added:$_afile"
}

cmd_update_profile() {
  load_conf
  migrate_legacy_meta
  _ufile="$(basename "$1" 2>/dev/null)"
  if [ -z "$_ufile" ] || [ ! -f "$PROFDIR/$_ufile" ]; then
    echo "ERR:profile_not_found"
    return 1
  fi
  _uurl="$(get_profile_meta_line "$_ufile" 2)"
  if [ -z "$_uurl" ]; then
    echo "ERR:no_sub_url"
    return 1
  fi
  _uname="$(get_profile_display_name "$_ufile")"

  _utmp="$PROFDIR/$_ufile.dl"
  if ! curl -fsSL --connect-timeout 10 --max-time 30 -A "clash-verge/v1.7.7" "$_uurl" -o "$_utmp" 2>/dev/null; then
    rm -f "$_utmp"
    log_msg "ERR: update_profile download failed ($_uname)"
    echo "ERR:download_failed"
    return 1
  fi
  if ! validate_sub_yaml "$_utmp"; then
    rm -f "$_utmp"
    log_msg "ERR: updated content invalid YAML, kept old ($_uname)"
    echo "ERR:invalid_yaml"
    return 1
  fi

  mv -f "$_utmp" "$PROFDIR/$_ufile"
  _uts="$(date '+%m-%d %H:%M' 2>/dev/null)"
  printf '%s\n%s\n%s\n' "$_uname" "$_uurl" "$_uts" > "$METADIR/$_ufile.meta"
  log_msg "PROFILE: updated $_uname ($_ufile)"

  if [ "$ACTIVE_PROFILE" = "$_ufile" ] && [ -n "$(get_alive_pid)" ]; then
    cmd_reload >/dev/null 2>&1
  fi
  echo "OK:updated:$_ufile"
}

cmd_rename_profile() {
  load_conf
  migrate_legacy_meta
  _file="$(basename "$1" 2>/dev/null)"
  _new="$(printf '%s' "$2" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  if [ -z "$_file" ] || [ ! -f "$PROFDIR/$_file" ] || [ -z "$_new" ]; then
    echo "ERR:invalid_args"
    return 1
  fi
  _url="$(get_profile_meta_line "$_file" 2)"
  _ts="$(get_profile_meta_line "$_file" 3)"
  [ -z "$_ts" ] && _ts="$(date '+%m-%d %H:%M' 2>/dev/null)"
  printf '%s\n%s\n%s\n' "$_new" "$_url" "$_ts" > "$METADIR/$_file.meta"
  log_msg "PROFILE: renamed $_file -> $_new"
  echo "OK:renamed"
}

cmd_delete_profile() {
  acquire_lock || { echo "ERR:lock_busy"; return 1; }
  trap 'release_lock' EXIT INT TERM
  load_conf
  migrate_legacy_meta
  _file="$(basename "$1" 2>/dev/null)"
  if [ -z "$_file" ] || [ ! -f "$PROFDIR/$_file" ]; then
    release_lock
    trap - EXIT INT TERM
    echo "ERR:profile_not_found"
    return 1
  fi
  _cnt=0
  for f in "$PROFDIR"/*.yaml "$PROFDIR"/*.yml; do
    [ -f "$f" ] && _cnt=$((_cnt + 1))
  done
  if [ "$_cnt" -le 1 ] && [ -n "$(get_alive_pid)" ]; then
    release_lock
    trap - EXIT INT TERM
    echo "ERR:last_active_profile"
    return 1
  fi

  rm -f "$PROFDIR/$_file" "$METADIR/$_file.meta"
  log_msg "PROFILE: deleted $_file"

  _need_reload=0
  if [ "$ACTIVE_PROFILE" = "$_file" ]; then
    _next="$(ls "$PROFDIR"/*.yaml "$PROFDIR"/*.yml 2>/dev/null | head -n 1)"
    if [ -n "$_next" ]; then
      ACTIVE_PROFILE="$(basename "$_next")"
      save_conf
      [ -n "$(get_alive_pid)" ] && _need_reload=1
    else
      ACTIVE_PROFILE="self.yaml"
      save_conf
    fi
  fi
  release_lock
  trap - EXIT INT TERM
  [ "$_need_reload" -eq 1 ] && cmd_reload >/dev/null 2>&1
  echo "OK:deleted"
}

cmd_profiles_ui() {
  load_conf
  migrate_legacy_meta
  _out="["
  _first=1
  for f in "$PROFDIR"/*.yaml "$PROFDIR"/*.yml; do
    [ -f "$f" ] || continue
    _bn="$(basename "$f")"
    _name="$(get_profile_display_name "$_bn")"
    _url="$(get_profile_meta_line "$_bn" 2)"
    _upd="$(get_profile_meta_line "$_bn" 3)"
    [ -z "$_upd" ] && _upd="本地文件"
    _has_url=0
    [ -n "$_url" ] && _has_url=1
    _bytes="$(wc -c < "$f" 2>/dev/null | tr -d ' \r\n')"
    [ -z "$_bytes" ] && _bytes=0
    _kb=$(( (_bytes + 1023) / 1024 ))
    _act=0
    [ "$_bn" = "$ACTIVE_PROFILE" ] && _act=1

    _jf="$(json_esc "$_bn")"
    _jn="$(json_esc "$_name")"
    _ju="$(json_esc "$_upd")"
    [ "$_first" -eq 0 ] && _out="${_out},"
    _out="${_out}{\"file\":\"$_jf\",\"name\":\"$_jn\",\"has_url\":$_has_url,\"size_kb\":$_kb,\"updated\":\"$_ju\",\"active\":$_act}"
    _first=0
  done
  printf '%s]\n' "$_out"
}

cmd_open_dash() {
  load_conf
  am start -a android.intent.action.VIEW -d "http://127.0.0.1:$CTRL_PORT/ui/" >/dev/null 2>&1
  echo "OK:opened"
}

cmd_kill_clash_app() {
  am force-stop com.github.metacubex.clash.meta >/dev/null 2>&1
  _w=0
  while [ "$_w" -lt 20 ] && ip link show tun0 >/dev/null 2>&1; do
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
  done
  log_msg "CLASH_APP: force-stopped com.github.metacubex.clash.meta"
  echo "OK:clash_stopped"
}

cmd_ping_ui() {
  _pr="$(curl -s -o /dev/null -w '%{http_code}:%{time_total}' --max-time 6 https://www.gstatic.com/generate_204 2>/dev/null)"
  _cn="$(curl -s -o /dev/null -w '%{http_code}:%{time_total}' --max-time 5 https://www.baidu.com 2>/dev/null)"
  _pcode="${_pr%%:*}"
  _pt="${_pr#*:}"
  _ccode="${_cn%%:*}"
  _ct="${_cn#*:}"
  _pms="$(awk -v t="${_pt:-0}" 'BEGIN{printf "%d", t*1000}')"
  _cms="$(awk -v t="${_ct:-0}" 'BEGIN{printf "%d", t*1000}')"
  printf 'proxy_code=%s;;proxy_ms=%s;;cn_code=%s;;cn_ms=%s\n' "${_pcode:-0}" "${_pms:-0}" "${_ccode:-0}" "${_cms:-0}"
}

cmd_proxies_ui() {
  load_conf
  _pid="$(get_alive_pid)"
  if [ -z "$_pid" ]; then
    echo '{"proxies":{}}'
    return 0
  fi
  curl -s --max-time 3 "http://127.0.0.1:$CTRL_PORT/proxies" 2>/dev/null | tr -d '\r\n'
  printf '\n'
}

cmd_status_ui() {
  load_conf
  migrate_legacy_meta
  _pid="$(get_alive_pid)"
  _running=0
  _rss_mb="0.0"
  _pss_mb="0.0"
  _oom="--"
  _threads="0"
  if [ -n "$_pid" ]; then
    _running=1
    _oom="$(cat "/proc/$_pid/oom_score_adj" 2>/dev/null | tr -d ' \r\n')"
    _rss_kb="$(awk '/^VmRSS:/{print $2}' "/proc/$_pid/status" 2>/dev/null)"
    _threads="$(awk '/^Threads:/{print $2}' "/proc/$_pid/status" 2>/dev/null)"
    _pss_kb="$(awk '/^Pss:/{print $2}' "/proc/$_pid/smaps_rollup" 2>/dev/null)"
    [ -z "$_rss_kb" ] && _rss_kb=0
    [ -z "$_pss_kb" ] && _pss_kb=$_rss_kb
    _rss_mb="$(awk -v k="$_rss_kb" 'BEGIN{printf "%.1f", k/1024}')"
    _pss_mb="$(awk -v k="$_pss_kb" 'BEGIN{printf "%.1f", k/1024}')"
  fi

  _tp="$(sh "$TPROXY_SH" check 2>/dev/null)"
  _v4="$(printf '%s' "$_tp" | sed -n 's/.*v4=\([01]\).*/\1/p')"
  _v6="$(printf '%s' "$_tp" | sed -n 's/.*v6=\([01]\).*/\1/p')"
  _adb="$(printf '%s' "$_tp" | sed -n 's/.*adb=\([01]\).*/\1/p')"
  _quic_on="$(printf '%s' "$_tp" | sed -n 's/.*quic=\([01]\).*/\1/p')"
  _v6g="$(printf '%s' "$_tp" | sed -n 's/.*v6guard=\([01]\).*/\1/p')"
  _dot="$(printf '%s' "$_tp" | sed -n 's/.*dot=\([01]\).*/\1/p')"
  [ -z "$_v4" ] && _v4=0
  [ -z "$_v6" ] && _v6=0
  [ -z "$_adb" ] && _adb=0
  [ -z "$_quic_on" ] && _quic_on=0
  [ -z "$_v6g" ] && _v6g=0
  [ -z "$_dot" ] && _dot=0

  _nw_pid="$(is_netwatch_alive)"
  _nw_run=0
  [ -n "$_nw_pid" ] && _nw_run=1

  # Detect real conflict: Clash Meta VPN (:background) or tun0 is actually active
  _clash_app=0
  if ip link show tun0 >/dev/null 2>&1 || ps -A -o ARGS 2>/dev/null | grep -q '[c]om.github.metacubex.clash.meta:background'; then
    _clash_app=1
  fi

  _act_name="$(get_profile_display_name "$ACTIVE_PROFILE" | tr ';=' '  ')"
  _ver="$(get_mihomo_version)"

  _data_pct="$(df -P /data 2>/dev/null | tail -n 1 | awk '{print $5}' | tr -d '%')"
  [ -z "$_data_pct" ] && _data_pct="0"

  printf 'running=%s;;pid=%s;;rss_mb=%s;;pss_mb=%s;;oom=%s;;threads=%s;;mode=%s;;ipv6=%s;;autostart=%s;;quic=%s;;quic_on=%s;;netwatch=%s;;nw_run=%s;;nw_pid=%s;;v4=%s;;v6=%s;;v6guard=%s;;dot=%s;;adb=%s;;clash_app=%s;;active=%s;;active_name=%s;;ctrl_port=%s;;ver=%s;;data_pct=%s\n' \
    "$_running" "${_pid:-0}" "$_rss_mb" "$_pss_mb" "${_oom:---}" "${_threads:-0}" \
    "$PROXY_MODE" "$IPV6_MODE" "$AUTO_START" "$BLOCK_QUIC" "$_quic_on" "$NETWATCH_AUTO" "$_nw_run" "${_nw_pid:-0}" \
    "$_v4" "$_v6" "$_v6g" "$_dot" "$_adb" "$_clash_app" \
    "$ACTIVE_PROFILE" "$_act_name" "$CTRL_PORT" "$_ver" "$_data_pct"
}

cmd_log_ui() {
  ensure_dirs
  trim_log "$CTL_LOG"
  trim_log "$MIHOMO_LOG"
  _ctl="$(tail -n 25 "$CTL_LOG" 2>/dev/null | tr '\r' ' ' | awk '{printf "%s||", $0}')"
  _core="$(tail -n 20 "$MIHOMO_LOG" 2>/dev/null | tr '\r' ' ' | awk '{printf "%s||", $0}')"
  printf 'CTL:%s###CORE:%s\n' "$_ctl" "$_core"
}

case "$1" in
  start) cmd_start ;;
  stop) cmd_stop ;;
  restart) cmd_restart ;;
  reload) cmd_reload ;;
  cleanup) cmd_cleanup ;;
  status_ui|status) cmd_status_ui ;;
  log_ui|logs) cmd_log_ui ;;
  profiles_ui) cmd_profiles_ui ;;
  add_profile) cmd_add_profile "$2" "$3" ;;
  update_profile) cmd_update_profile "$2" ;;
  rename_profile) cmd_rename_profile "$2" "$3" ;;
  delete_profile) cmd_delete_profile "$2" ;;
  use_profile) cmd_use_profile "$2" ;;
  open_dash) cmd_open_dash ;;
  kill_clash_app) cmd_kill_clash_app ;;
  ping_ui) cmd_ping_ui ;;
  proxies_ui) cmd_proxies_ui ;;
  set_mode) cmd_set_mode "$2" ;;
  set_ipv6) cmd_set_ipv6 "$2" ;;
  set_quic) cmd_set_quic "$2" ;;
  set_netwatch) cmd_set_netwatch "$2" ;;
  set_autostart) cmd_set_autostart "$2" ;;
  *)
    echo "Usage: $0 {start|stop|restart|reload|cleanup|status_ui|log_ui|profiles_ui|add_profile|update_profile|rename_profile|delete_profile|use_profile|open_dash|ping_ui|proxies_ui|set_mode|set_ipv6|set_quic|set_netwatch|set_autostart}"
    exit 1
    ;;
esac
