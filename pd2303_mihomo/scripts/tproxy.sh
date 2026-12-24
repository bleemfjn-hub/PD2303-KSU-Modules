#!/system/bin/sh
# PD2303 Mihomo TPROXY Engine v1.3.0
# IPv4 + Optional IPv6 + IPv6 Leak Guard (v6guard) + Private DNS DoT(853) Block + Dual-Stack QUIC Block
# Hard guarantee: NEVER break wireless ADB (uid 2000), LAN, loopback, VPN tun+/wg+, 127.0.0.1:16900, or active VoLTE/IMS.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODDIR="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/common.sh"

IPT="iptables -w 5"
IP6T="ip6tables -w 5"

# Active default Internet interface (must NEVER be treated as IMS bypass!)
get_default_dev() {
  ip route get 223.5.5.5 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1
}

# Detect IMS (VoLTE) interfaces lazily ONLY when building rules.
# v1.3.0 fix: NEVER include the active default Internet dev, and never blindly fall back
# to rmnet_data2 if rmnet_data2 is currently carrying default 5G Internet traffic.
get_ims_ifaces() {
  _def_if="$(get_default_dev)"
  _raw="$(dumpsys connectivity 2>/dev/null | grep -E 'NetworkAgentInfo.*extra: ims' | sed -n 's/.*InterfaceName: \([A-Za-z0-9_]*\).*/\1/p' | sort -u)"
  _out=""
  for _if in $_raw; do
    [ -n "$_if" ] || continue
    [ "$_if" = "$_def_if" ] && continue
    _out="${_out:+$_out }$_if"
  done
  # Safe fallback only if dumpsys reported nothing AND rmnet_data2 is NOT the default Internet route
  if [ -z "$_out" ] && [ "$_def_if" != "rmnet_data2" ]; then
    if ip link show rmnet_data2 >/dev/null 2>&1; then
      if ! ip route show table all dev rmnet_data2 2>/dev/null | grep -q '^default'; then
        _out="rmnet_data2"
      fi
    fi
  fi
  printf '%s' "$_out"
}

# Private, loopback, link-local, CGNAT, multicast, reserved CIDRs
BYPASS_V4="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4 255.255.255.255/32"
BYPASS_V6="::1/128 ::ffff:0:0/96 fc00::/7 fe80::/10 ff00::/8"

tproxy_clean_v4() {
  while $IPT -t mangle -D PREROUTING -j PD2303_PRE 2>/dev/null; do :; done
  while $IPT -t mangle -D OUTPUT -j PD2303_OUT 2>/dev/null; do :; done
  $IPT -t mangle -F PD2303_PRE 2>/dev/null
  $IPT -t mangle -X PD2303_PRE 2>/dev/null
  $IPT -t mangle -F PD2303_OUT 2>/dev/null
  $IPT -t mangle -X PD2303_OUT 2>/dev/null

  while $IPT -t nat -D OUTPUT -j PD2303_DNS 2>/dev/null; do :; done
  $IPT -t nat -F PD2303_DNS 2>/dev/null
  $IPT -t nat -X PD2303_DNS 2>/dev/null

  # Clean both v1.3.0 PD2303_GUARD and legacy PD2303_QUIC
  while $IPT -t filter -D OUTPUT -j PD2303_GUARD 2>/dev/null; do :; done
  $IPT -t filter -F PD2303_GUARD 2>/dev/null
  $IPT -t filter -X PD2303_GUARD 2>/dev/null

  while $IPT -t filter -D OUTPUT -j PD2303_QUIC 2>/dev/null; do :; done
  $IPT -t filter -F PD2303_QUIC 2>/dev/null
  $IPT -t filter -X PD2303_QUIC 2>/dev/null

  while ip rule del fwmark "$TPROXY_MARK" lookup "$ROUTING_TABLE" 2>/dev/null; do :; done
  ip route flush table "$ROUTING_TABLE" 2>/dev/null
  return 0
}

