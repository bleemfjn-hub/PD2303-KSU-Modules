#!/system/bin/sh
# ctl.sh - PD2303 线性马达果味触感控制中心（0 常驻守护，免重启热切换）

SCRIPT_DIR="${0%/*}"
. "$SCRIPT_DIR/common.sh"
. "$SCRIPT_DIR/waves.sh"

# 判断某个 effect ID 是否在当前分场景开关内启用
effect_enabled_by_scope() {
  case "$1" in
    3) [ "$SC_KBD" = "1" ] && return 0 || return 1 ;;
    1) [ "$SC_NAV" = "1" ] && return 0 || return 1 ;;
    *) [ "$SC_SYS" = "1" ] && return 0 || return 1 ;;
  esac
}

# 按白名单读取自定义波形变量（零 eval）
get_custom_wave() {
  case "$1" in
    1) printf '%s' "$CWAVE_1" ;;
    2) printf '%s' "$CWAVE_2" ;;
    3) printf '%s' "$CWAVE_3" ;;
    4) printf '%s' "$CWAVE_4" ;;
    5) printf '%s' "$CWAVE_5" ;;
    6) printf '%s' "$CWAVE_6" ;;
    7) printf '%s' "$CWAVE_7" ;;
    8) printf '%s' "$CWAVE_8" ;;
  esac
}

# 单独应用 effect2（供 A/B 对比使用，不刷屏日志也不重写其余 7 通道）
apply_effect2_only() {
  local wave vmax
  if [ "$PROFILE" = "stock" ]; then
    restore_effect 2
    return $?
  fi
  if ! effect_enabled_by_scope 2; then
    restore_effect 2
    return $?
  fi
  if [ "$PROFILE" = "custom" ] && [ -f "$CUSTOM_FILE" ]; then
    . "$CUSTOM_FILE" 2>/dev/null
    vmax="$(clamp_int "$CUSTOM_VMAX" "$VMAX_MIN" "$VMAX_MAX")"
    wave="$(get_custom_wave 2)"
  else
    vmax="$(get_preset_vmax "$PROFILE")"
    wave="$(get_preset_wave "$PROFILE" 2)"
  fi
  if [ -n "$wave" ]; then
    write_effect 2 "$wave" "$vmax" "$HW_BRAKE"
  else
    restore_effect 2
  fi
}

# 将当前配置对应的波形与参数一次性写入内核（统计失败次数并记录明确日志）
apply_current_config() {
  ensure_baseline || return 1
  if [ ! -w "$HAPTICS_DBG/effect2/fifo/samples" ]; then
    log_msg "ERR: debugfs 波形节点不可写"
    return 1
  fi

  local id wave vmax errs=0
  if [ "$PROFILE" = "stock" ]; then
    for id in $EFFECT_IDS; do
      restore_effect "$id" || errs=$((errs + 1))
    done
    if [ "$errs" -gt 0 ]; then
      log_msg "WARN: 切换原厂还原 (stock) 完成，但有 $errs 个通道失败"
      return 1
    fi
    log_msg "OK: 已切换为原厂还原 (stock)"
    return 0
  fi

  if [ "$PROFILE" = "custom" ] && [ -f "$CUSTOM_FILE" ]; then
    . "$CUSTOM_FILE" 2>/dev/null
    vmax="$(clamp_int "$CUSTOM_VMAX" "$VMAX_MIN" "$VMAX_MAX")"
    for id in $EFFECT_IDS; do
      if effect_enabled_by_scope "$id"; then
        wave="$(get_custom_wave "$id")"
        if [ -n "$wave" ]; then
          write_effect "$id" "$wave" "$vmax" "$HW_BRAKE" || errs=$((errs + 1))
        else
          restore_effect "$id" || errs=$((errs + 1))
        fi
      else
        restore_effect "$id" || errs=$((errs + 1))
      fi
    done
    if [ "$errs" -gt 0 ]; then
      log_msg "WARN: 应用自定义精调部分失败 (errs=$errs sharp=$CUSTOM_SHARP brake=$CUSTOM_BRAKE vmax=$vmax)"
      return 1
    fi
    log_msg "OK: 已应用自定义精调 (sharp=$CUSTOM_SHARP brake=$CUSTOM_BRAKE vmax=$vmax hw_brake=$HW_BRAKE)"
    return 0
  fi

  vmax="$(get_preset_vmax "$PROFILE")"
  for id in $EFFECT_IDS; do
    if effect_enabled_by_scope "$id"; then
      wave="$(get_preset_wave "$PROFILE" "$id")"
      if [ -n "$wave" ]; then
        write_effect "$id" "$wave" "$vmax" "$HW_BRAKE" || errs=$((errs + 1))
      else
        restore_effect "$id" || errs=$((errs + 1))
      fi
    else
      restore_effect "$id" || errs=$((errs + 1))
    fi
  done
  if [ "$errs" -gt 0 ]; then
    log_msg "WARN: 应用预设 $PROFILE 部分失败 (errs=$errs vmax=$vmax)"
    return 1
  fi
  log_msg "OK: 已应用预设 $PROFILE (vmax=$vmax hw_brake=$HW_BRAKE sc=$SC_KBD/$SC_NAV/$SC_SYS)"
  return 0
}

