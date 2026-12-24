# PD2303-KSU-Modules

> **vivo X Fold3（PD2303 / V2303A）KernelSU 模块合集**  
> 面向「未解锁 BL + KernelSU 临时 Root」的纯运行时调优与功能增强  
> 作者：**bleem（酷安 @skyfjn）** ｜ License：**GPL-3.0-only**

---

## 项目简介

本仓库是 **vivo X Fold3（PD2303 / V2303A / Snapdragon 8 Gen 2 SM8550）** 的自研模块合集。
目标测试环境为 **Android 17 / OriginOS 7 / Linux 5.15.197 / KernelSU 临时 Root**。

与“解锁 BL → 刷第三方内核 → 强改系统分区”的常规玩机路线不同，本项目坚持：

- **不解锁 BL**，使用 KernelSU 临时 Root 的运行时能力；
- **不写入只读 system/vendor 分区**，优先使用 bind mount / overlayfs / sysfs / cgroup / 运行时属性；
- **免重启热部署**：`smooth`、`charge`、`eq` 支持安装后自动热加载；
- **一键无损还原**：关键模块提供 WebUI 还原与卸载时自动回滚；
- **防堆叠**：使用 boot_id / PID / starttime / cmdline 等锁与进程校验，避免软重启后重复启动；
- **低开销**：默认不常驻高频守护；`smooth` 默认 0 常驻进程；
- **模块边界清晰**：调度、充电、网络、音频、外屏多任务各自独立，尽量避免节点互写；
- **无遥测、无联网上传**：WebUI 只操作本机节点/模块文件；Mihomo 仅使用你自行提供的配置。

