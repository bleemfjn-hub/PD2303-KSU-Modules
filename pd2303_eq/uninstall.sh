#!/system/bin/sh
# PD2303 Speaker EQ uninstall.sh (v1.5.0)
MODDIR="${0%/*}"
if [ -f "$MODDIR/scripts/ctl.sh" ]; then
  sh "$MODDIR/scripts/ctl.sh" stop >/dev/null 2>&1
fi
rm -rf /data/adb/pd2303_eq/run >/dev/null 2>&1
