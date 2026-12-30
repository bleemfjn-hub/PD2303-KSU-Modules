#!/system/bin/sh
# PD2303 Mihomo NetWatch v1.3.3 — 事件驱动瞬时切网自愈 + 规则完整性巡检 + 低功耗守护
# 架构：
# 1. Netlink 路由事件监听 (ip monitor route, 空闲 0% CPU)：Wi-Fi/5G 切换约 1.5s 内感知，
#    立即检查当前活动接口是否误入 IMS 绕过列表，自动清 stale Hysteria2/QUIC 连接并重测延迟。
# 2. 低频周期巡检 (120s)：校验 TPROXY/v6guard/ADB 规则完整性 (防止 Android netd 清空链)，
#    仅代理探活失败时才追探直连，大幅降低后台唤醒与电量消耗；故障确认后 10s 快检并分级自愈。

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODDIR="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/common.sh"

export PATH=/system/bin:/system/xbin:/vendor/bin:$PATH
CTL_SH="$SCRIPT_DIR/ctl.sh"
TPROXY_SH="$SCRIPT_DIR/tproxy.sh"
MON_PID_FILE="$RUNDIR/netwatch_mon.pid"
LAST_DEV_FILE="$RUNDIR/netwatch_last_dev"
LAST_HEAL_FILE="$RUNDIR/netwatch_last_heal"

ensure_dirs
detach_pid_from_app_cgroup "$$"
load_conf

if [ -s "$NETWATCH_PID" ]; then
  _op="$(cat "$NETWATCH_PID" 2>/dev/null | tr -d ' \r\n')"
  case "$_op" in
    ''|*[!0-9]*) ;;
    *)
      if [ -d "/proc/$_op" ] && tr '\0' ' ' < "/proc/$_op/cmdline" 2>/dev/null | grep -q 'netwatch'; then
        exit 0
      fi
      ;;
  esac
fi
printf '%s\n' "$$" > "$NETWATCH_PID"

stop_mon_child() {
  if [ -s "$MON_PID_FILE" ]; then
    _mpid="$(cat "$MON_PID_FILE" 2>/dev/null | tr -d ' \r\n')"
    case "$_mpid" in
      ''|*[!0-9]*) ;;
      *)
        # Kill ip monitor children first, then watcher subshell
        for _cp in $(ps -A -o PID,PPID,ARGS 2>/dev/null | awk -v p="$_mpid" '$2==p {print $1}'); do
          kill "$_cp" 2>/dev/null
        done
        kill "$_mpid" 2>/dev/null
        ;;
    esac
    rm -f "$MON_PID_FILE"
  fi
}

cleanup_self() {
  stop_mon_child
  rm -f "$NETWATCH_PID"
}
trap 'cleanup_self' EXIT INT TERM

ts() { date '+%m-%d %H:%M:%S' 2>/dev/null; }
netdev() { ip route get 223.5.5.5 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1; }

list_auto_groups() {
  [ -f "$RUNTIME_CFG" ] || return 0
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
  ' "$RUNTIME_CFG" 2>/dev/null
}

# Verify the active Internet interface is not accidentally in PD2303_OUT RETURN (IMS bypass)
check_active_dev_bypass() {
  _d="$1"
  [ -n "$_d" ] || return 0
  if iptables -w 5 -t mangle -S PD2303_OUT 2>/dev/null | grep -qE -- "-o ${_d}[[:space:]]+-j RETURN"; then
    printf '%s FIX active_dev=%s was bypassed in PD2303_OUT -> rebuilding TPROXY\n' "$(ts)" "$_d" >> "$NETWATCH_LOG"
    sh "$TPROXY_SH" start >/dev/null 2>&1
  fi
}

heal_connections() {
  _reason="$1"
  load_conf
  _api="http://127.0.0.1:$CTRL_PORT"
  # Drop stale sockets bound to the previous interface (fixes sendmsg: network is unreachable)
  curl -s -m 3 -o /dev/null -X DELETE "$_api/connections" 2>/dev/null
  # Trigger immediate delay re-check on auto groups in an isolated subshell
  # v1.3.1 fix: wait is strictly scoped to curl children and NEVER blocks on start_route_watcher
  _groups="$(list_auto_groups)"
  if [ -n "$_groups" ]; then
    printf '%s\n' "$_groups" | {
      while IFS= read -r _g; do
        [ -n "$_g" ] || continue
        _enc="$(urlencode "$_g")"
        curl -s -m 5 -o /dev/null -G \
          --data-urlencode "url=https://www.gstatic.com/generate_204" \
          --data-urlencode "timeout=3000" \
          "$_api/group/$_enc/delay" >/dev/null 2>&1 &
      done
      wait
    }
  fi
  date +%s > "$LAST_HEAL_FILE" 2>/dev/null
  printf '%s HEAL reason=%s\n' "$(ts)" "$_reason" >> "$NETWATCH_LOG"
}

