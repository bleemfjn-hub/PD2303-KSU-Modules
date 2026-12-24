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

# customize.sh — KernelSU / Magisk 模块安装检查与热部署脚本

ui_print "============================================="
ui_print "  X Fold3 流畅与影像专属优化 (pd2303_smooth) "
ui_print "  版本: v1.1.2 | 纯运行时调优 | 零分区改动   "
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
    ui_print "! 提示: 本模块专为 vivo X Fold3 (PD2303/SM8550) 标定"
    ui_print "! 其它机型仍会按节点安全探测写入，不支持的节点将自动跳过"
    ;;
esac

# 检测旧性能/调度模块冲突（绝不自动删改他方文件，仅友好提醒）
CONFLICT_FOUND=0
for mod in xfold3turbo AppOpt uperf fas-rs; do
  if [ -d "/data/adb/modules/$mod" ] && [ ! -f "/data/adb/modules/$mod/disable" ] && [ ! -f "/data/adb/modules/$mod/remove" ]; then
    ui_print "! [冲突提醒] 检测到已启用的调度模块: $mod"
    CONFLICT_FOUND=1
  fi
done
if [ -d "/dev/cpuset/AppOpt" ]; then
  ui_print "! [冲突提醒] 检测到 /dev/cpuset/AppOpt 残留"
  CONFLICT_FOUND=1
fi

if [ "$CONFLICT_FOUND" = "1" ]; then
  ui_print "! 请先在 KernelSU 管理器中禁用 xfold3turbo / AppOpt / uperf / fas-rs"
  ui_print "! 若发现调度模块仍在内存运行，本模块会自动退让避免互写冲突"
fi

# 权限设置
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/bin/smooth_ctl.sh" 0 0 0755

mkdir -p /data/adb/pd2303_smooth 2>/dev/null
chmod 700 /data/adb/pd2303_smooth 2>/dev/null

# 热部署即装即用：若系统已完成启动，脱离应用 cgroup 在后台等待 ksud 收尾后自动搬运激活
if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] && [ "$CONFLICT_FOUND" = "0" ]; then
  _HOT_SH="/data/adb/pd2303_smooth/.hot_deploy.sh"
  cat > "$_HOT_SH" <<'HOTEOF'
#!/system/bin/sh
PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:$PATH"
MOD="/data/adb/modules/pd2303_smooth"
UPD="/data/adb/modules_update/pd2303_smooth"
CTL="$MOD/bin/smooth_ctl.sh"

# 等待 ksud module install 完成扫尾并释放管道
sleep 2

# 若存在旧版守护进程，仅温和停掉进程（不改写用户 config.conf）
for _lk in /data/adb/pd2303_smooth/daemon.lock/owner /data/adb/pd2303_smooth/diag.lock/owner; do
  if [ -s "$_lk" ]; then
    IFS= read -r _ol < "$_lk" 2>/dev/null
    _oifs="$IFS"; IFS=':'; set -- $_ol; IFS="$_oifs"
    _opid="$2"
    case "$_opid" in
      ''|*[!0-9]*) ;;
      *) kill -TERM "$_opid" 2>/dev/null ;;
    esac
  fi
done
sleep 1

# 将更新目录热同步至模块正式目录并清除 update 标记
if [ -d "$UPD" ]; then
  mkdir -p "$MOD" 2>/dev/null
  rm -rf "$MOD/bin" "$MOD/webroot" 2>/dev/null
  cp -a "$UPD/." "$MOD/" 2>/dev/null
  rm -f "$MOD/update" 2>/dev/null
  rm -rf "$UPD" 2>/dev/null
  chmod 755 "$MOD/service.sh" "$MOD/action.sh" "$MOD/uninstall.sh" "$MOD/bin/smooth_ctl.sh" 2>/dev/null
fi

# 立即应用配置并拉起（或维持 0 常驻）
if [ -f "$CTL" ]; then
  /system/bin/sh "$CTL" boot_start >/dev/null 2>&1
  printf '[hot-deploy] activated without reboot at %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" >> /data/adb/pd2303_smooth/run.log 2>/dev/null
fi

rm -f /data/adb/pd2303_smooth/.hot_deploy.sh 2>/dev/null
exit 0
HOTEOF
  chmod 700 "$_HOT_SH" 2>/dev/null
  if command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh "$_HOT_SH" </dev/null >/dev/null 2>&1 &
  else
    /system/bin/sh "$_HOT_SH" </dev/null >/dev/null 2>&1 &
  fi
  ui_print "- 已启动免重启热部署后台：2秒内自动就位并实时生效！"
  ui_print "- 无需重启或软重启，返回模块页刷新即可点「打开」进入 WebUI"
else
  ui_print "- 安装完成！支持 12GB/16GB 内存自适应与四档切换（均衡/影像/游戏/原厂）"
  ui_print "- 若有旧调度模块冲突，请先禁用后在 WebUI 点击「立即应用优化」"
fi
