#!/system/bin/sh
# pd2303_toolbox/bin/lib.sh - Common library for PD2303 mksh environment

MODDIR="${MODDIR:-/data/adb/modules/pd2303_toolbox}"
ST="/data/adb/pd2303_toolbox"
CONF="$ST/config.conf"
LOG="$ST/toolbox.log"
DAEMON_LOCK="$ST/daemon.lock"
CLEAN_LOCK="$ST/clean.lock"
STATS_FILE="$ST/clean.stats"

RESETPROP=""
for _rp in /data/adb/ksu/bin/resetprop /data/adb/ap/bin/resetprop /data/adb/magisk/resetprop /system/bin/resetprop; do
    if [ -x "$_rp" ]; then
        RESETPROP="$_rp"
        break
    fi
done
[ -z "$RESETPROP" ] && command -v resetprop >/dev/null 2>&1 && RESETPROP="resetprop"

init_state_dir() {
    mkdir -p "$ST/ftconf" "$ST/work" 2>/dev/null
    chmod 700 "$ST" 2>/dev/null
    if [ ! -s "$CONF" ]; then
        cat > "$CONF.tmp.$$" <<'EOF_CONF'
pbr=1
sleep_screen=1
wp3d=1
charge_eta=1
multi4=1
pcmode=1
pc_freeform=1
borderlight=0
bt_noresample=0
block_ota=1
block_install_scan=1
stop_zombies=1
auto_clean=0
EOF_CONF
        mv -f "$CONF.tmp.$$" "$CONF" 2>/dev/null
        chmod 600 "$CONF" 2>/dev/null
    fi
}

log_msg() {
    local _sz=0
    mkdir -p "$ST" 2>/dev/null
    if [ -f "$LOG" ]; then
        _sz=$(wc -c < "$LOG" 2>/dev/null)
        _sz=${_sz##* }
        case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
        [ "$_sz" -gt 131072 ] && mv -f "$LOG" "$LOG.old" 2>/dev/null
    fi
    printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null
}

# Zero-fork reader for /sys/* and /dev/* nodes
read_sys() {
    local _v=""
    [ -r "$1" ] || return 1
    IFS= read -r _v < "$1" 2>/dev/null || return 1
    printf '%s' "$_v"
}

# Buffered read for /proc/sys/* (mksh read truncates sysctl nodes to 1 char!)
read_boot_id() {
    local _bid=""
    _bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    _bid=${_bid%%[[:space:]]*}
    printf '%s' "$_bid"
}

get_cfg() {
    local _k="$1" _def="${2:-0}" _line="" _val=""
    [ -r "$CONF" ] || { printf '%s' "$_def"; return 0; }
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            "${_k}="*) _val="${_line#*=}" ;;
        esac
    done < "$CONF"
    case "$_val" in
        0|1) printf '%s' "$_val" ;;
        *) printf '%s' "$_def" ;;
    esac
}

set_cfg() {
    local _k="$1" _v="$2" _line="" _found=0 _tmp="$CONF.tmp.$$"
    init_state_dir
    : > "$_tmp" 2>/dev/null || return 1
    if [ -r "$CONF" ]; then
        while IFS= read -r _line || [ -n "$_line" ]; do
            case "$_line" in
                "${_k}="*)
                    if [ "$_found" = "0" ]; then
                        printf '%s=%s\n' "$_k" "$_v" >> "$_tmp"
                        _found=1
                    fi
                    ;;
                "") ;;
                *) printf '%s\n' "$_line" >> "$_tmp" ;;
            esac
        done < "$CONF"
    fi
    [ "$_found" = "0" ] && printf '%s=%s\n' "$_k" "$_v" >> "$_tmp"
    chmod 600 "$_tmp" 2>/dev/null
    mv -f "$_tmp" "$CONF" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
    return 0
}

set_prop_safe() {
    local _k="$1" _v="$2"
    if [ -n "$RESETPROP" ]; then
        "$RESETPROP" "$_k" "$_v" >/dev/null 2>&1 && return 0
    fi
    setprop "$_k" "$_v" >/dev/null 2>&1
}