tproxy_clean_v6() {
  while $IP6T -t mangle -D PREROUTING -j PD2303_PRE6 2>/dev/null; do :; done
  while $IP6T -t mangle -D OUTPUT -j PD2303_OUT6 2>/dev/null; do :; done
  $IP6T -t mangle -F PD2303_PRE6 2>/dev/null
  $IP6T -t mangle -X PD2303_PRE6 2>/dev/null
  $IP6T -t mangle -F PD2303_OUT6 2>/dev/null
  $IP6T -t mangle -X PD2303_OUT6 2>/dev/null

  while $IP6T -t nat -D OUTPUT -j PD2303_DNS6 2>/dev/null; do :; done
  $IP6T -t nat -F PD2303_DNS6 2>/dev/null
  $IP6T -t nat -X PD2303_DNS6 2>/dev/null

  # Clean both v1.3.0 PD2303_V6GUARD and legacy PD2303_QUIC6
  while $IP6T -t filter -D OUTPUT -j PD2303_V6GUARD 2>/dev/null; do :; done
  $IP6T -t filter -F PD2303_V6GUARD 2>/dev/null
  $IP6T -t filter -X PD2303_V6GUARD 2>/dev/null

  while $IP6T -t filter -D OUTPUT -j PD2303_QUIC6 2>/dev/null; do :; done
  $IP6T -t filter -F PD2303_QUIC6 2>/dev/null
  $IP6T -t filter -X PD2303_QUIC6 2>/dev/null

  while ip -6 rule del fwmark "$TPROXY_MARK" lookup "$ROUTING_TABLE" 2>/dev/null; do :; done
  ip -6 route flush table "$ROUTING_TABLE" 2>/dev/null
  return 0
}

tproxy_stop() {
  tproxy_clean_v4
  tproxy_clean_v6
  return 0
}

# v1.3.0 IPv6 Leak Guard (filter OUTPUT):
# - Always REJECT IPv6 DNS (53) when ip6table_nat is absent & IPv6 DoT (853) so Android netd
#   immediately falls back to IPv4 DNS -> PD2303_DNS -> Mihomo Fake-IP (0 ms stall).
# - When IPV6_MODE=off: also REJECT all public IPv6 TCP/UDP (instant Happy Eyeballs fallback
#   to IPv4 TPROXY, eliminating 5G IPv6 GFW-poisoning & timeout stalls).
# - When IPV6_MODE=tproxy: keep QUIC udp/443 REJECT when BLOCK_QUIC=1.
# - Always bypasses Mihomo (gid 3005), wireless ADB (uid 2000), lo, IMS VoLTE, tun+/wg+, and LAN/link-local.
tproxy_start_v6guard() {
  _ims="$1"
  _has_dns6="${2:-0}"
  if $IP6T -t filter -N PD2303_V6GUARD 2>/dev/null; then
    $IP6T -t filter -A PD2303_V6GUARD -m owner --gid-owner "$MIHOMO_GID" -j RETURN 2>/dev/null
    $IP6T -t filter -A PD2303_V6GUARD -m owner --uid-owner 2000 -j RETURN 2>/dev/null
    $IP6T -t filter -A PD2303_V6GUARD -o lo -j RETURN 2>/dev/null
    for _if in $_ims; do $IP6T -t filter -A PD2303_V6GUARD -o "$_if" -j RETURN 2>/dev/null; done
    $IP6T -t filter -A PD2303_V6GUARD -o tun+ -j RETURN 2>/dev/null
    $IP6T -t filter -A PD2303_V6GUARD -o wg+ -j RETURN 2>/dev/null
    for cidr in $BYPASS_V6; do
      $IP6T -t filter -A PD2303_V6GUARD -d "$cidr" -j RETURN 2>/dev/null
    done

    # Block IPv6 Private DNS (DoT 853) unconditionally
    $IP6T -t filter -A PD2303_V6GUARD -p tcp --dport 853 -j REJECT --reject-with tcp-reset 2>/dev/null || \
      $IP6T -t filter -A PD2303_V6GUARD -p tcp --dport 853 -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null
    $IP6T -t filter -A PD2303_V6GUARD -p udp --dport 853 -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null

    # Block IPv6 port 53 whenever ip6table_nat is unavailable (PD2303 kernel lacks ip6table_nat)
    if [ "$_has_dns6" != "1" ]; then
      $IP6T -t filter -A PD2303_V6GUARD -p udp --dport 53 -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null
      $IP6T -t filter -A PD2303_V6GUARD -p tcp --dport 53 -j REJECT --reject-with tcp-reset 2>/dev/null || \
        $IP6T -t filter -A PD2303_V6GUARD -p tcp --dport 53 -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null
    fi

    if [ "$IPV6_MODE" = "tproxy" ]; then
      if [ "${BLOCK_QUIC:-1}" = "1" ]; then
        $IP6T -t filter -A PD2303_V6GUARD -p udp --dport 443 -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null
      fi
    else
      # IPV6_MODE=off: cleanly reject all public IPv6 TCP/UDP so apps fall back to IPv4 TPROXY instantly
      $IP6T -t filter -A PD2303_V6GUARD -p tcp -j REJECT --reject-with tcp-reset 2>/dev/null || \
        $IP6T -t filter -A PD2303_V6GUARD -p tcp -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null
      $IP6T -t filter -A PD2303_V6GUARD -p udp -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null
    fi

    $IP6T -t filter -I OUTPUT 1 -j PD2303_V6GUARD 2>/dev/null
  else
    log_msg "WARN: failed to create PD2303_V6GUARD chain"
  fi
  return 0
}

