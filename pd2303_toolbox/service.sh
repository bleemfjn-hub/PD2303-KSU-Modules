#!/system/bin/sh
# pd2303_toolbox/service.sh - Post-boot runtime setup & single-instance daemon launch

MODDIR="${0%/*}"
. "$MODDIR/bin/lib.sh"

init_state_dir

# Ensure vivo_config.ini bind-mount if post-fs-data missed it
/system/bin/sh "$MODDIR/bin/ftconf.sh" check >/dev/null 2>&1

# Wait for Android boot_completed (max 180s)
_i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 180 ]; do
    sleep 1
    _i=$((_i + 1))
done

# Keep legacy x100u chargeproto hooks disabled if user keeps APK for 3D wallpaper
settings put global x100u_charge_proto 0 >/dev/null 2>&1
settings put global x100u_charge_ui_persist 0 >/dev/null 2>&1

# Fix 3D wallpaper depth flag if wp3d enabled
if [ "$(get_cfg wp3d 1)" = "1" ]; then
    for _f in /data/bbkcore/bbkthemeres/editTheme/content/desktop_wallpaper_info.json \
              /data/bbkcore/bbkthemeres/editTheme/content/unlock_wallpaper_info.json; do
        [ -f "$_f" ] || continue
        sed -i 's/"isDeepOpened":-1/"isDeepOpened":1/g; s/"secondIsDeepOpened":-1/"secondIsDeepOpened":1/g; s/"landIsDeepOpened":-1/"landIsDeepOpened":1/g' "$_f" 2>/dev/null
    done
fi

# Apply runtime settings & start lightweight daemon only if needed
/system/bin/sh "$MODDIR/bin/toolbox_ctl.sh" apply_all >/dev/null 2>&1
log_msg "service: boot completed setup ok"
exit 0
