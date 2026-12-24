#!/system/bin/sh
# pd2303_toolbox/bin/ftconf.sh - Read-only bind-mount patcher for /vendor/etc/vivo_config.ini

SCRIPT_DIR="${0%/*}"
MODDIR="${SCRIPT_DIR%/*}"
. "$MODDIR/bin/lib.sh"

REAL="/vendor/etc/vivo_config.ini"
WORK="$ST/ftconf"
BASE="$WORK/base.ini"
PATCHED="$WORK/vivo_config.ini"
HAL="vivo-configstore-hal-1-0"

mounted() {
    grep -q " $REAL " /proc/self/mountinfo 2>/dev/null
}

unmount_real() {
    local _n=0
    while mounted && [ "$_n" -lt 5 ]; do
        umount "$REAL" 2>/dev/null || umount -l "$REAL" 2>/dev/null
        _n=$((_n + 1))
        sleep 1
    done
    ! mounted
}

prepare_base() {
    mkdir -p "$WORK" 2>/dev/null
    [ -s "$BASE" ] && return 0
    # Reuse clean stock backup from legacy x100u_completion if present
    if [ -s "/data/adb/x100u_completion/ftconf/base.ini" ]; then
        cp -f "/data/adb/x100u_completion/ftconf/base.ini" "$BASE" 2>/dev/null
        [ -s "$BASE" ] && return 0
    fi
    if mounted; then
        unmount_real || return 1
    fi
    cp -f "$REAL" "$BASE" 2>/dev/null || return 1
    [ -s "$BASE" ]
}

needed() {
    [ "$(get_cfg pbr 1)" = "1" ] && return 0
    [ "$(get_cfg sleep_screen 1)" = "1" ] && return 0
    [ "$(get_cfg wp3d 1)" = "1" ] && return 0
    [ "$(get_cfg multi4 1)" = "1" ] && return 0
    [ "$(get_cfg pcmode 1)" = "1" ] && return 0
    [ "$(get_cfg borderlight 0)" = "1" ] && return 0
    return 1
}

build_patched() {
    local _tmp="${1:-$PATCHED.tmp.$$}"
    cp -f "$BASE" "$_tmp" 2>/dev/null || return 1

    # 4-window freeform limit (stock maxWindowNum=2 -> 4)
    if [ "$(get_cfg multi4 1)" = "1" ]; then
        awk '
            /^\[vivo\.software\.multiwindow\.newadvanced\]/ { in_sec=1; print; next }
            /^\[/ { in_sec=0; print; next }
            in_sec && /^maxWindowNum=/ { print "maxWindowNum=4"; next }
            { print }
        ' "$_tmp" > "$_tmp.2" 2>/dev/null && mv -f "$_tmp.2" "$_tmp"
    fi

    if [ "$(get_cfg pbr 1)" = "1" ]; then
        grep -q '^\[vivo\.personalized\.brightness\]' "$_tmp" 2>/dev/null || cat >> "$_tmp" <<'EOF_PBR'

[vivo.personalized.brightness]
EOF_PBR
    fi

    if [ "$(get_cfg sleep_screen 1)" = "1" ]; then
        grep -q '^\[vivo\.sleep\.screen\]' "$_tmp" 2>/dev/null || cat >> "$_tmp" <<'EOF_SLP'

[vivo.sleep.screen]
version=1
aod_brightness=5
aod_mask_alpha=0.56
EOF_SLP
    fi

    if [ "$(get_cfg wp3d 1)" = "1" ]; then
        grep -q '^\[vivo\.software\.spatialscene\]' "$_tmp" 2>/dev/null || cat >> "$_tmp" <<'EOF_WP3D'

[vivo.software.spatialscene]
EOF_WP3D
    fi

    if [ "$(get_cfg pcmode 1)" = "1" ]; then
        grep -q '^\[vivo\.software\.pcmode\]' "$_tmp" 2>/dev/null || cat >> "$_tmp" <<'EOF_PC'

[vivo.software.pcmode]
is_support_zygote=1

[vivo.software.pcengine.multiwindow]
EOF_PC
    fi

    if [ "$(get_cfg borderlight 0)" = "1" ]; then
        grep -q '^\[vivo\.software\.spacesystem\.borderlight\]' "$_tmp" 2>/dev/null || cat >> "$_tmp" <<'EOF_BL'

[vivo.software.spacesystem.borderlight]
EOF_BL
    fi

    chmod 644 "$_tmp" 2>/dev/null
    chcon u:object_r:vendor_configs_file:s0 "$_tmp" 2>/dev/null
    return 0
}

restart_hal() {
    [ "$(getprop init.svc.$HAL 2>/dev/null)" = "running" ] || return 0
    stop "$HAL" 2>/dev/null
    sleep 1
    start "$HAL" 2>/dev/null
    return 0
}

do_off() {
    if mounted; then
        unmount_real && restart_hal
    fi
    log_msg "ftconf: off (stock restored)"
    echo "off"
}

do_apply() {
    local _tmp="$WORK/vivo_config.ini.tmp.$$"
    init_state_dir
    prepare_base || { log_msg "ftconf: fail:no_base"; echo "fail:no_base"; return 1; }
    if ! needed; then
        do_off
        return 0
    fi
    # Build into temp first so we can check true idempotency before touching mount or HAL
    build_patched "$_tmp" || { rm -f "$_tmp" 2>/dev/null; log_msg "ftconf: fail:build"; echo "fail:build"; return 1; }

    # Idempotent fast-path: if already bind-mounted AND live file matches target content,
    # NEVER umount/remount or restart vivo-configstore-hal-1-0 (prevents soft-reboot system_server NPE race)
    if mounted && [ -f "$PATCHED" ] && cmp -s "$_tmp" "$PATCHED" 2>/dev/null && cmp -s "$_tmp" "$REAL" 2>/dev/null; then
        rm -f "$_tmp" 2>/dev/null
        echo "ok"
        return 0
    fi

    mv -f "$_tmp" "$PATCHED" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; log_msg "ftconf: fail:mv"; echo "fail:mv"; return 1; }
    chcon u:object_r:vendor_configs_file:s0 "$PATCHED" 2>/dev/null
    unmount_real || { log_msg "ftconf: fail:busy"; echo "fail:busy"; return 1; }
    mount --bind "$PATCHED" "$REAL" 2>/dev/null || { log_msg "ftconf: fail:mount"; echo "fail:mount"; return 1; }
    mount -o remount,ro,bind "$REAL" 2>/dev/null || true
    mounted || { log_msg "ftconf: fail:verify"; echo "fail:verify"; return 1; }
    restart_hal
    log_msg "ftconf: applied (ro bind-mount)"
    echo "ok"
}

case "$1" in
    off) do_off ;;
    check)
        if needed; then
            mounted && { echo "mounted"; exit 0; }
            do_apply
        else
            mounted && do_off || echo "off"
        fi
        ;;
    apply|"") do_apply ;;
    *) echo "usage: ftconf.sh apply|check|off"; exit 2 ;;
esac
