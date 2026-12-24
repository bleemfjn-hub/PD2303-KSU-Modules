#!/system/bin/sh

# Copyright (C) 2026 bleem (酷安 @skyfjn)
# SPDX-License-Identifier: GPL-3.0-only
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, version 3 of the License.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

# pd2303_toolbox/bin/toolbox_ctl.sh - Single-line ;; encoded WebUI & CLI controller

SCRIPT_DIR="${0%/*}"
MODDIR="${SCRIPT_DIR%/*}"
. "$MODDIR/bin/lib.sh"

init_state_dir

sanitize_val() {
    # Strip newlines and ;; delimiters so single-line ksu.exec protocol never breaks
    printf '%s' "$1" | tr '\r\n' '  ' | sed 's/;;/;/g'
}

daemon_pid() {
    get_lock_pid "$DAEMON_LOCK" "toolbox_daemon.sh"
}

start_daemon_if_needed() {
    local _eta="" _acl="" _pid=""
    _eta=$(get_cfg charge_eta 1)
    _acl=$(get_cfg auto_clean 0)
    if [ "$_eta" != "1" ] && [ "$_acl" != "1" ]; then
        return 0
    fi
    _pid=$(daemon_pid)
    [ -n "$_pid" ] && return 0
    setsid /system/bin/sh "$MODDIR/bin/toolbox_daemon.sh" </dev/null >/dev/null 2>&1 &
}

stop_daemon() {
    local _pid="" _i=0
    _pid=$(daemon_pid)
    [ -n "$_pid" ] || return 0
    kill "$_pid" 2>/dev/null
    while [ "$_i" -lt 4 ] && kill -0 "$_pid" 2>/dev/null; do
        sleep 1
        _i=$((_i + 1))
    done
    kill -9 "$_pid" 2>/dev/null
}

get_updater_uid() {
    local _u=""
    _u=$(stat -c %u /data/data/com.bbk.updater 2>/dev/null)
    case "$_u" in ''|*[!0-9]*) _u="" ;; esac
    # Safety guard: only allow dedicated app UID (>= 10000), never system uid 1000
    if [ -n "$_u" ] && [ "$_u" -ge 10000 ]; then
        printf '%s' "$_u"
    fi
}

apply_block_ota() {
    local _v="$1" _uid=""
    _uid=$(get_updater_uid)
    if [ "$_v" = "1" ]; then
        cmd appops set com.bbk.updater RUN_IN_BACKGROUND deny >/dev/null 2>&1
        cmd appops set com.bbk.updater RUN_ANY_IN_BACKGROUND deny >/dev/null 2>&1
        cmd appops set com.bbk.updater POST_NOTIFICATION ignore >/dev/null 2>&1
        cmd appops set com.bbk.updater WAKE_LOCK ignore >/dev/null 2>&1
        settings put global ota_disable_automatic_update 1 >/dev/null 2>&1
        settings put global vivo_update_auto_download 0 >/dev/null 2>&1
        settings put global vivo_osupdater_accept_remind 0 >/dev/null 2>&1
        settings put global vivo_update_intelligent_installation 0 >/dev/null 2>&1
        settings put global vivo_update_available 0 >/dev/null 2>&1
        if [ -n "$_uid" ]; then
            iptables -C OUTPUT -m owner --uid-owner "$_uid" -j REJECT >/dev/null 2>&1 || \
                iptables -I OUTPUT 1 -m owner --uid-owner "$_uid" -j REJECT >/dev/null 2>&1
            ip6tables -C OUTPUT -m owner --uid-owner "$_uid" -j REJECT >/dev/null 2>&1 || \
                ip6tables -I OUTPUT 1 -m owner --uid-owner "$_uid" -j REJECT >/dev/null 2>&1
        fi
        am force-stop com.bbk.updater >/dev/null 2>&1
        log_msg "ota: blocked com.bbk.updater (uid=${_uid:-na} net-reject+appops+settings)"
    else
        if [ -n "$_uid" ]; then
            while iptables -D OUTPUT -m owner --uid-owner "$_uid" -j REJECT >/dev/null 2>&1; do :; done
            while ip6tables -D OUTPUT -m owner --uid-owner "$_uid" -j REJECT >/dev/null 2>&1; do :; done
        fi
        cmd appops set com.bbk.updater RUN_IN_BACKGROUND allow >/dev/null 2>&1
        cmd appops set com.bbk.updater RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
        cmd appops set com.bbk.updater POST_NOTIFICATION allow >/dev/null 2>&1
        cmd appops set com.bbk.updater WAKE_LOCK allow >/dev/null 2>&1
        settings put global ota_disable_automatic_update 0 >/dev/null 2>&1
        settings put global vivo_osupdater_accept_remind 1 >/dev/null 2>&1
        log_msg "ota: restored com.bbk.updater"
    fi
}