# 100% 无损还原原厂（波形 + 刹车 + 系统无级触感强度）
do_revert() {
  ensure_baseline
  load_cfg
  PROFILE="stock"
  save_cfg
  local id
  for id in $EFFECT_IDS; do
    restore_effect "$id"
  done
  if [ -f "$BASE_DIR/stepless_intensity" ]; then
    local st
    st="$(cat "$BASE_DIR/stepless_intensity" 2>/dev/null | tr -d ' \r\n')"
    case "$st" in
      ''|*[!0-9]*) ;;
      *) settings put secure haptic_feedback_intensity_stepless "$st" 2>/dev/null ;;
    esac
  fi
  log_msg "OK: 一键无损还原原厂完成 (effect1-8 + stepless)"
  printf 'OK:reverted\n'
}

# 实时试震（使用 USAGE_TOUCH=18 还原真实日常交互力度）
do_test_vib() {
  local mode="$1"
  case "$mode" in
    tick)
      cmd vibrator_manager synced -f -u 18 prebaked 2 >/dev/null 2>&1
      printf 'OK:vib_tick\n'
      ;;
    nav)
      cmd vibrator_manager synced -f -u 18 prebaked 0 >/dev/null 2>&1
      printf 'OK:vib_nav\n'
      ;;
    kbd)
      cmd vibrator_manager synced -f -u 18 prebaked 3 >/dev/null 2>&1
      sleep 0.09
      cmd vibrator_manager synced -f -u 18 prebaked 3 >/dev/null 2>&1
      sleep 0.09
      cmd vibrator_manager synced -f -u 18 prebaked 3 >/dev/null 2>&1
      printf 'OK:vib_kbd\n'
      ;;
    heavy)
      cmd vibrator_manager synced -f -u 18 prebaked 4 >/dev/null 2>&1
      printf 'OK:vib_heavy\n'
      ;;
    ab_compare)
      ensure_baseline
      load_cfg
      # 仅临时切换 effect2 对比，不刷屏日志也不惊动其余通道
      restore_effect 2 >/dev/null 2>&1
      cmd vibrator_manager synced -f -u 18 prebaked 2 >/dev/null 2>&1
      sleep 0.36
      apply_effect2_only >/dev/null 2>&1
      cmd vibrator_manager synced -f -u 18 prebaked 2 >/dev/null 2>&1
      printf 'OK:vib_ab\n'
      ;;
    *)
      printf 'ERR:unknown_vib_mode\n'
      ;;
  esac
}

# 校验采样字符串仅包含合法有符号整数（强制 int 取整、钳位 -127..127、单行输出）
sanitize_wave() {
  awk '{
    for (i=1; i<=NF && n<280; i++) {
      v=int($i + 0);
      if (v > 127) v = 127;
      if (v < -127) v = -127;
      out = (n==0 ? v : out " " v);
      n++;
    }
  }
  END { print out; }'
}

