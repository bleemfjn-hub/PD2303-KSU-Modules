# Changelog

本文件记录 `PD2303-KSU-Modules` 各模块的版本迭代与同步变更。

## [2026-12-30.1]

### 修复与加固（解决划掉 KernelSU 管理器导致后台守护被系统连带杀掉的问题）
- **`pd2303_eq`** `v1.5.2` -> `v1.5.3`：启动 `EqDaemon`（`app_process64`）与免重启热部署脚本时主动脱离调用方 App cgroup（迁入 `/sys/fs/cgroup/cgroup.procs` 等根 cgroup），修复关闭/划掉 KernelSU 管理器后扬声器 EQ 自动退出并退回原厂直通的 Bug。
- **`pd2303_charge`** `v1.2.1` -> `v1.2.2`：充电控温守护 `run_charge_daemon` 启动时主动脱离调用方 App cgroup，防止从 WebUI 启动/切换模式后划掉 KernelSU 导致守护被杀。
- **`pd2303_mihomo`** `v1.3.2` -> `v1.3.3`：`mihomo` 内核 watchdog 与 `NetWatch` 守护启动时主动脱离调用方 App cgroup，防止从 WebUI 启动/重启后划掉 KernelSU 导致代理与切网自愈守护中断。

## [2026-12-30]

### 新增模块
- **`pd2303_haptic` v1.4.1**：vivo X Fold3 (PD2303 / PM8550B / X-LRA 081524) 241Hz 锁相 FIFO 波形整形与反相制动调校，类苹果 Taptic Engine 清脆点按质感，0 常驻守护，免重启热切与一键无损还原。

### 模块升级
- **`pd2303_smooth`** `v1.1.2` -> `v1.1.3`：[就绪] vivo X Fold3 (PD2303/SM8550) 专属运行时调优：消除 mem_qos 2秒冻屏 · 均衡/影像/游戏/原厂四档 · 12G/16G自动适配 · 默认0常驻 · 充电感知高温柔化 · 支持WebUI自检与一键还原。
- **`pd2303_charge`** `v1.1.0` -> `v1.2.1`：[就绪] PD2303双态控温+通用自适应 | 三轨电池健康度对比 | 功率曲线/ETA/瓶颈诊断 | 点「打开」进入WebUI
- **`pd2303_eq`** `v1.5.1` -> `v1.5.2`：vivo X Fold3 实测扬声器调音 v1.5.2 · 软重启服务就绪门禁与全自动自愈 + 双屏休眠 + 通话直通 + 实时EQ曲线 + 哈曼/Bose/B&W/索尼预设 + 夜间防炸耳 + 防杀-1000
- **`pd2303_toolbox`** `v1.2.3` -> `v1.2.6`：[就绪] vivo X Fold3 (PD2303) 一体化全能总包：个性化亮度/睡眠屏幕/3D壁纸/4小窗/X Fold6同源无线电脑模式+PC级应用自由缩放+触控板/充电预测 · 屏蔽更新与安装检测 · 内置LSP双包(Spatial3D v1.4.2 + FoldMultiTask v1.8.1 外屏原子工作台与热接力) · 极轻护盘清理与空间侦察 · 点「打开」进入精装WebUI
- **`pd2303_fold_multitask`** `v1.7.7` -> `v1.8.1`：vivo X Fold3 (PD2303) 外屏原子工作台、小窗置顶/左侧切换与合盖热接力

### 保持同步
- `pd2303_mihomo` v1.3.2、`pd2303_spatial3d` v1.4.2