apply_block_install_scan() {
    local _v="$1"
    if [ "$_v" = "1" ]; then
        set_prop_safe persist.vivo.appstore_intercept no
        set_prop_safe persist.vivo.web_intercept no
        set_prop_safe persist.sys.vivo.appstore.check_support 0
        set_prop_safe persist.vivo.install.account.verify 0
        settings put global verifier_verify_adb_installs 0 >/dev/null 2>&1
        settings put global package_verifier_user_consent -1 >/dev/null 2>&1
        log_msg "install_scan: disabled intercept & verifier"
    else
        set_prop_safe persist.vivo.appstore_intercept yes
        set_prop_safe persist.vivo.web_intercept yes
        set_prop_safe persist.sys.vivo.appstore.check_support 1
        settings put global package_verifier_user_consent 1 >/dev/null 2>&1
        log_msg "install_scan: restored stock"
    fi
}

apply_bt_noresample() {
    local _v="$1"
    if [ "$_v" = "1" ]; then
        set_prop_safe persist.vivo.audio.feature.bluetooth.noresample.enable true
        log_msg "bt_noresample: enabled"
    else
        set_prop_safe persist.vivo.audio.feature.bluetooth.noresample.enable false
        log_msg "bt_noresample: disabled"
    fi
}

apply_pc_freeform() {
    local _v="$1" _bak="$ST/work/orig_pc_freeform.conf" _k="" _cur="" _line="" _val=""
    mkdir -p "$ST/work" 2>/dev/null
    if [ "$_v" = "1" ]; then
        if [ ! -s "$_bak" ]; then
            : > "$_bak.tmp.$$" 2>/dev/null
            for _k in enable_freeform_support force_resizable_activities enable_non_resizable_multi_window force_desktop_mode_on_external_displays; do
                _cur=$(settings get global "$_k" 2>/dev/null)
                printf '%s=%s\n' "$_k" "$_cur" >> "$_bak.tmp.$$" 2>/dev/null
            done
            mv -f "$_bak.tmp.$$" "$_bak" 2>/dev/null
        fi
        for _k in enable_freeform_support force_resizable_activities enable_non_resizable_multi_window force_desktop_mode_on_external_displays; do
            settings put global "$_k" 1 >/dev/null 2>&1
        done
        log_msg "pc_freeform: enabled (native desktop freeform & resizable)"
    else
        if [ -r "$_bak" ]; then
            while IFS= read -r _line || [ -n "$_line" ]; do
                _k="${_line%%=*}"
                _val="${_line#*=}"
                [ -n "$_k" ] || continue
                if [ -z "$_val" ] || [ "$_val" = "null" ]; then
                    settings delete global "$_k" </dev/null >/dev/null 2>&1
                else
                    settings put global "$_k" "$_val" </dev/null >/dev/null 2>&1
                fi
            done < "$_bak"
        else
            for _k in enable_freeform_support force_resizable_activities enable_non_resizable_multi_window force_desktop_mode_on_external_displays; do
                settings put global "$_k" 0 >/dev/null 2>&1
            done
        fi
        log_msg "pc_freeform: restored stock"
    fi
}

