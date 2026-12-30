# PD2303-KSU-Modules

![Device](https://img.shields.io/badge/device-vivo%20X%20Fold3%20%28PD2303%29-0f172a?style=flat-square)
![Kernel](https://img.shields.io/badge/kernel-5.15.197-0f172a?style=flat-square)
![Root](https://img.shields.io/badge/root-KernelSU-16a34a?style=flat-square)
![License](https://img.shields.io/badge/license-GPL--3.0-2563eb?style=flat-square)

vivo X Fold3（PD2303 / V2303A）KernelSU 运行时模块合集，覆盖调度、充电、透明代理、扬声器 EQ、线性马达触感与系统增强。
面向 Android 17 / OriginOS 7。

**边界**：未解锁 BL + KernelSU 临时 Root；模块经 KSU 运行时接口加载。

## 工程约束

- **纯运行时**：sysfs / debugfs / cgroup / bind mount / overlay，不落盘修改 system/vendor。
- **防堆叠**：`boot_id + pid + starttime + cmdline` 锁校验，软重启后不重复启动守护。
- **低开销**：`smooth` / `haptic` 默认 0 常驻；`charge` / `eq` 事件驱动，`eq` 带双屏息屏感知。
- **离线 WebUI**：单文件 HTML，经 KernelSU Manager 本地打开，无外部依赖。
- **可回滚**：关键模块支持 WebUI 一键还原，`uninstall.sh` 停止守护并清理状态。

## 模块矩阵

### KernelSU

| 模块 | 版本 | 能力 | 边界 |
|---|---:|---|---|
| [`pd2303_smooth`](pd2303_smooth/) | v1.1.3 | `mem_qos` 降延迟、WALT 双向防错调度、12/16GB 自适应、充电感知高温柔化、四档切换 | 调度与内存；不含充电、音频、网络 |
| [`pd2303_charge`](pd2303_charge/) | v1.2.1 | `USER_IBAT` 双态控温与通用自适应、三轨电池健康度、功率曲线/ETA/瓶颈诊断 | 充电子系统 |
| [`pd2303_mihomo`](pd2303_mihomo/) | v1.3.2 | Mihomo TPROXY、IPv6 防泄漏、DoT 853 拦截、IMS 绕过、NetWatch、FCM 直连 | 网络规则（不含内核二进制） |
| [`pd2303_eq`](pd2303_eq/) | v1.5.2 | 10 段 EQ、3 段 MBC、哈曼/Bose/B&W/索尼预设、双屏休眠、通话直通、夜间防炸耳 | 全局扬声器 AudioEffect |
| [`pd2303_haptic`](pd2303_haptic/) | v1.4.1 | 241Hz 锁相 FIFO 波形整形与反相制动、类 Taptic Engine 触感、0 常驻热切与无损还原 | PM8550B / X-LRA 081524 触感子系统 |
| [`pd2303_toolbox`](pd2303_toolbox/) | v1.2.6 | 无线电脑模式、FoldMultiTask、Spatial3D、4 小窗、亮度/睡眠屏、更新屏蔽、极轻护盘清理 | 系统增强单一入口（不含 vivo 闭源组件） |

勿与同类调度、充电、代理、EQ、触感模块混用。

`pd2303_toolbox` v1.2.6 已完整整合无线电脑模式、FoldMultiTask v1.8.1 与 Spatial3D v1.4.2；toolbox 安装时自动部署对应 APK，无需额外安装同名组件。

### LSPosed 组件源码

| 目录 | 版本 | 用途 | 作用域 |
|---|---:|---|---|
| [`pd2303_fold_multitask`](pd2303_fold_multitask/) | v1.8.1 | toolbox 内置原子工作台 APK 的源码（含外屏原子工作台、小窗置顶/左侧切换与合盖热接力） | `android`、`com.android.systemui`、`com.bbk.launcher2` |
| [`pd2303_spatial3d`](pd2303_spatial3d/) | v1.4.2 | toolbox 内置 Spatial3D APK 的源码 | `com.bbk.theme`、`com.vivo.livewallpaper.box`、`com.android.packageinstaller` |

## 控制面

| 模块 | 关键接口 |
|---|---|
| `smooth` | `/proc/sys/walt/*`、`/proc/sys/vm/swappiness`、cgroup、`/sys/class/kgsl/kgsl-3d0/idle_timer` |
| `charge` | `/sys/kernel/debug/pmic-votable/USER_IBAT/{force_active,force_val}` |
| `mihomo` | `iptables/ip6tables` mangle/nat、`ip rule` table 202、`127.0.0.1:9090` |
| `eq` | audioserver AudioEffect、`/sys/class/drm/card0-DSI-*/dpms`、panel backlight |
| `haptic` | `/sys/kernel/debug/haptics/effect*`、`/sys/class/qcom-haptics/*` |
| `toolbox` | `vivo_config.ini` bind mount、PcLauncher/DesktopSystemUI overlayfs、`persist.vivo.predict_chg_time` |

## 构建与调试

- LSPosed 目录保留源码与当前自研 APK；toolbox 的 `apk/` 为内置部署副本。
- LSPosed 源码需 Android SDK / d8 编译；仓库未提供 Gradle 工程。
- `pd2303_toolbox` 内置 APK 与源码版本对应；升级时需同步替换。
- `pd2303_eq/build.ps1` 可重建 `bin/pd2303_eq.jar`；`ANDROID_STUDIO_HOME` 可覆盖 Android Studio 路径。

## 状态与限制

- 仅针对 PD2303 / Android 17 / OriginOS 7 标定；系统更新可能改变 sysfs 节点与 SELinux 策略。
- 重启后需重新进入 KSU 环境；LSPosed 组件依赖 NyaZygisk。
- 网络栈仅支持单实例 Mihomo/TPROXY，勿与其它 VPN 栈叠加。

## 版本

- 各模块版本独立维护；完整变更见 [`CHANGELOG.md`](CHANGELOG.md)。
- 源码目录中的 APK 为对应版本的调试构建，不保证与旧版 toolbox 兼容。

## 自备组件

| 组件 | 放置路径 | 来源 |
|---|---|---|
| Mihomo arm64 内核 | `pd2303_mihomo/bin/mihomo` | [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo) Release |
| `PcLauncher.apk` | `pd2303_toolbox/system/app/PcLauncher/` | X Fold6（PD2545）OriginOS 7 固件 |
| `DesktopSystemUI.apk` | `pd2303_toolbox/system/priv-app/DesktopSystemUI/` | 同上 |
| `lib*.so` × 4 | `pd2303_toolbox/system/app/PcLauncher/lib/arm64/` | 同上 |

配置示例见 [`config.example.yaml`](pd2303_mihomo/config.example.yaml) 与 [`config.advanced.example.yaml`](pd2303_mihomo/config.advanced.example.yaml)；厂商文件路径、大小与 SHA-256 见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

## 安装

1. **KernelSU**：将模块 zip 刷入 KSU Manager。`smooth` / `charge` / `eq` / `haptic` 安装后热加载；`toolbox` 修改 `vivo_config.ini` 或 PC 模式后按提示软重启。
2. **LSPosed 组件**：安装 NyaZygisk + LSPosed；toolbox 会自动安装 `apk/pd2303_foldmultitask.apk` 与 `apk/pd2303_spatial3d.apk`，随后在 LSPosed 启用并勾选上表作用域。

## 目录结构

```text
PD2303-KSU-Modules/
├─ LICENSE
├─ README.md
├─ CHANGELOG.md
├─ THIRD_PARTY_NOTICES.md
├─ .gitignore
├─ .gitattributes
├─ pd2303_smooth/          # KSU：调度/内存
├─ pd2303_charge/          # KSU：双态充电
├─ pd2303_mihomo/          # KSU：透明代理
├─ pd2303_eq/              # KSU：扬声器 EQ
├─ pd2303_haptic/          # KSU：线性马达触感
├─ pd2303_toolbox/         # KSU：全功能工具箱
├─ pd2303_fold_multitask/  # toolbox 内置原子工作台源码
└─ pd2303_spatial3d/       # toolbox 内置 Spatial3D 源码
```

## License

原创代码采用 **GPL-3.0**。二次修改或再分发须保留原作者署名 `bleem (酷安 @skyfjn)` 并以同协议开源；第三方组件与厂商文件见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

## Disclaimer

刷机、调优风险自负；作者不对变砖、数据丢失、硬件损坏或 OTA 异常负责。非 vivo 官方项目，与相关上游无隶属关系。

## Credits

- [KernelSU](https://github.com/tiann/KernelSU)
- [LSPosed](https://github.com/LSPosed/LSPosed)
- [NyaZygisk](https://github.com/HSSkyBoy/NyaZygisk)
- [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)

**Author:** bleem（酷安 @skyfjn）  
**Repository:** <https://github.com/bleemfjn-hub/PD2303-KSU-Modules>