handle_net_change() {
  _old="$1"
  _new="$2"
  printf '%s NET-CHANGE %s -> %s\n' "$(ts)" "$_old" "$_new" >> "$NETWATCH_LOG"
  printf '%s\n' "$_new" > "$LAST_DEV_FILE"
  [ -n "$_new" ] || return 0
  # Only heal when Mihomo is running
  [ -n "$(get_alive_pid)" ] || return 0
  sleep 1.5 2>/dev/null || sleep 2
  check_active_dev_bypass "$_new"
  heal_connections "net_change:$_new"
}

# Layer A: Event-driven Netlink route watcher (0% CPU idle, ~1.5s reaction on Wi-Fi<->5G switch)
start_route_watcher() {
  stop_mon_child
  (
    _last_evt=0
    # v1.3.2: use argument-free `ip monitor` (100% compatible with all Android iproute2 builds; captures route + rule + link)
    ip monitor 2>/dev/null | while IFS= read -r _line; do
      case "$_line" in
        *default*|*dev*|*lookup*|*fwmark*)
          _now="$(date +%s)"
          # 2s debounce across burst netlink updates
          if [ $((_now - _last_evt)) -lt 2 ]; then
            continue
          fi
          _last_evt="$_now"
          _cur="$(netdev)"
          _prev="$(cat "$LAST_DEV_FILE" 2>/dev/null | tr -d ' \r\n')"
          if [ "$_cur" != "$_prev" ]; then
            handle_net_change "$_prev" "$_cur"
          fi
          ;;
      esac
    done
  ) &
  printf '%s\n' "$!" > "$MON_PID_FILE"
}

is_route_watcher_alive() {
  [ -s "$MON_PID_FILE" ] || return 1
  _mp="$(cat "$MON_PID_FILE" 2>/dev/null | tr -d ' \r\n')"
  case "$_mp" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ -d "/proc/$_mp" ]
}