apply_charge_eta() {
    local _v="$1"
    if [ "$_v" = "1" ]; then
        set_prop_safe persist.vivo.predict_chg_time 1
        start_daemon_if_needed
        log_msg "charge_eta: enabled"
    else
        set_prop_safe persist.vivo.predict_chg_time 0
        settings delete secure vivo_battery_predict_value_charging >/dev/null 2>&1
        if [ "$(get_cfg auto_clean 0)" != "1" ]; then
            stop_daemon
        fi
        log_msg "charge_eta: disabled"
    fi
}

do_fix_zombies() {
    stop vivo-capacity_key-hal-1-0 2>/dev/null
    stop vendor.modemManager 2>/dev/null
    log_msg "zombies: stopped capacity_key & modemManager"
    printf 'ok=1;;msg=已停止 5 秒空转僵尸服务\n'
}

vgnss_mem_kb() {
    local _p="" _swap=0 _rss=0 _line="" _val=""
    _p=$(pidof vendor.vivo.hardware.vgnss@1.0-service 2>/dev/null)
    _p=${_p%% *}
    case "$_p" in ''|*[!0-9]*) printf '0 0'; return 0 ;; esac
    if [ -r "/proc/$_p/smaps_rollup" ]; then
        while IFS= read -r _line; do
            case "$_line" in
                SwapPss:*)
                    _val=${_line#SwapPss:}
                    _val=${_val%kB*}
                    _val=$(printf '%s' "$_val" | tr -d ' \t')
                    case "$_val" in ''|*[!0-9]*) _val=0 ;; esac
                    _swap=$_val
                    ;;
                Rss:*)
                    _val=${_line#Rss:}
                    _val=${_val%kB*}
                    _val=$(printf '%s' "$_val" | tr -d ' \t')
                    case "$_val" in ''|*[!0-9]*) _val=0 ;; esac
                    _rss=$_val
                    ;;
            esac
        done < "/proc/$_p/smaps_rollup"
    fi
    printf '%s %s' "$_swap" "$_rss"
}

do_release_vgnss() {
    local _mode="${1:-manual}" _before="" _bswap=0 _after="" _aswap=0
    _before=$(vgnss_mem_kb)
    _bswap=${_before%% *}
    if [ "$_mode" = "auto" ] && [ "$_bswap" -lt 204800 ]; then
        printf 'ok=1;;skipped=1;;swap_mb=%s\n' "$((_bswap / 1024))"
        return 0
    fi
    stop vgnss-hal-1-0 2>/dev/null
    sleep 1
    start vgnss-hal-1-0 2>/dev/null
    sleep 1
    _after=$(vgnss_mem_kb)
    _aswap=${_after%% *}
    log_msg "vgnss: restarted ($_mode) swap $((_bswap / 1024))MB -> $((_aswap / 1024))MB"
    printf 'ok=1;;before_mb=%s;;after_mb=%s;;msg=vgnss SwapPss 已从 %sMB 降至 %sMB\n' \
        "$((_bswap / 1024))" "$((_aswap / 1024))" "$((_bswap / 1024))" "$((_aswap / 1024))"
}

