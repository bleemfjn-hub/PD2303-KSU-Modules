#!/system/bin/sh
# pd2303_toolbox/customize.sh - KernelSU install hook (auto-installs bundled PD2303 Spatial3D LSPosed APK)

ui_print "========================================"
ui_print "  PD2303 (vivo X Fold3) 功能增强与维护工具箱"
ui_print "  v1.2.6 · 无线电脑模式 + Spatial3D v1.4.2 + FoldMultiTask v1.8.1"
ui_print "========================================"

# Ensure script permissions
chmod 0755 "$MODPATH"/*.sh "$MODPATH"/bin/*.sh 2>/dev/null

# Clean up legacy standalone pd2303_pcmode module to prevent duplicate overlay mounts
if [ -d /data/adb/modules/pd2303_pcmode ]; then
    ui_print "- 检测到旧版独立无线电脑模式模块，已整合至本包并自动清理..."
    touch /data/adb/modules/pd2303_pcmode/remove 2>/dev/null
    rm -rf /data/adb/modules/pd2303_pcmode 2>/dev/null
fi

# Ensure pcmode=1 & pc_freeform=1 in persistent config if upgrading from an older version without them
CONF_FILE="/data/adb/pd2303_toolbox/config.conf"
if [ -f "$CONF_FILE" ]; then
    grep -q '^pcmode=' "$CONF_FILE" 2>/dev/null || echo "pcmode=1" >> "$CONF_FILE" 2>/dev/null
    grep -q '^pc_freeform=' "$CONF_FILE" 2>/dev/null || echo "pc_freeform=1" >> "$CONF_FILE" 2>/dev/null
fi

# Auto-install bundled LSPosed companion APKs (Spatial3D v1.4.2 & FoldMultiTask v1.8.1)
install_bundled_apk() {
    local _src="$1" _title="$2" _scope="$3" _tmp="/data/local/tmp/pd2303_install_$$.apk"
    [ -f "$_src" ] || return 0
    ui_print "- 正在自动安装 ${_title}..."
    cp -f "$_src" "$_tmp" 2>/dev/null
    chmod 0644 "$_tmp" 2>/dev/null
    if pm install -r "$_tmp" >/dev/null 2>&1; then
        ui_print "  [OK] ${_title} 安装成功"
        ui_print "  -> 请在 LSPosed 管理器启用（作用域：${_scope}）"
    else
        ui_print "  [!] 自动安装未就绪，可手动安装: $_src"
    fi
    rm -f "$_tmp" 2>/dev/null
}

install_bundled_apk "$MODPATH/apk/pd2303_spatial3d.apk" "Spatial3D v1.4.2 (3D壁纸/免勾选)" "主题/动态壁纸/软件包安装程序"
install_bundled_apk "$MODPATH/apk/pd2303_foldmultitask.apk" "FoldMultiTask v1.8.1 (外屏原子工作台)" "系统框架/系统界面/桌面"

ui_print "- 安装完成！建议执行一次软重启使全部特性生效。"
