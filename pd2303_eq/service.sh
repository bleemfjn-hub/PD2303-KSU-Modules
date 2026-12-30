#!/system/bin/sh
# PD2303 Speaker EQ KernelSU service.sh (soft-reboot & system_server service gate, v1.5.2)
MODDIR="${0%/*}"
. "$MODDIR/scripts/common.sh"

_i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 60 ]; do
  sleep 2
  _i=$((_i + 1))
done

# Wait for audioserver AND system_server audio/permissionmgr services to be registered
_j=0
while [ "$_j" -lt 30 ]; do
  if [ -n "$(pidof audioserver 2>/dev/null)" ] && \
     service check audio 2>/dev/null | grep -q 'found' && \
     service check permissionmgr 2>/dev/null | grep -q 'found'; then
    break
  fi
  sleep 1
  _j=$((_j + 1))
done
sleep 2

load_conf
if [ -n "$(get_alive_pid)" ]; then
  _eng="$(awk -F= '$1=="engine"{print $2; exit}' "$STATEFILE" 2>/dev/null | tr -d '\r\n')"
  if [ "$_eng" != "Error" ]; then
    log_msg "BOOT: EqDaemon already alive & healthy (as=$(get_audioserver_gen))"
    exit 0
  fi
  log_msg "BOOT: EqDaemon alive but engine=Error, forcing restart"
fi

if [ "$AUTO_START" = "1" ]; then
  sh "$MODDIR/scripts/ctl.sh" restart >/dev/null 2>&1
else
  log_msg "BOOT: AUTO_START=0, standby"
fi
