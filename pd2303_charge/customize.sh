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

# customize.sh — KernelSU / Magisk 模块安装与免重启热部署脚本

ui_print "============================================="
ui_print "  X Fold3 双态智能充电 (pd2303_charge)       "
ui_print "  版本: v1.1.0 | 支持免重启热部署            "
ui_print "============================================="

MODEL="$(getprop ro.product.model 2>/dev/null)"
DEVICE="$(getprop ro.product.device 2>/dev/null)"
PLAT="$(getprop ro.board.platform 2>/dev/null)"
ui_print "- 设备识别: ${MODEL:-unknown} (${DEVICE:-unknown}) / ${PLAT:-unknown}"

case "$DEVICE:$MODEL:$PLAT" in
  *PD2303*|*V2303A*|*kalama*)
    ui_print "- 机型校验通过 (SM8550 / PD2303)"
    ;;
  *)
    ui_print "! 提示: 本模块专为 vivo X Fold3 (PD2303/SM8550) USER_IBAT 百分比协议标定"
    ui_print "! 其他机型请勿盲目使用，避免 USER_IBAT 单位不一致"
    ;;
esac

if [ -d "/data/adb/modules/x200pro_charge_boost" ] && [ ! -f "/data/adb/modules/x200pro_charge_boost/disable" ]; then
  ui_print "! [冲突提醒] 检测到已启用的旧模块: x200pro_charge_boost"
  ui_print "! 请在 KernelSU 管理器中禁用它；若其守护仍在运行，本模块会自动退让"
fi

# 1. 为暂存目录 ($MODPATH) 设置标准权限（兼容后续正常重启合并）
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/bin/charge_ctl.sh" 0 0 0755

mkdir -p /data/adb/pd2303_charge 2>/dev/null
chmod 700 /data/adb/pd2303_charge 2>/dev/null

# 2. 纯运行时免重启热部署（仅在开机态 BOOTMODE=true 下执行，Recovery 下自动跳过）
LIVE_DIR="/data/adb/modules/pd2303_charge"
if [ "$BOOTMODE" = "true" ] && [ -d "/data/adb/modules" ]; then
  ui_print "- 正在执行免重启热部署..."

  # 在停止旧守护前先记住用户原工作模式（首次安装默认 smart）
  PREV_MODE=""
  if [ -r "/data/adb/pd2303_charge/config.conf" ]; then
    PREV_MODE="$(grep -m1 '^mode=' /data/adb/pd2303_charge/config.conf 2>/dev/null | cut -d= -f2 | tr -d '\r')"
  fi
  case "$PREV_MODE" in
    smart|turbo|cool) ;;
    *) PREV_MODE="smart" ;;
  esac

  # 若已有旧版守护在运行，先优雅停止
  if [ -f "$LIVE_DIR/bin/charge_ctl.sh" ]; then
    /system/bin/sh "$LIVE_DIR/bin/charge_ctl.sh" stop >/dev/null 2>&1
  fi

  if [ "$MODPATH" != "$LIVE_DIR" ]; then
    mkdir -p "$LIVE_DIR/bin" "$LIVE_DIR/webroot" 2>/dev/null
    rm -f "$LIVE_DIR/disable" "$LIVE_DIR/remove" 2>/dev/null
    cp -f "$MODPATH/module.prop"     "$LIVE_DIR/module.prop"     2>/dev/null
    cp -f "$MODPATH/module.prop.tpl" "$LIVE_DIR/module.prop.tpl" 2>/dev/null
    cp -f "$MODPATH/service.sh"      "$LIVE_DIR/service.sh"      2>/dev/null
    cp -f "$MODPATH/action.sh"       "$LIVE_DIR/action.sh"       2>/dev/null
    cp -f "$MODPATH/customize.sh"    "$LIVE_DIR/customize.sh"    2>/dev/null
    cp -f "$MODPATH/uninstall.sh"    "$LIVE_DIR/uninstall.sh"    2>/dev/null
    cp -f "$MODPATH/bin/charge_ctl.sh"   "$LIVE_DIR/bin/charge_ctl.sh"   2>/dev/null
    cp -f "$MODPATH/webroot/index.html"  "$LIVE_DIR/webroot/index.html"  2>/dev/null

    set_perm_recursive "$LIVE_DIR" 0 0 0755 0644
    set_perm "$LIVE_DIR/service.sh" 0 0 0755
    set_perm "$LIVE_DIR/action.sh" 0 0 0755
    set_perm "$LIVE_DIR/uninstall.sh" 0 0 0755
    set_perm "$LIVE_DIR/bin/charge_ctl.sh" 0 0 0755
  fi

  HOT_RES="$(/system/bin/sh "$LIVE_DIR/bin/charge_ctl.sh" set mode "$PREV_MODE" 2>&1 | tail -n 1)"
  case "$HOT_RES" in
    OK\|*)
      ui_print "- 热部署成功：${HOT_RES#OK|}"
      ui_print "- 无需重启/软重启！返回模块页刷新即可直接点「打开」使用 WebUI"
      ;;
    *)
      ui_print "! 热启动返回：${HOT_RES:-未知}"
      ui_print "- 可手动在模块页点「打开」进入 WebUI 点击「启动 / 刷新守护」"
      ;;
  esac
else
  ui_print "- 非开机态安装，重启后将自动生效"
fi