get_crashed_a11y() {
    dumpsys accessibility 2>/dev/null | awk '
        /Crashed services:\{/ {
            sub(/.*Crashed services:\{/, "")
            sub(/\}.*/, "")
            gsub(/[\{\} ]/, "")
            if (length($0) > 0) print $0
            exit
        }
    '
}

do_fix_a11y() {
    local _crashed="" _cur="" _new="" _ifs_old="" _svc="" _spkg="" _c="" _cpkg="" _hit=0 _removed=0
    _crashed=$(get_crashed_a11y)
    if [ -z "$_crashed" ]; then
        printf 'ok=1;;removed=0;;msg=当前无已崩溃的无障碍服务\n'
        return 0
    fi
    _cur=$(settings get secure enabled_accessibility_services 2>/dev/null)
    [ "$_cur" = "null" ] && _cur=""
    _ifs_old="$IFS"
    IFS=":"
    for _svc in $_cur; do
        [ -n "$_svc" ] || continue
        _spkg="${_svc%%/*}"
        _hit=0
        IFS=","
        for _c in $_crashed; do
            _cpkg="${_c%%/*}"
            if [ "$_svc" = "$_c" ] || [ -n "$_spkg" -a "$_spkg" = "$_cpkg" ]; then
                _hit=1
                break
            fi
        done
        IFS=":"
        if [ "$_hit" = "1" ]; then
            _removed=$((_removed + 1))
        else
            if [ -z "$_new" ]; then
                _new="$_svc"
            else
                _new="${_new}:${_svc}"
            fi
        fi
    done
    IFS="$_ifs_old"
    if [ "$_removed" -gt 0 ]; then
        if [ -n "$_new" ]; then
            settings put secure enabled_accessibility_services "$_new" >/dev/null 2>&1
        else
            settings delete secure enabled_accessibility_services >/dev/null 2>&1
        fi
        log_msg "a11y: removed $_removed crashed service(s): $_crashed"
        printf 'ok=1;;removed=%s;;msg=已清理 %s 个崩溃无障碍服务\n' "$_removed" "$_removed"
    else
        printf 'ok=1;;removed=0;;msg=启用列表中未命中崩溃项\n'
    fi
}

is_protected_pkg() {
    case "$1" in
        com.tencent.mm|com.tencent.mobileqq|org.telegram.messenger|org.telegram.messenger.web|com.whatsapp|me.weishu.kernelsu)
            return 0 ;;
        *) return 1 ;;
    esac
}

do_clean_now() {
    local _mode="${1:-manual}" _before_kb=0 _after_kb=0 _freed_kb=0 _cnt=0 _d="" _pkg="" _now=""
    if ! acquire_lock "$CLEAN_LOCK" "toolbox_ctl.sh"; then
        printf 'ok=0;;msg=清理任务正在执行中\n'
        return 0
    fi
    trap 'release_lock "$CLEAN_LOCK"' EXIT

    _before_kb=$(df -k /data 2>/dev/null | tail -n 1 | awk '{print $4}')
    case "$_before_kb" in ''|*[!0-9]*) _before_kb=0 ;; esac

    # 1) Safe system crash/log dumps (never touch /data/adb or user media/Download)
    for _d in /data/anr /data/tombstones /data/log /data/vivo/log; do
        [ -d "$_d" ] && [ ! -L "$_d" ] || continue
        find "$_d" -maxdepth 2 -type f -delete 2>/dev/null
        _cnt=$((_cnt + 1))
    done

    # 2) Unused OTA package cache if OTA blocking is active
    if [ "$(get_cfg block_ota 1)" = "1" ] && [ -d /data/ota_package ]; then
        find /data/ota_package -maxdepth 2 -type f -delete 2>/dev/null
    fi

    # 3) Safe regenerable app cache directories (skip protected chat/root apps)
    for _d in /data/data/*/cache /data/data/*/code_cache /data/media/0/Android/data/*/cache; do
        [ -d "$_d" ] && [ ! -L "$_d" ] || continue
        _pkg="${_d%/*}"
        _pkg="${_pkg##*/}"
        is_protected_pkg "$_pkg" && continue
        find "$_d" -mindepth 1 -maxdepth 4 -type f -delete 2>/dev/null
        _cnt=$((_cnt + 1))
    done

    _after_kb=$(df -k /data 2>/dev/null | tail -n 1 | awk '{print $4}')
    case "$_after_kb" in ''|*[!0-9]*) _after_kb=$_before_kb ;; esac
    _freed_kb=$((_after_kb - _before_kb))
    [ "$_freed_kb" -lt 0 ] && _freed_kb=0

    _now=$(date '+%m-%d %H:%M')
    printf 'last_time=%s\nlast_freed_kb=%s\nlast_targets=%s\n' "$_now" "$_freed_kb" "$_cnt" > "$STATS_FILE" 2>/dev/null
    log_msg "clean($_mode): scanned=$_cnt freed=${_freed_kb}KB"

    release_lock "$CLEAN_LOCK"
    trap - EXIT
    printf 'ok=1;;freed_mb=%s;;freed_kb=%s;;targets=%s;;time=%s;;msg=清理完成，释放约 %s MB\n' \
        "$((_freed_kb / 1024))" "$_freed_kb" "$_cnt" "$_now" "$((_freed_kb / 1024))"
}