> 本仓库是**源码仓库**，不提交 `.zip` 成品包、日志、备份和本地真实配置。
> 仓库包含 **5 个 KernelSU 模块**，以及 **2 个 `pd2303_toolbox` 内置 LSPosed 组件的开源源码目录**。
> 部分模块需要自备厂商组件或第三方内核，详见 [自备二进制](#自备二进制与第三方组件)。

> 公开 Release 按“纯净发布”策略提供：不包含 vivo 专有 APK/so，也不包含 Mihomo 内核二进制；
> 仅提供可再分发的源码包与自研 APK。

---

## 模块矩阵

### KernelSU 模块

| 模块 | 版本 | 核心能力 | 解决的痛点 | 边界 / 说明 | 依赖 |
|---|---:|---|---|---|---|
| [`pd2303_smooth`](pd2303_smooth/) | `v1.1.2` | `mem_qos` 降延迟、WALT 调度、`SurfaceFlinger`/相机归组、12/16GB 自适应、充电感知高温柔化 | 冷启动 2 秒冻屏、相机/视频卡顿、高存储下 F2FS 抖动 | 只碰调度/内存/归组；不碰充电、音频、网络；不要与 `xfold3turbo`、`AppOpt`、`uperf`、`fas-rs` 同时启用 | KernelSU |
| [`pd2303_charge`](pd2303_charge/) | `v1.1.0` | 双态智能充电：亮屏温和控温、熄屏释放 80W、双电芯健康对比、功率/效率历史 | 亮屏充电发热卡顿、熄屏充电慢、充电数据不可见 | 只操作 `pmic-votable/USER_IBAT` 与电池读数；不碰 CPU/WALT/内存；不要与 `x200pro_charge_boost` 同时启用 | KernelSU |
| [`pd2303_mihomo`](pd2303_mihomo/) | `v1.3.2` | 原生 Mihomo 透明代理、TPROXY、IPv6 防泄漏、DoT 853 拦截、动态 IMS 绕过、NetWatch 自愈、FCM 直连优化 | 移动网络/热点切换后代理失效、IPv6 泄漏、FCM 推送超时、无线 ADB 被代理误伤 | 只接管网络规则；不要与其他 VPN/代理/TPROXY 模块叠加；需要自备 arm64 内核与自己的订阅 | KernelSU + Mihomo 内核 + 自己的配置 |
| [`pd2303_eq`](pd2303_eq/) | `v1.5.1` | 10 段扬声器 EQ、3 段 MBC、限幅器、场景/姿势偏差、双屏休眠、通话直通、实时 EQ 曲线 | 外放干瘪/低频不足、双屏功耗、通话被 EQ 影响 | 只接管 `audioserver` 的全局扬声器 AudioEffect；不要与其他全局 EQ 模块并用 | KernelSU + 运行时 Java |
| [`pd2303_toolbox`](pd2303_toolbox/) | `v1.2.3` | 个性化亮度、睡眠屏幕、3D 壁纸、4 小窗、X Fold6 同源无线电脑模式、PC 级自由缩放、触控板、充电预测、更新/安装检测屏蔽、清理与空间侦察 | 想要“一包搞定”的 X Fold3 增强功能 | **已完整整合 PC 模式、FoldMultiTask v1.7.7 与 Spatial3D v1.4.2**；无需再额外安装对应组件 | KernelSU +（LSPosed 功能需要）NyaZygisk/LSPosed + 自备厂商电脑模式组件 |

### toolbox 内置 LSPosed 组件源码

| 目录 | 版本 | 核心能力 | 说明 | 依赖 / 作用域 |
|---|---:|---|---|---|
| [`pd2303_fold_multitask`](pd2303_fold_multitask/) | `v1.7.7` | 外屏右下角上推呼出、最近任务后台卡片、内外屏合盖热接力 | `toolbox` 内置原子工作台 APK 对应的开源源码 | NyaZygisk + LSPosed；`android`、`com.android.systemui`、`com.bbk.launcher2` |
| [`pd2303_spatial3d`](pd2303_spatial3d/) | `v1.4.2` | 3D 空间壁纸、安装器免勾选 | `toolbox` 内置 Spatial3D APK 对应的开源源码 | NyaZygisk + LSPosed；`com.bbk.theme`、`com.vivo.livewallpaper.box`、`com.android.packageinstaller` |

> **最新版 `pd2303_toolbox` 已完整整合 PC 模式、内置原子工作台（FoldMultiTask）与 3D 空间壁纸（Spatial3D）。**
> `pd2303_fold_multitask` 与 `pd2303_spatial3d` 是 toolbox 内置 APK 对应的开源源码目录；
> 正常使用 toolbox 即可，toolbox 安装时会自动安装对应 APK，无需再额外安装同名组件。

---

## toolbox 已完整整合的组件

最新版 **`pd2303_toolbox` v1.2.3** 已将以下能力内置到同一个模块中：

- **PC 模式**：无线电脑模式、PC 级应用自由缩放、触控板支持；
- **原子工作台**：`FoldMultiTask` v1.7.7，外屏呼出、最近任务卡片、合盖热接力；
- **3D 空间壁纸**：`Spatial3D` v1.4.2，3D 壁纸与安装器免勾选；
- 个性化亮度、睡眠屏幕、4 小窗、充电预测、更新/安装检测屏蔽、清理与空间侦察等。

使用规则：

- **日常使用只需要安装 `pd2303_toolbox`**，无需再单独安装 PC 模式、FoldMultiTask 或 Spatial3D；
- `pd2303_fold_multitask` 与 `pd2303_spatial3d` 仅作为 toolbox 内置 APK 的**开源源码**保留，不是另外两个需要同时启用的模块；
- toolbox 安装时会自动安装其 `apk/` 下的 FoldMultiTask 与 Spatial3D APK；请在 LSPosed 中启用并设置对应作用域；
- 不要在同一个设备上重复安装或重复启用同名 FoldMultiTask / Spatial3D 组件，以免出现重复 Hook；
- PC 模式所需的 vivo 专有组件不随仓库分发，需按 [自备二进制](#自备二进制与第三方组件) 自行补齐。

### 其他第三方模块冲突

- `pd2303_smooth` 不要与 `xfold3turbo` / `AppOpt` / `uperf` / `fas-rs` 同时运行。
- `pd2303_charge` 不要与 `x200pro_charge_boost` 同时运行。
- `pd2303_mihomo` 不要与 Clash/Mihomo 客户端 VPN、其他 TPROXY 代理模块叠加使用。
- `pd2303_eq` 不要与其他全局 EQ/音效注入模块同时使用。

---

## 安装与使用

### 1. 前置条件

- 设备：**vivo X Fold3（PD2303 / V2303A）**，Android 17 / OriginOS 7，Linux 5.15.x；
- Root：**KernelSU 临时 Root**（未解锁 BL 环境）；
- Xposed 功能：**NyaZygisk**（或兼容 Zygisk 实现）+ **LSPosed**；
- 请先备份自己的数据、原厂参数与当前模块列表；
- 不要在未确认机型/版本的情况下安装；KSU 模块是 PD2303 专用标定。

> 临时 Root 在重启后可能需要重新执行 Root 流程；请确认 KSU 与 LSPosed 管理器均正常后再启用模块。

### 2. KernelSU 模块安装

1. 在 GitHub **Releases** 页面下载对应模块的 `.zip`，或从本仓库源码自行打包；
2. 在 KernelSU 管理器中进入「模块」→「安装」，选择 zip；
3. 按提示完成安装：
   - `smooth` / `charge` / `eq`：支持安装后热部署，按 WebUI 提示应用；
   - `toolbox`：修改 `vivo_config.ini`、PC 模式或 3D 壁纸后，按提示执行一次**软重启**；
   - `mihomo`：安装后先在 WebUI 中导入自己的配置，再启动；
4. 安装后返回模块卡片，点「打开」进入 WebUI。

**自行打包时的 zip 根目录必须直接包含 `module.prop` 与 `customize.sh`**，不要把外层文件夹一起打包。

### 3. toolbox 内置 LSPosed 组件启用

正常使用 toolbox 时无需手动安装 APK：`pd2303_toolbox/customize.sh` 会自动安装其 `apk/` 下的
`pd2303_foldmultitask.apk` 与 `pd2303_spatial3d.apk`。

1. 确认已安装 **NyaZygisk + LSPosed**；
2. 安装 toolbox；若自动安装未成功，可手动安装：
   - `pd2303_toolbox/apk/pd2303_foldmultitask.apk`
   - `pd2303_toolbox/apk/pd2303_spatial3d.apk`
3. 打开 **LSPosed 管理器** →「模块」，启用：
   - `PD2303 折叠原子工作台`（`com.pd2303.foldmultitask`）
   - `PD2303 专属增强`（`com.pd2303.spatial3d`）
4. 设置作用域：
   - FoldMultiTask：`android`、`com.android.systemui`、`com.bbk.launcher2`
   - Spatial3D：`com.bbk.theme`、`com.vivo.livewallpaper.box`、`com.android.packageinstaller`
5. 重启或软重启，使 Hook 生效。

`pd2303_fold_multitask/` 与 `pd2303_spatial3d/` 目录是上述两个 APK 对应的开源源码，供审阅、编译与二次开发使用。

### 4. WebUI 使用说明

KSU 模块在 KernelSU 管理器模块卡片上点「打开」即可进入本地 WebUI：

- **smooth**：四档切换（均衡/影像/游戏/原厂）、分项开关、温控柔化、自检、还原；
- **charge**：充电模式、双电芯健康、历史曲线、效率总结、一键停用；
- **mihomo**：配置导入、订阅管理、启停、IPv6/QUIC/DoT 开关、日志；
- **eq**：EQ 预设/自定义、场景与姿势偏差、实时曲线、通话直通开关；
- **toolbox**：亮度/睡眠屏/3D 壁纸/4 小窗/PC 模式/更新屏蔽/清理/空间侦察等。

WebUI 仅在本机通过 KernelSU WebView 访问；Mihomo 的外部控制端口只监听 `127.0.0.1`，默认不对外网开放。

---

## Mihomo 配置（脱敏示例）

本仓库**不包含真实订阅或节点**。[`pd2303_mihomo/config.example.yaml`](pd2303_mihomo/config.example.yaml) 提供最小手动节点示例；
[`pd2303_mihomo/config.advanced.example.yaml`](pd2303_mihomo/config.advanced.example.yaml) 保留了完整 DNS / 分组 / 分流规则结构，
其中所有服务器、密码、UUID、SNI 与 WebSocket 参数均已替换为占位符。

```yaml
proxies:
  - name: "YOUR_NODE_NAME"
    type: ss
    server: your-server.example
    port: 443
    cipher: aes-256-gcm
    password: YOUR_PASSWORD_HERE
    udp: true

proxy-groups:
  - name: "PROXY"
    type: select
    proxies:
      - "YOUR_NODE_NAME"
      - DIRECT

rules:
  - DOMAIN,example.com,PROXY
  - MATCH,DIRECT
```

### 推荐流程

1. 从 **MetaCubeX/mihomo** 官方 Release 获取 Android arm64 内核，放到
   `pd2303_mihomo/bin/mihomo`，权限设为 `0755`；
   - 作者当前测试版本：`v1.19.35`（arm64 ELF）；
2. 打包/安装模块；
3. 打开模块 WebUI →「配置」→「添加订阅」，粘贴**你自己的订阅链接**；
4. 选择配置 → 启动 → 在状态页确认 TPROXY、DNS、IPv6 防护、无线 ADB 保护状态；
5. 不要把自己的 `profiles/*.yaml`、订阅链接、UUID、密码提交到 Git。

也可以把本地 YAML 放入设备上的：

```text
/data/adb/pd2303_mihomo/profiles/
```

模块会自动识别；真实配置永远只保存在设备本地。

---

## 自备二进制与第三方组件

为遵守厂商与上游许可，本仓库不提交以下内容：

| 文件 / 组件 | 放置位置 | 获取方式 |
|---|---|---|
| Mihomo arm64 内核（`v1.19.35` 测试） | `pd2303_mihomo/bin/mihomo` | 从 [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo) 官方 Release 下载；遵循 GPL-3.0 |
| `PcLauncher.apk` | `pd2303_toolbox/system/app/PcLauncher/` | 从你合法持有的 **X Fold6（PD2545）OriginOS 7** 固件/设备提取 |
| `DesktopSystemUI.apk` | `pd2303_toolbox/system/priv-app/DesktopSystemUI/` | 同上 |
| 4 个 `lib*.so` | `pd2303_toolbox/system/app/PcLauncher/lib/arm64/` | 同上，需与 APK 版本匹配 |

完整路径、大小与 SHA-256 见 [**THIRD_PARTY_NOTICES.md**](THIRD_PARTY_NOTICES.md)。

> **GPL-3.0 只覆盖本仓库作者原创代码。**
> vivo 的 APK/so 归 vivo 所有；Mihomo 内核适用其自身 GPL-3.0；Web UI 纹理/字体/Three.js 等适用各自许可。
> 若你分发包含厂商二进制的完整包，请自行确认授权，不要声称这些二进制是你原创或已由 GPL-3.0 重新授权。

---

## 设计红线与安全设计

- **不改只读系统分区**：`smooth`/`charge`/`eq` 只写运行时节点；`toolbox` 使用只读 overlayfs 或 bind mount，不覆盖原始 `vivo_config.ini` 文件；
- **不改内核、不刷 boot**：全部基于 KernelSU 临时 Root 运行时能力；
- **不碰安全硬件保护**：`charge` 不触碰 `DCHG_FCC`、4.500V CV 截止、USB/NTC 硬保护；
- **精确回滚**：`smooth` 保存 `orig.conf` 与 `touched.list`；`uninstall.sh` 先停守护再还原；
- **防堆叠**：`boot_id + pid + starttime + cmdline` 校验；软重启后清理旧实例；
- **低开销**：默认不常驻；事件驱动而非高频轮询；
- **本地优先**：无云端账号、无遥测；Mihomo 配置与订阅只保存在设备本地；
- **冲突退让**：检测到已知性能/充电冲突模块时拒绝互写并在 WebUI 提示。

---

## 常见问题

### Q1：需要解锁 BL 吗？

不需要。项目针对未解锁 BL + KernelSU 临时 Root 设计。但临时 Root 的能力取决于你的 KSU 环境；重启后可能需要重新 Root。

### Q2：可以同时装 smooth、charge、eq、mihomo 和 toolbox 吗？

- `smooth`、`charge`、`eq`、`mihomo` 之间节点边界独立，可以组合；
- `toolbox` 已完整整合 PC 模式、FoldMultiTask 与 Spatial3D，因此不要再单独安装 PC 模式或同名 LSPosed 组件；
- 其他第三方性能/充电/代理/EQ 模块请避开各自的已知冲突（见上文“其他第三方模块冲突”）。

### Q3：`pd2303_fold_multitask` / `pd2303_spatial3d` 是什么关系？

它们是 toolbox 内置 FoldMultiTask v1.7.7 与 Spatial3D v1.4.2 APK 的**开源源码目录**。正常使用 toolbox 时会自动安装这两个 APK；不要重复安装或重复启用同名组件。

### Q4：为什么仓库里没有 toolbox 的 APK 和 so？

它们是 vivo 专有组件，按本仓库的开源策略不进入 Git，也不进入公开 Release。请按 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 自备；放入对应目录后再打包。

### Q5：Mihomo 没有订阅怎么办？

本仓库不提供、也不预设任何订阅。请在 WebUI 中使用自己的订阅链接，或把自己合法获得的 YAML 放入 `/data/adb/pd2303_mihomo/profiles/`。没有配置时模块不会自动连接任何服务器。

### Q6：Release 为什么没有 Mihomo 内核或完整 toolbox 包？

公开 Release 采用“纯净发布”策略：只提供不含 vivo 专有组件与 Mihomo 内核的源码包和自研 APK；Mihomo 内核、PC 模式厂商组件请按“自备二进制与第三方组件”自行准备。

---

## 目录结构

```text
PD2303-KSU-Modules/
├─ LICENSE                       # GNU GPL v3.0 完整原文
├─ README.md
├─ THIRD_PARTY_NOTICES.md       # 第三方组件、厂商文件与许可说明
├─ .gitignore
├─ .gitattributes
├─ pd2303_smooth/               # KSU：调度/内存/影像
├─ pd2303_charge/               # KSU：双态充电
├─ pd2303_mihomo/               # KSU：透明代理（内核需自备）
├─ pd2303_eq/                   # KSU：扬声器均衡器
├─ pd2303_toolbox/              # KSU：全功能工具箱（含 PC 模式/原子工作台/Spatial3D）
├─ pd2303_fold_multitask/       # toolbox 内置原子工作台组件的开源源码
└─ pd2303_spatial3d/            # toolbox 内置 Spatial3D 组件的开源源码
```

---

## 开源协议

本项目原创代码采用 **GNU GPL v3.0（GPL-3.0-only）**，完整条款见 [LICENSE](LICENSE)。

这意味着：

- 你可以使用、修改、再分发；
- 再分发修改版时，**必须保留原作者署名 `bleem（酷安 @skyfjn）` 与版权头**；
- 必须以 **GPL-3.0** 兼容协议开源，并提供对应源代码；
- 不得移除 `LICENSE`、SPDX 标识或版权声明；
- 不得将本项目包装成闭源商业软件或声称是你原创。

第三方组件不适用上述原创代码许可：vivo APK/so 归 vivo 所有；Mihomo 内核适用 GPL-3.0；Web UI 素材适用各自许可。详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

---

## 免责声明

> **刷机、Root、模块调优有风险，使用前请自行评估并备份。**
>
> 本项目作者不对以下情况承担责任：设备变砖、数据丢失、保修失效、系统更新后失效、
> 硬件过热/损坏、因与其他模块叠加导致的异常、因使用第三方订阅或代理服务产生的任何影响。
>
> 本项目不是 vivo 官方项目，与 vivo、KernelSU、LSPosed、NyaZygisk、MetaCubeX 均无隶属关系。
> 名称与商标归其各自权利人所有。
>
> 请仅在你有权操作的设备上使用；使用网络代理功能时请遵守所在地法律法规。

---

## 致谢

- [KernelSU](https://github.com/tiann/KernelSU)
- [LSPosed](https://github.com/LSPosed/LSPosed)
- [NyaZygisk](https://github.com/HSSkyBoy/NyaZygisk)
- [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)
- 以及所有在酷安与开源社区分享测试数据、调优思路与反馈的朋友。

**Author:** bleem（酷安 @skyfjn）  
**Repository:** <https://github.com/bleemfjn-hub/PD2303-KSU-Modules>