tproxy_start_v4() {
  _ims="$1"
  # Policy routing for TPROXY rerouted packets
  ip route replace local default dev lo table "$ROUTING_TABLE" || return 1
  ip rule add fwmark "$TPROXY_MARK" lookup "$ROUTING_TABLE" pref "$RULE_PREF" || return 1

  # --- mangle OUTPUT: mark locally-generated public TCP/UDP ---
  $IPT -t mangle -N PD2303_OUT || return 1
  # 1. Mihomo outbound bypass via dedicated GID (preserves Android netd fwmark for Wi-Fi/5G)
  $IPT -t mangle -A PD2303_OUT -m owner --gid-owner "$MIHOMO_GID" -j RETURN || return 1
  # 2. shell / adbd UID 2000 hard bypass (wireless ADB ironclad protection)
  $IPT -t mangle -A PD2303_OUT -m owner --uid-owner 2000 -j RETURN || return 1
  # 3. Loopback, IMS VoLTE, and VPN/WireGuard tunnel bypass
  $IPT -t mangle -A PD2303_OUT -o lo -j RETURN || return 1
  for _if in $_ims; do $IPT -t mangle -A PD2303_OUT -o "$_if" -j RETURN; done
  $IPT -t mangle -A PD2303_OUT -o tun+ -j RETURN
  $IPT -t mangle -A PD2303_OUT -o wg+ -j RETURN
  # 4. Bypass local host destination addresses (best-effort; addrtype rev 0 may be missing)
  $IPT -t mangle -A PD2303_OUT -m addrtype --dst-type LOCAL -j RETURN >/dev/null 2>&1 || true
  # 5. Let nat OUTPUT handle DNS cleanly to 127.0.0.1:DNS_PORT
  $IPT -t mangle -A PD2303_OUT -p udp --dport 53 -j RETURN
  $IPT -t mangle -A PD2303_OUT -p tcp --dport 53 -j RETURN
  # 6. Bypass all LAN / loopback / multicast / reserved subnets
  for cidr in $BYPASS_V4; do
    $IPT -t mangle -A PD2303_OUT -d "$cidr" -j RETURN
  done
  # 7. Mark remaining TCP/UDP for TPROXY reroute to lo
  $IPT -t mangle -A PD2303_OUT -p tcp -j MARK --set-mark "$TPROXY_MARK" || return 1
  $IPT -t mangle -A PD2303_OUT -p udp -j MARK --set-mark "$TPROXY_MARK" || return 1

  # --- mangle PREROUTING: deliver ONLY rerouted lo packets to mihomo TPROXY ---
  $IPT -t mangle -N PD2303_PRE || return 1
  $IPT -t mangle -A PD2303_PRE ! -i lo -j RETURN || return 1
  $IPT -t mangle -A PD2303_PRE -m mark ! --mark "$TPROXY_MARK" -j RETURN || return 1
  for cidr in $BYPASS_V4; do
    $IPT -t mangle -A PD2303_PRE -d "$cidr" -j RETURN
  done
  $IPT -t mangle -A PD2303_PRE -p tcp -j TPROXY --on-port "$TPROXY_PORT" --on-ip 127.0.0.1 --tproxy-mark "$TPROXY_MARK" || return 1
  $IPT -t mangle -A PD2303_PRE -p udp -j TPROXY --on-port "$TPROXY_PORT" --on-ip 127.0.0.1 --tproxy-mark "$TPROXY_MARK" || return 1

  # --- nat OUTPUT: transparent DNS redirect to local mihomo DNS ---
  $IPT -t nat -N PD2303_DNS || return 1
  $IPT -t nat -A PD2303_DNS -m owner --gid-owner "$MIHOMO_GID" -j RETURN || return 1
  $IPT -t nat -A PD2303_DNS -m owner --uid-owner 2000 -j RETURN || return 1
  $IPT -t nat -A PD2303_DNS -o lo -j RETURN || return 1
  for _if in $_ims; do $IPT -t nat -A PD2303_DNS -o "$_if" -j RETURN; done
  $IPT -t nat -A PD2303_DNS -o tun+ -j RETURN
  $IPT -t nat -A PD2303_DNS -o wg+ -j RETURN
  $IPT -t nat -A PD2303_DNS -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1
  $IPT -t nat -A PD2303_DNS -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1

  # --- filter OUTPUT (PD2303_GUARD): reject DoT (853) & optional QUIC (udp/443) ---
  if $IPT -t filter -N PD2303_GUARD 2>/dev/null; then
    $IPT -t filter -A PD2303_GUARD -m owner --gid-owner "$MIHOMO_GID" -j RETURN
    $IPT -t filter -A PD2303_GUARD -m owner --uid-owner 2000 -j RETURN
    $IPT -t filter -A PD2303_GUARD -o lo -j RETURN
    for _if in $_ims; do $IPT -t filter -A PD2303_GUARD -o "$_if" -j RETURN; done
    $IPT -t filter -A PD2303_GUARD -o tun+ -j RETURN
    $IPT -t filter -A PD2303_GUARD -o wg+ -j RETURN
    for cidr in $BYPASS_V4; do
      $IPT -t filter -A PD2303_GUARD -d "$cidr" -j RETURN
    done
    # Block Android Private DNS (DoT 853) so netd always falls back to port 53 -> Mihomo Fake-IP
    $IPT -t filter -A PD2303_GUARD -p tcp --dport 853 -j REJECT --reject-with tcp-reset 2>/dev/null || \
      $IPT -t filter -A PD2303_GUARD -p tcp --dport 853 -j REJECT --reject-with icmp-port-unreachable
    $IPT -t filter -A PD2303_GUARD -p udp --dport 853 -j REJECT --reject-with icmp-port-unreachable
    if [ "${BLOCK_QUIC:-1}" = "1" ]; then
      $IPT -t filter -A PD2303_GUARD -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable
    fi
    $IPT -t filter -I OUTPUT 1 -j PD2303_GUARD 2>/dev/null
  else
    log_msg "WARN: failed to create PD2303_GUARD chain"
  fi

  # Hook chains atomically at top
  $IPT -t mangle -I PREROUTING 1 -j PD2303_PRE || return 1
  $IPT -t mangle -I OUTPUT 1 -j PD2303_OUT || return 1
  $IPT -t nat -I OUTPUT 1 -j PD2303_DNS || return 1
  return 0
}