do_scan_space() {
    # Strictly read-only Top 10 space consumers under /data/media/0
    local _dirs="" _files="" _line="" _mb="" _p="" _out=""
    _dirs=$(du -sk /data/media/0/* /data/media/0/Android/data/* 2>/dev/null | sort -rn | head -n 10)
    while IFS= read -r _line; do
        [ -n "$_line" ] || continue
        _mb=$(printf '%s' "$_line" | awk '{printf "%d", $1/1024}')
        _p=$(printf '%s' "$_line" | awk '{$1=""; sub(/^[ \t]+/, ""); print}')
        [ "$_mb" -gt 0 ] || continue
        _p=$(sanitize_val "$_p")
        if [ -z "$_out" ]; then
            _out="dir|${_mb}|${_p}"
        else
            _out="${_out}@@dir|${_mb}|${_p}"
        fi
    done <<EOF_DIRS
$_dirs
EOF_DIRS

    _files=$(find /data/media/0 -maxdepth 4 -type f -size +300M -exec du -sk {} + 2>/dev/null | sort -rn | head -n 5)
    while IFS= read -r _line; do
        [ -n "$_line" ] || continue
        _mb=$(printf '%s' "$_line" | awk '{printf "%d", $1/1024}')
        _p=$(printf '%s' "$_line" | awk '{$1=""; sub(/^[ \t]+/, ""); print}')
        [ "$_mb" -gt 0 ] || continue
        _p=$(sanitize_val "$_p")
        if [ -z "$_out" ]; then
            _out="file|${_mb}|${_p}"
        else
            _out="${_out}@@file|${_mb}|${_p}"
        fi
    done <<EOF_FILES
$_files
EOF_FILES

    printf 'ok=1;;items=%s\n' "$_out"
}

do_apply_all() {
    init_state_dir
    /system/bin/sh "$MODDIR/bin/ftconf.sh" apply >/dev/null 2>&1
    apply_block_ota "$(get_cfg block_ota 1)"
    apply_block_install_scan "$(get_cfg block_install_scan 1)"
    apply_bt_noresample "$(get_cfg bt_noresample 0)"
    apply_pc_freeform "$(get_cfg pc_freeform 1)"
    apply_charge_eta "$(get_cfg charge_eta 1)"
    if [ "$(get_cfg stop_zombies 1)" = "1" ]; then
        stop vivo-capacity_key-hal-1-0 2>/dev/null
        stop vendor.modemManager 2>/dev/null
    fi
    start_daemon_if_needed
    log_msg "apply_all: completed"
    printf 'ok=1;;msg=全部配置已应用\n'
}

do_restore_all() {
    stop_daemon
    /system/bin/sh "$MODDIR/bin/ftconf.sh" off >/dev/null 2>&1
    apply_block_ota 0
    apply_block_install_scan 0
    apply_bt_noresample 0
    apply_pc_freeform 0
    set_prop_safe persist.vivo.predict_chg_time 0
    settings delete secure vivo_battery_predict_value_charging >/dev/null 2>&1
    for _k in pbr sleep_screen wp3d charge_eta multi4 pcmode pc_freeform borderlight bt_noresample block_ota block_install_scan stop_zombies auto_clean; do
        set_cfg "$_k" 0
    done
    log_msg "restore_all: restored to stock"
    printf 'ok=1;;msg=已一键还原为原厂默认状态（配置表项需软重启完全生效）\n'
}

do_set() {
    local _k="$1" _v="$2" _need_reboot=0
    case "$_v" in 0|1) ;; *) printf 'ok=0;;msg=非法开关值\n'; return 2 ;; esac
    case "$_k" in
        pbr|sleep_screen|wp3d|multi4|pcmode|borderlight)
            set_cfg "$_k" "$_v" || { printf 'ok=0;;msg=写入配置失败\n'; return 1; }
            /system/bin/sh "$MODDIR/bin/ftconf.sh" apply >/dev/null 2>&1
            _need_reboot=1
            ;;
        charge_eta)
            set_cfg "$_k" "$_v"
            apply_charge_eta "$_v"
            ;;
        bt_noresample)
            set_cfg "$_k" "$_v"
            apply_bt_noresample "$_v"
            ;;
        pc_freeform)
            set_cfg "$_k" "$_v"
            apply_pc_freeform "$_v"
            ;;
        block_ota)
            set_cfg "$_k" "$_v"
            apply_block_ota "$_v"
            ;;
        block_install_scan)
            set_cfg "$_k" "$_v"
            apply_block_install_scan "$_v"
            ;;
        stop_zombies)
            set_cfg "$_k" "$_v"
            [ "$_v" = "1" ] && { stop vivo-capacity_key-hal-1-0 2>/dev/null; stop vendor.modemManager 2>/dev/null; }
            ;;
        auto_clean)
            set_cfg "$_k" "$_v"
            if [ "$_v" = "1" ]; then
                start_daemon_if_needed
            elif [ "$(get_cfg charge_eta 1)" != "1" ]; then
                stop_daemon
            fi
            ;;
        *)
            printf 'ok=0;;msg=未知配置项\n'
            return 2
            ;;
    esac
    log_msg "set: ${_k}=${_v}"
    printf 'ok=1;;key=%s;;val=%s;;reboot=%s\n' "$_k" "$_v" "$_need_reboot"
}

do_status_ui() {
    local _dpid="" _up_raw="" _up_sec=0 _up_d=0 _up_h=0 _up_str=""
    local _df="" _tot_gb="" _used_gb="" _avail_gb="" _pct=0
    local _vg="" _vg_swap=0 _vg_rss=0 _z_cap="" _z_mod="" _z_bad=0
    local _dbx_24h=0 _a11y_bad="" _ft_mnt=0 _ota_dis=0
    local _cl_time="尚未执行" _cl_mb=0 _line=""

    _dpid=$(daemon_pid)
    [ -z "$_dpid" ] && _dpid="0"

    IFS= read -r _up_raw < /proc/uptime 2>/dev/null
    _up_sec=${_up_raw%%.*}
    case "$_up_sec" in ''|*[!0-9]*) _up_sec=0 ;; esac
    _up_d=$((_up_sec / 86400))
    _up_h=$(( (_up_sec % 86400) / 3600 ))
    _up_str="${_up_d}天${_up_h}时"

    _df=$(df -k /data 2>/dev/null | tail -n 1)
    _tot_gb=$(printf '%s' "$_df" | awk '{printf "%.1f", $2/1048576}')
    _used_gb=$(printf '%s' "$_df" | awk '{printf "%.1f", $3/1048576}')
    _avail_gb=$(printf '%s' "$_df" | awk '{printf "%.1f", $4/1048576}')
    _pct=$(printf '%s' "$_df" | awk '{gsub(/%/,"",$5); print $5}')
    case "$_pct" in ''|*[!0-9]*) _pct=0 ;; esac

    _vg=$(vgnss_mem_kb)
    _vg_swap=$(( ${_vg%% *} / 1024 ))
    _vg_rss=$(( ${_vg#* } / 1024 ))

    _z_cap=$(getprop init.svc.vivo-capacity_key-hal-1-0 2>/dev/null)
    _z_mod=$(getprop init.svc.vendor.modemManager 2>/dev/null)
    [ "$_z_cap" = "restarting" ] || [ "$_z_cap" = "running" ] && _z_bad=$((_z_bad + 1))
    [ "$_z_mod" = "restarting" ] || [ "$_z_mod" = "running" ] && _z_bad=$((_z_bad + 1))

    _dbx_24h=$(find /data/system/dropbox -maxdepth 1 -type f -mtime -1 \( -name '*watchdog*' -o -name 'SYSTEM_RESTART*' \) 2>/dev/null | wc -l)
    _dbx_24h=${_dbx_24h##* }
    case "$_dbx_24h" in ''|*[!0-9]*) _dbx_24h=0 ;; esac

    _a11y_bad=$(sanitize_val "$(get_crashed_a11y)")

    grep -q " /vendor/etc/vivo_config.ini " /proc/self/mountinfo 2>/dev/null && _ft_mnt=1
    cmd appops get com.bbk.updater RUN_IN_BACKGROUND 2>/dev/null | grep -q "deny" && _ota_dis=1

    if [ -r "$STATS_FILE" ]; then
        while IFS= read -r _line; do
            case "$_line" in
                last_time=*) _cl_time="${_line#*=}" ;;
                last_freed_kb=*) _cl_mb=$(( ${_line#*=} / 1024 )) ;;
            esac
        done < "$STATS_FILE"
    fi

    printf 'ok=1;;dpid=%s;;uptime=%s;;disk_tot=%s;;disk_used=%s;;disk_avail=%s;;disk_pct=%s;;vgnss_swap=%s;;vgnss_rss=%s;;z_cap=%s;;z_mod=%s;;z_bad=%s;;dbx_24h=%s;;a11y_bad=%s;;ft_mnt=%s;;ota_dis=%s;;cl_time=%s;;cl_mb=%s;;pbr=%s;;sleep_screen=%s;;wp3d=%s;;charge_eta=%s;;multi4=%s;;pcmode=%s;;pc_freeform=%s;;borderlight=%s;;bt_noresample=%s;;block_ota=%s;;block_install_scan=%s;;stop_zombies=%s;;auto_clean=%s\n' \
        "$_dpid" "$_up_str" "$_tot_gb" "$_used_gb" "$_avail_gb" "$_pct" \
        "$_vg_swap" "$_vg_rss" "${_z_cap:-stopped}" "${_z_mod:-stopped}" "$_z_bad" \
        "$_dbx_24h" "$_a11y_bad" "$_ft_mnt" "$_ota_dis" "$(sanitize_val "$_cl_time")" "$_cl_mb" \
        "$(get_cfg pbr 1)" "$(get_cfg sleep_screen 1)" "$(get_cfg wp3d 1)" "$(get_cfg charge_eta 1)" \
        "$(get_cfg multi4 1)" "$(get_cfg pcmode 0)" "$(get_cfg pc_freeform 1)" "$(get_cfg borderlight 0)" "$(get_cfg bt_noresample 0)" \
        "$(get_cfg block_ota 1)" "$(get_cfg block_install_scan 1)" "$(get_cfg stop_zombies 1)" "$(get_cfg auto_clean 0)"
}

do_log_ui() {
    local _txt=""
    if [ -r "$LOG" ]; then
        _txt=$(tail -n 40 "$LOG" 2>/dev/null | sed 's/;;/;/g' | awk '{printf "%s\\n", $0}')
    else
        _txt="(暂无日志)"
    fi
    printf 'ok=1;;log=%s\n' "$_txt"
}

case "$1" in
    status_ui)      do_status_ui ;;
    set)            do_set "$2" "$3" ;;
    apply_all)      do_apply_all ;;
    fix_zombies)    do_fix_zombies ;;
    release_vgnss)  do_release_vgnss "$2" ;;
    fix_a11y)       do_fix_a11y ;;
    clean_now)      do_clean_now "$2" ;;
    scan_space)     do_scan_space ;;
    restore_all)    do_restore_all ;;
    log_ui)         do_log_ui ;;
    *)              printf 'ok=0;;msg=usage\n'; exit 2 ;;
esac