cmd="$1"
shift

case "$cmd" in
  boot_apply)
    ensure_baseline
    load_cfg
    if [ "$AUTOSTART" = "1" ]; then
      apply_current_config
    else
      log_msg "INFO: autostart=0，开机跳过写入"
    fi
    ;;

  apply)
    p="$1"
    case "$p" in
      stock|crisp_apple|soft_fine|punchy_tight|custom) ;;
      *) log_msg "ERR: apply 非法档位 ($p)"; printf 'ERR:invalid_profile\n'; exit 1 ;;
    esac
    load_cfg
    PROFILE="$p"
    save_cfg
    if apply_current_config; then
      printf 'OK:applied_%s\n' "$p"
    else
      printf 'ERR:apply_failed\n'
      exit 1
    fi
    ;;

  set_opt)
    k="$1"
    v="$2"
    load_cfg
    case "$k" in
      hw_brake)  [ "$v" = "1" ] && HW_BRAKE="1" || HW_BRAKE="0" ;;
      sc_kbd)    [ "$v" = "1" ] && SC_KBD="1" || SC_KBD="0" ;;
      sc_nav)    [ "$v" = "1" ] && SC_NAV="1" || SC_NAV="0" ;;
      sc_sys)    [ "$v" = "1" ] && SC_SYS="1" || SC_SYS="0" ;;
      autostart) [ "$v" = "1" ] && AUTOSTART="1" || AUTOSTART="0" ;;
      stepless)
        ensure_baseline
        v="$(clamp_int "$v" 1 255)"
        settings put secure haptic_feedback_intensity_stepless "$v" 2>/dev/null
        log_msg "OK: 系统无级触感强度设为 $v/255"
        printf 'OK:stepless_%s\n' "$v"
        exit 0
        ;;
      *)
        log_msg "ERR: set_opt 未知参数 ($k=$v)"
        printf 'ERR:unknown_opt\n'
        exit 1
        ;;
    esac
    save_cfg
    log_msg "OK: 选项更新 $k=$v"
    if [ "$k" != "autostart" ]; then
      if ! apply_current_config >/dev/null 2>&1; then
        printf 'ERR:apply_opt_failed\n'
        exit 1
      fi
    fi
    printf 'OK:opt_%s_%s\n' "$k" "$v"
    ;;

  apply_custom)
    # 用法: apply_custom <sharp> <brake_pct> <vmax> <w1|w2|w3|w4|w5|w6|w7|w8>
    ensure_baseline || { log_msg "ERR: apply_custom 基线封存失败"; printf 'ERR:baseline_fail\n'; exit 1; }
    load_cfg
    CUSTOM_SHARP="$(clamp_int "$1" 65 120)"
    CUSTOM_BRAKE="$(clamp_int "$2" 10 40)"
    CUSTOM_VMAX="$(clamp_int "$3" "$VMAX_MIN" "$VMAX_MAX")"
    payload="$4"
    if [ -z "$payload" ]; then
      log_msg "ERR: apply_custom 波形负载为空"
      printf 'ERR:empty_wave\n'
      exit 1
    fi
    : > "$CUSTOM_FILE.tmp"
    idx=1
    OLD_IFS="$IFS"
    set -f
    IFS='|'
    for seg in $payload; do
      IFS="$OLD_IFS"
      clean="$(printf '%s' "$seg" | sanitize_wave)"
      printf "CWAVE_%d='%s'\n" "$idx" "$clean" >> "$CUSTOM_FILE.tmp"
      idx=$((idx + 1))
      IFS='|'
    done
    IFS="$OLD_IFS"
    set +f
    if [ "$idx" -lt 9 ]; then
      rm -f "$CUSTOM_FILE.tmp"
      log_msg "ERR: apply_custom 波形通道不足 (got=$((idx - 1)))"
      printf 'ERR:incomplete_waves\n'
      exit 1
    fi
    mv -f "$CUSTOM_FILE.tmp" "$CUSTOM_FILE"
    PROFILE="custom"
    save_cfg
    if apply_current_config; then
      printf 'OK:custom_applied\n'
    else
      log_msg "ERR: apply_custom 写入内核失败"
      printf 'ERR:custom_write_fail\n'
      exit 1
    fi
    ;;

  test_vib)
    do_test_vib "$1"
    ;;

  revert)
    do_revert
    ;;

  status_ui)
    ensure_baseline >/dev/null 2>&1
    load_cfg
    HW_TYPE="X-LRA 081524"
    HW_F0="240.9"
    HW_RES="9.500"
    if [ -f "$BASE_DIR/hw_info" ]; then
      . "$BASE_DIR/hw_info" 2>/dev/null
    else
      HW_TYPE="$(sys_read "$HAPTICS_SYS/is_need_cali" | sed -n 's/.*Type:"\([^"]*\)".*/\1/p')"
      [ -n "$HW_TYPE" ] || HW_TYPE="X-LRA 081524"
      HW_F0="$(sys_read "$HAPTICS_SYS/lra_frequency_hz" | awk '{print $1}')"
      [ -n "$HW_F0" ] || HW_F0="240.9"
      printf "HW_TYPE='%s'\nHW_F0='%s'\nHW_RES='%s'\n" "$HW_TYPE" "$HW_F0" "$HW_RES" > "$BASE_DIR/hw_info"
    fi
    base_ok="0"
    [ -f "$BASE_DIR/.sealed" ] && base_ok="1"
    stepless="$(settings get secure haptic_feedback_intensity_stepless 2>/dev/null | tr -d '\r\n')"
    case "$stepless" in
      ''|null|*[!0-9]*) stepless="123" ;;
    esac
    e1_len="$(effect_active_len 1)"
    e2_len="$(effect_active_len 2)"
    e3_len="$(effect_active_len 3)"
    e4_len="$(effect_active_len 4)"
    e2_vmax="$(sys_read "$HAPTICS_DBG/effect2/vmax_mv")"
    e2_brk="$(sys_read "$HAPTICS_DBG/effect2/brake/enable")"
    e2_ar="$(sys_read "$HAPTICS_DBG/effect2/lra_auto_res_en")"
    printf 'profile=%s;;hw_type=%s;;f0_hz=%s;;res_ohm=%s;;base_ok=%s;;daemons=0;;hw_brake=%s;;sc_kbd=%s;;sc_nav=%s;;sc_sys=%s;;autostart=%s;;stepless=%s;;sharp=%s;;brake_pct=%s;;vmax=%s;;e1_len=%s;;e2_len=%s;;e3_len=%s;;e4_len=%s;;e2_vmax=%s;;e2_brk=%s;;e2_ar=%s\n' \
      "$PROFILE" "$HW_TYPE" "${HW_F0:-240.9}" "${HW_RES:-9.500}" "$base_ok" \
      "$HW_BRAKE" "$SC_KBD" "$SC_NAV" "$SC_SYS" "$AUTOSTART" "$stepless" \
      "$CUSTOM_SHARP" "$CUSTOM_BRAKE" "$CUSTOM_VMAX" \
      "${e1_len:-0}" "${e2_len:-0}" "${e3_len:-0}" "${e4_len:-0}" \
      "${e2_vmax:-8600}" "${e2_brk:-0}" "${e2_ar:-0}"
    ;;

  log_ui)
    if [ -s "$LOG_FILE" ]; then
      tail -n 60 "$LOG_FILE" 2>/dev/null | tr '|' '/' | tr '\n' '|' | sed 's/|/||/g'
      printf '\n'
    else
      printf '(暂无日志)\n'
    fi
    ;;

  clear_log)
    : > "$LOG_FILE" 2>/dev/null
    log_msg "INFO: 用户已清空日志"
    printf 'OK:log_cleared\n'
    ;;

  *)
    printf 'Usage: ctl.sh {boot_apply|apply <profile>|set_opt <k> <v>|apply_custom ...|test_vib <mode>|revert|status_ui|log_ui}\n'
    exit 1
    ;;
esac