# Parse /proc/<pid>/stat safely -> outputs "<state> <starttime>"
proc_stat_info() {
    local _p="$1" _raw="" _rest="" _st="" _i=0 _tok="" _start=""
    [ -r "/proc/$_p/stat" ] || return 1
    IFS= read -r _raw < "/proc/$_p/stat" 2>/dev/null || return 1
    _rest="${_raw##*) }"
    for _tok in $_rest; do
        _i=$((_i + 1))
        if [ "$_i" -eq 1 ]; then
            _st="$_tok"
        elif [ "$_i" -eq 20 ]; then
            _start="$_tok"
            break
        fi
    done
    [ -n "$_st" ] && [ -n "$_start" ] || return 1
    printf '%s %s' "$_st" "$_start"
}

# Verify <boot_id>:<pid>:<starttime> owner alive (no $$ short-circuit, excludes Z zombie)
owner_is_alive() {
    local _owner="$1" _marker="$2"
    local _cur_bid="" _obid="" _opid="" _ostart="" _rest="" _info="" _pst="" _pstart="" _cmd=""
    [ -n "$_owner" ] || return 1
    _obid="${_owner%%:*}"
    _rest="${_owner#*:}"
    _opid="${_rest%%:*}"
    _ostart="${_rest#*:}"
    case "$_opid" in ''|*[!0-9]*) return 1 ;; esac
    case "$_ostart" in ''|*[!0-9]*) return 1 ;; esac

    _cur_bid=$(read_boot_id)
    [ -n "$_cur_bid" ] && [ "$_obid" = "$_cur_bid" ] || return 1
    kill -0 "$_opid" 2>/dev/null || return 1

    _info=$(proc_stat_info "$_opid") || return 1
    _pst="${_info%% *}"
    _pstart="${_info#* }"
    [ "$_pst" != "Z" ] || return 1
    [ "$_pstart" = "$_ostart" ] || return 1

    if [ -n "$_marker" ]; then
        [ -r "/proc/$_opid/cmdline" ] || return 1
        _cmd=$(tr '\0' ' ' < "/proc/$_opid/cmdline" 2>/dev/null)
        case "$_cmd" in
            *"$_marker"*) return 0 ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

write_lock_owner() {
    local _ldir="$1" _bid="" _info="" _start="" _tmp=""
    _bid=$(read_boot_id)
    _info=$(proc_stat_info "$$") || return 1
    _start="${_info#* }"
    [ -n "$_bid" ] && [ -n "$_start" ] || return 1
    _tmp="$_ldir/owner.tmp.$$"
    printf '%s:%s:%s\n' "$_bid" "$$" "$_start" > "$_tmp" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
    mv -f "$_tmp" "$_ldir/owner" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
    return 0
}

# Atomic mkdir lock with stale lock recovery serialized by .recover
acquire_lock() {
    local _ldir="$1" _marker="$2" _rec="${1}.recover" _owner="" _cur="" _stale=""
    if mkdir "$_ldir" 2>/dev/null; then
        if write_lock_owner "$_ldir"; then
            return 0
        fi
        rm -f "$_ldir/owner" "$_ldir/owner.tmp.$$" 2>/dev/null
        rmdir "$_ldir" 2>/dev/null
        return 1
    fi

    [ -r "$_ldir/owner" ] || return 1
    IFS= read -r _owner < "$_ldir/owner" 2>/dev/null
    if owner_is_alive "$_owner" "$_marker"; then
        return 1
    fi

    mkdir "$_rec" 2>/dev/null || return 1
    IFS= read -r _cur < "$_ldir/owner" 2>/dev/null
    if [ "$_cur" != "$_owner" ] || owner_is_alive "$_cur" "$_marker"; then
        rmdir "$_rec" 2>/dev/null
        return 1
    fi

    _stale="${_ldir}.stale.$$"
    if [ -e "$_stale" ] || ! mv "$_ldir" "$_stale" 2>/dev/null; then
        rmdir "$_rec" 2>/dev/null
        return 1
    fi
    rm -f "$_stale/owner" 2>/dev/null
    rmdir "$_stale" 2>/dev/null
    rmdir "$_rec" 2>/dev/null

    if mkdir "$_ldir" 2>/dev/null; then
        if write_lock_owner "$_ldir"; then
            return 0
        fi
        rm -f "$_ldir/owner" "$_ldir/owner.tmp.$$" 2>/dev/null
        rmdir "$_ldir" 2>/dev/null
    fi
    return 1
}

