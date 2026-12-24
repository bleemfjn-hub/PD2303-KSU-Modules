#!/system/bin/sh
# PD2303 Mihomo KernelSU uninstall.sh
# Atomically stops mihomo and restores original iptables/ip rule stack.

MODDIR="${0%/*}"
if [ -f "$MODDIR/scripts/ctl.sh" ]; then
  sh "$MODDIR/scripts/ctl.sh" cleanup >/dev/null 2>&1
fi