tproxy_start_v6() {
  _ims="$1"
  ip -6 route replace local default dev lo table "$ROUTING_TABLE" || return 1
  ip -6 rule add fwmark "$TPROXY_MARK" lookup "$ROUTING_TABLE" pref "$RULE_PREF" || return 1

  $IP6T -t mangle -N PD2303_OUT6 || return 1
  $IP6T -t mangle -A PD2303_OUT6 -m owner --gid-owner "$MIHOMO_GID" -j RETURN || return 1
  $IP6T -t mangle -A PD2303_OUT6 -m owner --uid-owner 2000 -j RETURN || return 1
  $IP6T -t mangle -A PD2303_OUT6 -o lo -j RETURN || return 1
  for _if in $_ims; do $IP6T -t mangle -A PD2303_OUT6 -o "$_if" -j RETURN; done
  $IP6T -t mangle -A PD2303_OUT6 -o tun+ -j RETURN
  $IP6T -t mangle -A PD2303_OUT6 -o wg+ -j RETURN
  $IP6T -t mangle -A PD2303_OUT6 -m addrtype --dst-type LOCAL -j RETURN >/dev/null 2>&1 || true
  $IP6T -t mangle -A PD2303_OUT6 -p udp --dport 53 -j RETURN
  $IP6T -t mangle -A PD2303_OUT6 -p tcp --dport 53 -j RETURN
  for cidr in $BYPASS_V6; do
    $IP6T -t mangle -A PD2303_OUT6 -d "$cidr" -j RETURN
  done
  $IP6T -t mangle -A PD2303_OUT6 -p tcp -j MARK --set-mark "$TPROXY_MARK" || return 1
  $IP6T -t mangle -A PD2303_OUT6 -p udp -j MARK --set-mark "$TPROXY_MARK" || return 1

  $IP6T -t mangle -N PD2303_PRE6 || return 1
  $IP6T -t mangle -A PD2303_PRE6 ! -i lo -j RETURN || return 1
  $IP6T -t mangle -A PD2303_PRE6 -m mark ! --mark "$TPROXY_MARK" -j RETURN || return 1
  for cidr in $BYPASS_V6; do
    $IP6T -t mangle -A PD2303_PRE6 -d "$cidr" -j RETURN
  done
  $IP6T -t mangle -A PD2303_PRE6 -p tcp -j TPROXY --on-port "$TPROXY_PORT" --on-ip ::1 --tproxy-mark "$TPROXY_MARK" || return 1
  $IP6T -t mangle -A PD2303_PRE6 -p udp -j TPROXY --on-port "$TPROXY_PORT" --on-ip ::1 --tproxy-mark "$TPROXY_MARK" || return 1

  _dns6_ok=0
  if $IP6T -t nat -N PD2303_DNS6 2>/dev/null; then
    $IP6T -t nat -A PD2303_DNS6 -m owner --gid-owner "$MIHOMO_GID" -j RETURN
    $IP6T -t nat -A PD2303_DNS6 -m owner --uid-owner 2000 -j RETURN
    $IP6T -t nat -A PD2303_DNS6 -o lo -j RETURN
    for _if in $_ims; do $IP6T -t nat -A PD2303_DNS6 -o "$_if" -j RETURN; done
    $IP6T -t nat -A PD2303_DNS6 -o tun+ -j RETURN
    $IP6T -t nat -A PD2303_DNS6 -o wg+ -j RETURN
    $IP6T -t nat -A PD2303_DNS6 -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT"
    $IP6T -t nat -A PD2303_DNS6 -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT"
    $IP6T -t nat -I OUTPUT 1 -j PD2303_DNS6 2>/dev/null && _dns6_ok=1
  fi

  $IP6T -t mangle -I PREROUTING 1 -j PD2303_PRE6 || return 1
  $IP6T -t mangle -I OUTPUT 1 -j PD2303_OUT6 || return 1
  tproxy_start_v6guard "$_ims" "$_dns6_ok"
  return 0
}