release_lock() {
    local _ldir="$1" _owner="" _bid="" _info="" _start="" _mine=""
    [ -r "$_ldir/owner" ] || return 0
    IFS= read -r _owner < "$_ldir/owner" 2>/dev/null
    _bid=$(read_boot_id)
    _info=$(proc_stat_info "$$") || return 0
    _start="${_info#* }"
    _mine="${_bid}:$$:${_start}"
    [ "$_owner" = "$_mine" ] || return 0
    rm -f "$_ldir/owner" 2>/dev/null
    rmdir "$_ldir" 2>/dev/null
}

get_lock_pid() {
    local _ldir="$1" _marker="$2" _owner="" _rest="" _pid=""
    [ -r "$_ldir/owner" ] || return 1
    IFS= read -r _owner < "$_ldir/owner" 2>/dev/null
    owner_is_alive "$_owner" "$_marker" || return 1
    _rest="${_owner#*:}"
    _pid="${_rest%%:*}"
    printf '%s' "$_pid"
}

# PD2303 Dual-screen off / AOD check (zero dumpsys power, zero fork on hot path)
_LAST_SS_TS=0
_LAST_SS_VAL=2
is_screen_off() {
    local _d1="" _d2="" _b0="" _b1="" _now=0 _ss=""
    _d1=$(read_sys /sys/class/drm/card0-DSI-1/dpms)
    _d2=$(read_sys /sys/class/drm/card0-DSI-2/dpms)
    _b0=$(read_sys /sys/class/backlight/panel0-backlight/brightness)
    _b1=$(read_sys /sys/class/backlight/panel1-backlight/brightness)
    case "$_b0" in ''|*[!0-9]*) _b0=0 ;; esac
    case "$_b1" in ''|*[!0-9]*) _b1=0 ;; esac

    # Definitely off: neither panel is On and both backlights are 0
    if [ "$_d1" != "On" ] && [ "$_d2" != "On" ] && [ "$_b0" -eq 0 ] && [ "$_b1" -eq 0 ]; then
        return 0
    fi
    # Definitely awake: high brightness on either panel
    if [ "$_b0" -gt 35 ] || [ "$_b1" -gt 35 ]; then
        return 1
    fi
    # Low-brightness / suspected AOD zone: throttled getprop (>=30s)
    _now=$(date +%s 2>/dev/null)
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    if [ $((_now - _LAST_SS_TS)) -ge 30 ]; then
        _ss=$(getprop debug.tracing.screen_state 2>/dev/null)
        case "$_ss" in ''|*[!0-9]*) _ss=2 ;; esac
        _LAST_SS_VAL="$_ss"
        _LAST_SS_TS="$_now"
    fi
    # 1=OFF, 3=DOZE, 4=DOZE_SUSPEND -> treat as screen off
    case "$_LAST_SS_VAL" in
        1|3|4) return 0 ;;
        *) return 1 ;;
    esac
}

# Detach from caller app cgroup so swiping away KernelSU Manager won't SIGKILL background daemon
detach_app_cgroup() {
    local _dcg=""
    for _dcg in \
        /sys/fs/cgroup/cgroup.procs \
        /acct/cgroup.procs \
        /dev/cpuctl/cgroup.procs \
        /dev/cpuset/cgroup.procs \
        /dev/blkio/cgroup.procs \
        /dev/memcg/cgroup.procs \
        /dev/freezer/cgroup.procs
    do
        [ -w "$_dcg" ] && printf '%s' "$$" > "$_dcg" 2>/dev/null
    done
}