snapshot() {
  _cls="$1"
  _api="http://127.0.0.1:$CTRL_PORT"
  _mp="$(get_alive_pid)"
  {
    echo "================ $(ts) FAIL class=$_cls proxy=$P direct=$Dd dev=$(netdev)"
    echo "[net] global_v6_addrs=$(ip -6 addr show scope global 2>/dev/null | grep -c inet6)"
    echo "[net] dns=$(dumpsys connectivity 2>/dev/null | grep -o 'DnsAddresses: \[[^]]*\]' | head -3 | tr '\n' ' ')"
    echo "[net] ping 223.5.5.5: $(ping -c1 -W2 223.5.5.5 2>&1 | grep -E 'time=|100% packet loss' | head -1)"
    echo "[net] ping 8.8.8.8:   $(ping -c1 -W2 8.8.8.8 2>&1 | grep -E 'time=|100% packet loss' | head -1)"
    if [ -n "$_mp" ] && [ -r "/proc/$_mp/status" ]; then
      echo "[mihomo] pid=$_mp $(grep -E 'VmRSS' "/proc/$_mp/status" 2>/dev/null)"
    else
      echo "[mihomo] pid=DEAD"
    fi
    echo "[rules] $(sh "$TPROXY_SH" check 2>/dev/null)"
    echo "[auto groups]"
    list_auto_groups | while IFS= read -r _g; do
      [ -n "$_g" ] || continue
      _enc="$(urlencode "$_g")"
      _now="$(curl -s -m 3 "$_api/proxies/$_enc" 2>/dev/null | grep -o '"now":"[^"]*"' | head -n 1)"
      echo "  $_g -> ${_now:-unknown}"
    done
    echo "[mihomo.log tail]"
    tail -n 15 "$MIHOMO_LOG" 2>/dev/null | cut -c1-260
  } >> "$FAIL_SNAP_LOG" 2>&1
}

init_dev="$(netdev)"
printf '%s\n' "$init_dev" > "$LAST_DEV_FILE"
printf '0\n' > "$LAST_HEAL_FILE"

fails=0
down_since=0
last_snap=0
last_reload=0
n=0

printf '%s netwatch v1.3.2 start pid=%s dev=%s\n' "$(ts)" "$$" "$init_dev" >> "$NETWATCH_LOG"
start_route_watcher

# Layer B: Low-power periodic rule-integrity & connectivity watchdog (120s interval)
while :; do
  load_conf
  _mp="$(get_alive_pid)"
  if [ -z "$_mp" ]; then
    fails=0
    sleep 20
    continue
  fi

  # Ensure Netlink route watcher stays alive
  if ! is_route_watcher_alive; then
    start_route_watcher
  fi

  # Check TPROXY / v6guard / ADB rule integrity (repairs automatically if Android netd wiped chains)
  _chk="$(sh "$TPROXY_SH" check 2>/dev/null)"
  case "$_chk" in
    *v4=1*adb=1*v6guard=1*) ;;
    *)
      printf '%s REBUILD rules incomplete (%s) -> restarting TPROXY\n' "$(ts)" "$_chk" >> "$NETWATCH_LOG"
      sh "$TPROXY_SH" start >/dev/null 2>&1
      ;;
  esac

  # Fallback device-change check (in case ip monitor missed an event)
  dev="$(netdev)"
  prev_dev="$(cat "$LAST_DEV_FILE" 2>/dev/null | tr -d ' \r\n')"
  if [ -n "$dev" ] && [ "$dev" != "$prev_dev" ]; then
    handle_net_change "$prev_dev" "$dev"
  elif [ -n "$dev" ]; then
    check_active_dev_bypass "$dev"
  fi

  # Single lightweight proxy probe; only probe direct if proxy fails (halves normal wakeups/traffic)
  P="$(curl -s -o /dev/null -m 6 -x "http://127.0.0.1:$MIXED_PORT" -w '%{http_code}' https://www.gstatic.com/generate_204 2>/dev/null)"
  now="$(date +%s)"

  if [ "$P" = "204" ]; then
    if [ "$fails" -ge 2 ]; then
      printf '%s RECOVER after %ss dev=%s\n' "$(ts)" "$((now - down_since))" "$dev" >> "$NETWATCH_LOG"
      printf '---- %s RECOVERED after %ss ----\n' "$(ts)" "$((now - down_since))" >> "$FAIL_SNAP_LOG"
    fi
    fails=0
    _sleep=120
  else
    fails=$((fails + 1))
    [ "$fails" -eq 1 ] && down_since="$now"
    # Fast confirmation on first failure (10s instead of waiting 120s)
    if [ "$fails" -eq 1 ]; then
      _sleep=10
    else
      Dd="$(curl -s -o /dev/null -m 5 -w '%{http_code}' https://www.baidu.com 2>/dev/null)"
      if [ "$Dd" = "200" ]; then cls="proxy_only"; else cls="network_down"; fi
      if [ $((now - last_snap)) -ge 180 ]; then
        printf '%s FAIL class=%s proxy=%s direct=%s dev=%s\n' "$(ts)" "$cls" "$P" "$Dd" "$dev" >> "$NETWATCH_LOG"
        snapshot "$cls"
        last_snap="$(date +%s)"
      fi
      if [ "$cls" = "proxy_only" ]; then
        _lh="$(cat "$LAST_HEAL_FILE" 2>/dev/null | tr -d ' \r\n')"
        case "$_lh" in ''|*[!0-9]*) _lh=0 ;; esac
        if [ $((now - _lh)) -ge 45 ]; then
          heal_connections "proxy_only_f$fails"
        fi
        # Escalate to hot-reload after persistent proxy_only outage (max once per 10m)
        if [ "$fails" -ge 4 ] && [ $((now - last_reload)) -ge 600 ]; then
          printf '%s ESCALATE reload fails=%s dev=%s\n' "$(ts)" "$fails" "$dev" >> "$NETWATCH_LOG"
          sh "$CTL_SH" reload >/dev/null 2>&1
          last_reload="$(date +%s)"
        fi
        _sleep=25
      else
        _sleep=30
      fi
    fi
  fi

  n=$((n + 1))
  if [ $((n % 20)) -eq 0 ]; then
    trim_log "$NETWATCH_LOG" 131072 400
    trim_log "$FAIL_SNAP_LOG" 524288 1500
    trim_log "$MIHOMO_LOG" 1048576 3000
  fi
  sleep "$_sleep"
done