tproxy_start() {
  load_conf
  _ims="$(get_ims_ifaces)"
  # Always clean first to guarantee zero duplicate chains
  tproxy_stop
  if ! tproxy_start_v4 "$_ims"; then
    tproxy_stop
    return 1
  fi
  if [ "$IPV6_MODE" = "tproxy" ]; then
    if ! tproxy_start_v6 "$_ims"; then
      log_msg "WARN: IPv6 TPROXY failed, keeping IPv4-only + v6guard"
      tproxy_clean_v6
      IPV6_MODE="off" tproxy_start_v6guard "$_ims" 0
    fi
  else
    # IPV6_MODE=off: enforce strict IPv6 leak guard (blocks IPv6 DNS/DoT & public IPv6)
    tproxy_start_v6guard "$_ims" 0
  fi
  return 0
}

tproxy_check() {
  _v4=0
  _v6=0
  _adb=0
  _quic=0
  _v6g=0
  _dot=0
  if $IPT -t mangle -S PD2303_OUT >/dev/null 2>&1 && \
     $IPT -t mangle -S PD2303_PRE >/dev/null 2>&1 && \
     $IPT -t nat -S PD2303_DNS >/dev/null 2>&1 && \
     ip rule list 2>/dev/null | grep -q "lookup $ROUTING_TABLE"; then
    _v4=1
  fi
  if $IP6T -t mangle -S PD2303_OUT6 >/dev/null 2>&1 && \
     $IP6T -t mangle -S PD2303_PRE6 >/dev/null 2>&1 && \
     ip -6 rule list 2>/dev/null | grep -q "lookup $ROUTING_TABLE"; then
    _v6=1
  fi
  if $IPT -t mangle -S PD2303_OUT 2>/dev/null | grep -q 'uid-owner 2000'; then
    _adb=1
  fi
  if $IPT -t filter -S PD2303_GUARD 2>/dev/null | grep -q 'dport 443'; then
    _quic=1
  fi
  if $IPT -t filter -S PD2303_GUARD 2>/dev/null | grep -q 'dport 853'; then
    _dot=1
  fi
  if $IP6T -t filter -S PD2303_V6GUARD >/dev/null 2>&1; then
    _v6g=1
  fi
  printf 'v4=%s;v6=%s;adb=%s;quic=%s;v6guard=%s;dot=%s\n' "$_v4" "$_v6" "$_adb" "$_quic" "$_v6g" "$_dot"
}

case "$1" in
  start) tproxy_start ;;
  stop|clean) tproxy_stop ;;
  check) tproxy_check ;;
  *) echo "Usage: $0 {start|stop|check}"; exit 1 ;;
esac
