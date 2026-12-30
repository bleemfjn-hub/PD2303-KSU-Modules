#!/system/bin/sh
# pd2303_toolbox/bin/toolbox_daemon.sh - Ultra-light single-instance daemon
# Handles: (1) Charging ETA prediction (sleeps 60s zero-IPC when unplugged)
#          (2) Optional overnight screen-off safe cleanup + vgnss >200MB leak release

SCRIPT_DIR="${0%/*}"
MODDIR="${SCRIPT_DIR%/*}"
. "$MODDIR/bin/lib.sh"

init_state_dir
detach_app_cgroup

if ! acquire_lock "$DAEMON_LOCK" "toolbox_daemon.sh"; then
    exit 0
fi

RUNNING=1
trap 'RUNNING=0' TERM INT HUP
trap 'release_lock "$DAEMON_LOCK"' EXIT

KEY="vivo_battery_predict_value_charging"
BAT="/sys/class/power_supply/battery"
D="$ST/work"
mkdir -p "$D" 2>/dev/null

SPF=200
LAST_CAP=-1
LAST_TS=0
LAST_SIG=""
WAS_ETA_OFF=0
LAST_MAINT_DAY=""
[ -r "$D/last_maint_day" ] && IFS= read -r LAST_MAINT_DAY < "$D/last_maint_day" 2>/dev/null

log_msg "daemon: started pid=$$"

while [ "$RUNNING" = "1" ]; do
    en_eta=$(get_cfg charge_eta 1)
    en_clean=$(get_cfg auto_clean 0)

    # Exit cleanly if neither background duty is enabled (0 resident daemons!)
    if [ "$en_eta" != "1" ] && [ "$en_clean" != "1" ]; then
        log_msg "daemon: no background duty enabled, exiting cleanly"
        break
    fi

    sleep_iv=60

    # --- Duty 1: Charging ETA prediction (zero cat|tr, zero IPC when unplugged) ---
    if [ "$en_eta" = "1" ]; then
        WAS_ETA_OFF=0
        stt=$(read_sys "$BAT/status")
        if [ "$stt" = "Charging" ]; then
            cap=$(read_sys "$BAT/capacity")
            case "$cap" in ''|*[!0-9]*) cap=0 ;; esac
            if [ "$cap" -ge 1 ] && [ "$cap" -lt 100 ]; then
                ts=$(date +%s 2>/dev/null)
                case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
                if [ "$LAST_CAP" -ge 1 ] && [ "$LAST_CAP" -lt "$cap" ] && [ "$LAST_TS" -gt 0 ]; then
                    dc=$((cap - LAST_CAP))
                    dt=$((ts - LAST_TS))
                    if [ "$dc" -gt 0 ] && [ "$dt" -gt 0 ]; then
                        new_spf=$((dt / dc))
                        [ "$new_spf" -lt 40 ] && new_spf=40
                        [ "$new_spf" -gt 600 ] && new_spf=600
                        SPF=$new_spf
                    fi
                fi
                if [ "$cap" != "$LAST_CAP" ]; then
                    LAST_CAP=$cap
                    LAST_TS=$ts
                fi

                ct=$(read_sys "$BAT/charge_type")
                spd=$(read_sys "$BAT/charging_speed")
                case "$spd" in ''|*[!0-9]*) spd=0 ;; esac
                case "$ct" in
                    [Ff]ast*|[Ff][Aa][Ss][Tt]*) cs=12 ;;
                    [Ss]low*|[Ss][Tt][Aa][Nn][Dd][Aa][Rr][Dd]*) cs=11 ;;
                    *)
                        if [ "$spd" -ge 3 ]; then
                            cs=13
                        elif [ "$spd" -eq 2 ]; then
                            cs=12
                        elif [ "$spd" -ge 1 ]; then
                            cs=10
                        else
                            pw=$(read_sys "$BAT/power_now")
                            pw="${pw#-}"
                            case "$pw" in ''|*[!0-9]*) pw=0 ;; esac
                            if [ "$pw" -ge 30000000 ]; then
                                cs=13
                            elif [ "$pw" -ge 15000000 ]; then
                                cs=12
                            else
                                cs=10
                            fi
                        fi
                        ;;
                esac

                if [ "$cap" -ge 80 ]; then
                    t80=$(( (100 - cap) * SPF * 1000 ))
                else
                    t80=$(( (80 - cap) * SPF * 1000 ))
                fi
                t100=$(( (100 - cap) * SPF * 1000 ))
                [ "$t80" -lt 0 ] && t80=0
                [ "$t100" -lt 0 ] && t100=0

                sig="${cs}:${cap}"
                if [ "$sig" != "$LAST_SIG" ]; then
                    json="{\"batteryLevel\":${cap},\"chargeStatus\":${cs},\"chargeValue\":${cs},\"charging\":true,\"chargingLimitValue\":100,\"optimizeChargeStatus\":0,\"predictTimeLevel1\":${t80},\"predictTimeLevel2\":${t100},\"timeSnapshot\":${ts}}"
                    settings put secure "$KEY" "$json" >/dev/null 2>&1
                    LAST_SIG="$sig"
                fi
                sleep_iv=5
            else
                LAST_CAP=-1
                LAST_TS=0
                LAST_SIG=""
            fi
        else
            LAST_CAP=-1
            LAST_TS=0
            LAST_SIG=""
        fi
    else
        if [ "$WAS_ETA_OFF" = "0" ]; then
            settings delete secure "$KEY" >/dev/null 2>&1
            LAST_CAP=-1
            LAST_TS=0
            LAST_SIG=""
            WAS_ETA_OFF=1
        fi
    fi

    # --- Duty 2: Overnight screen-off idle maintenance (02:00..05:59, max once/day) ---
    if [ "$en_clean" = "1" ] && [ "$sleep_iv" -ge 60 ]; then
        hr=$(date +%H 2>/dev/null)
        hr=${hr#0}
        case "$hr" in ''|*[!0-9]*) hr=12 ;; esac
        if [ "$hr" -ge 2 ] && [ "$hr" -le 5 ]; then
            today=$(date +%Y%m%d 2>/dev/null)
            if [ -n "$today" ] && [ "$today" != "$LAST_MAINT_DAY" ]; then
                if is_screen_off; then
                    LAST_MAINT_DAY="$today"
                    printf '%s\n' "$today" > "$D/last_maint_day" 2>/dev/null
                    log_msg "daemon: screen-off overnight maintenance triggered"
                    /system/bin/sh "$MODDIR/bin/toolbox_ctl.sh" clean_now auto >/dev/null 2>&1
                    /system/bin/sh "$MODDIR/bin/toolbox_ctl.sh" release_vgnss auto >/dev/null 2>&1
                fi
            fi
        fi
    fi

    # --- Duty 3: Screen-on self-heal for native PC freeform flags (in case system/PC suite resets them) ---
    if [ "$sleep_iv" -ge 60 ] && [ "$(get_cfg pc_freeform 1)" = "1" ]; then
        if ! is_screen_off; then
            _ff=$(settings get global enable_freeform_support 2>/dev/null)
            if [ "$_ff" != "1" ]; then
                /system/bin/sh "$MODDIR/bin/toolbox_ctl.sh" set pc_freeform 1 >/dev/null 2>&1
            fi
        fi
    fi

    sleep "$sleep_iv"
done

release_lock "$DAEMON_LOCK"
log_msg "daemon: stopped pid=$$"
exit 0
