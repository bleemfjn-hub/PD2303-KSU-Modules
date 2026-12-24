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

# customize.sh — KernelSU / Magisk 模块安装检查与免重启热部署脚本 (v1.5.1)

ui_print "============================================="
ui_print "  PD2303 扬声器专属均衡器 (X Fold3 EQ)       "
ui_print "  版本: v1.5.1 | 纯运行时 DSP | 零分区改动   "
ui_print "============================================="

MODEL="$(getprop ro.product.model 2>/dev/null)"
DEVICE="$(getprop ro.product.device 2>/dev/null)"
ui_print "- 设备识别: ${MODEL:-unknown} (${DEVICE:-unknown})"

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/scripts/common.sh" 0 0 0755
set_perm "$MODPATH/scripts/ctl.sh" 0 0 0755
set_perm "$MODPATH/bin/pd2303_eq.jar" 0 0 0444

mkdir -p /data/adb/pd2303_eq/run /data/adb/pd2303_eq/logs 2>/dev/null
chmod 755 /data/adb/pd2303_eq /data/adb/pd2303_eq/run /data/adb/pd2303_eq/logs 2>/dev/null

# 免重启热部署：若系统已完成启动，后台等待 ksud 收尾后自动同步并热重启引擎
if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
  _HOT_SH="/data/adb/pd2303_eq/.hot_deploy.sh"
  cat > "$_HOT_SH" <<'HOTEOF'
#!/system/bin/sh
PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"
MOD="/data/adb/modules/pd2303_eq"
UPD="/data/adb/modules_update/pd2303_eq"
CTL="$MOD/scripts/ctl.sh"

sleep 2

if [ -f "$CTL" ]; then
  /system/bin/sh "$CTL" stop >/dev/null 2>&1
fi

if [ -d "$UPD" ]; then
  mkdir -p "$MOD" 2>/dev/null
  rm -rf "$MOD/bin" "$MOD/scripts" "$MOD/webroot" 2>/dev/null
  cp -a "$UPD/." "$MOD/" 2>/dev/null
  rm -f "$MOD/update" 2>/dev/null
  rm -rf "$UPD" 2>/dev/null
  chmod 755 "$MOD/service.sh" "$MOD/action.sh" "$MOD/uninstall.sh" "$MOD/scripts/common.sh" "$MOD/scripts/ctl.sh" 2>/dev/null
  chmod 444 "$MOD/bin/pd2303_eq.jar" 2>/dev/null
fi

if [ -f "$CTL" ]; then
  /system/bin/sh "$CTL" restart >/dev/null 2>&1
fi

rm -f /data/adb/pd2303_eq/.hot_deploy.sh 2>/dev/null
exit 0
HOTEOF
  chmod 700 "$_HOT_SH" 2>/dev/null
  if command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh "$_HOT_SH" </dev/null >/dev/null 2>&1 &
  else
    /system/bin/sh "$_HOT_SH" </dev/null >/dev/null 2>&1 &
  fi
  ui_print "- 已启动免重启热部署后台：2秒内自动就位并激活新引擎！"
else
  ui_print "- 安装完成！下次启动将自动激活 X Fold3 扬声器均衡器"
fi
