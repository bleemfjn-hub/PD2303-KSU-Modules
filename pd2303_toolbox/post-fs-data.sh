#!/system/bin/sh
# pd2303_toolbox/post-fs-data.sh - Early boot configstore bind-mount, predict_chg_time & PC Mode overlay

MODDIR="${0%/*}"
chmod 755 "$MODDIR"/*.sh "$MODDIR"/bin/*.sh 2>/dev/null
. "$MODDIR/bin/lib.sh"

init_state_dir

if [ "$(get_cfg charge_eta 1)" = "1" ]; then
    set_prop_safe persist.vivo.predict_chg_time 1
else
    set_prop_safe persist.vivo.predict_chg_time 0
fi

/system/bin/sh "$MODDIR/bin/ftconf.sh" apply >/dev/null 2>&1

# Mount bundled X Fold6 Wireless PC Mode payload via idempotent tmpfs-backed read-only overlayfs
# Only mounted when pcmode=1 (avoids F2FS inlinecrypt EINVAL and works without external KSU metamodule)
if [ "$(get_cfg pcmode 1)" = "1" ] && [ -d "$MODDIR/system/priv-app/DesktopSystemUI" ]; then
    SYS="$MODDIR/system"
    STAGE="/dev/.pd2303_pcmode_stage"

    is_ovl_mounted() {
        grep -q " $1 .* overlay " /proc/self/mountinfo 2>/dev/null
    }

    if ! (is_ovl_mounted "/system/priv-app" && is_ovl_mounted "/system/app" && is_ovl_mounted "/system/etc"); then
        mkdir -p "$STAGE" 2>/dev/null
        if ! grep -q " $STAGE " /proc/self/mountinfo 2>/dev/null; then
            mount -t tmpfs -o mode=0755 tmpfs "$STAGE" 2>/dev/null
        fi
        if grep -q " $STAGE " /proc/self/mountinfo 2>/dev/null; then
            cp -af "$SYS/priv-app" "$STAGE/" 2>/dev/null
            cp -af "$SYS/app" "$STAGE/" 2>/dev/null
            cp -af "$SYS/etc" "$STAGE/" 2>/dev/null
            chmod -R a+rX "$STAGE" 2>/dev/null
            chcon -R u:object_r:system_file:s0 "$STAGE" 2>/dev/null

            for _sub in priv-app app etc; do
                if [ -d "$STAGE/$_sub" ] && [ -d "/system/$_sub" ] && ! is_ovl_mounted "/system/$_sub"; then
                    mount -t overlay overlay -o "ro,lowerdir=${STAGE}/${_sub}:/system/${_sub}" "/system/${_sub}" 2>/dev/null
                fi
            done
        fi
    fi

    # SELinux rules for TouchPad virtual mouse (/dev/uinput) and clean PcLauncher /proc/fas/render
    if [ -x /data/adb/ksud ]; then
        /data/adb/ksud sepolicy patch "allow system_app uhid_device chr_file { open read write ioctl getattr }" >/dev/null 2>&1
        /data/adb/ksud sepolicy patch "allow platform_app proc_fas file { open read ioctl getattr }" >/dev/null 2>&1
    fi
fi

log_msg "post-fs-data: done"
exit 0
