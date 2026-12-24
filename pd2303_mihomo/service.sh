#!/system/bin/sh
# PD2303 Mihomo KernelSU service.sh v1.3.0
# Soft-reboot safe: waits for boot_completed, respects AUTO_START & NETWATCH_AUTO, prevents stacking.

MODDIR="${0%/*}"
. "$MODDIR/scripts/common.sh"

# Wait for Android boot completion
_i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 60 ]; do
  sleep 2
  _i=$((_i + 1))
done
sleep 3

load_conf
if [ -n "$(get_alive_pid)" ]; then
  case "$(sh "$MODDIR/scripts/tproxy.sh" check 2>/dev/null)" in
    *v4=1*adb=1*v6guard=1*) log_msg "BOOT: mihomo alive, rules intact, skip refresh" ;;
    *) sh "$MODDIR/scripts/tproxy.sh" start >/dev/null 2>&1
       log_msg "BOOT: mihomo alive, rules missing -> rebuilt" ;;
  esac
  if [ "${NETWATCH_AUTO:-1}" = "1" ] && [ -z "$(is_netwatch_alive)" ] && [ -f "$MODDIR/scripts/netwatch.sh" ]; then
    nohup sh "$MODDIR/scripts/netwatch.sh" >/dev/null 2>&1 &
  fi
  exit 0
fi

if [ "$AUTO_START" = "1" ]; then
  sh "$MODDIR/scripts/ctl.sh" start >/dev/null 2>&1
else
  # Ensure no stale rules survive a soft reboot when mihomo is not running
  sh "$MODDIR/scripts/tproxy.sh" stop >/dev/null 2>&1
  log_msg "BOOT: AUTO_START=0, standby (clean state)"
fi
