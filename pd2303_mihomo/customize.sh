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

# PD2303 Mihomo v1.3.0 KernelSU / Magisk Installer Script

ui_print "========================================="
ui_print "  PD2303 极简透明代理 (Mihomo) v1.3.0"
ui_print "========================================="

# Preserve all user data, profiles, and settings under /data/adb/pd2303_mihomo
DATADIR="/data/adb/pd2303_mihomo"
mkdir -p "$DATADIR/profiles/.meta" "$DATADIR/run" "$DATADIR/logs"

# Set strict permissions on binaries and scripts
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/bin/mihomo" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
for _s in "$MODPATH"/scripts/*.sh; do
  [ -f "$_s" ] && set_perm "$_s" 0 0 0755
done

# Automatically disable legacy service.d netwatch script to prevent conflicts with built-in NetWatch v1.3.0
LEGACY_NW="/data/adb/service.d/pd2303_netwatch.sh"
if [ -f "$LEGACY_NW" ]; then
  mv -f "$LEGACY_NW" "${LEGACY_NW}.bak_v130" 2>/dev/null
  chmod 0644 "${LEGACY_NW}.bak_v130" 2>/dev/null
  ui_print "- 已停用旧版 service.d/pd2303_netwatch.sh (备份为 .bak_v130)"
fi

ui_print "- 已保留 $DATADIR 下的订阅与设置"
ui_print "- 临时 Root 设备可在不完整重启下直接执行 ctl.sh restart 生效"
