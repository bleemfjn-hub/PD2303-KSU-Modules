# Third-Party Notices / 第三方组件与许可说明

本仓库中由 **bleem（酷安 @skyfjn）** 原创的脚本、Java、HTML/CSS/JS、配置模板与文档，按
**GNU GPL v3.0（GPL-3.0-only）** 发布，完整条款见根目录 [`LICENSE`](LICENSE)。

下列第三方组件、商标、平台与文件不适用上述原创代码的许可，或需要单独遵守其上游条款。
本文件只做来源与许可说明，不改变任何第三方权利人的权利。

---

## 1. vivo 专有组件（默认不进入 Git 仓库与公开 Release）

`pd2303_toolbox` 的「无线电脑模式」依赖从 **vivo X Fold6（PD2545）OriginOS 7** 提取的组件。
为避免在开源仓库和公开 Release 中再分发厂商闭源二进制，**以下文件已从本仓库移除**：

| 模块内相对路径（`pd2303_toolbox/` 下） | 大小（字节） | SHA-256 |
|---|---:|---|
| `system/app/PcLauncher/PcLauncher.apk` | 37,119,494 | `0a3fb619163c2cec3a8fd88d5cb7ebbe54068d87ad2699ebabb07c09f11292db` |
| `system/app/PcLauncher/lib/arm64/libImageProcessForDesktop.so` | 149,416 | `827cf2566c21458b6f1ead86e1f1bdf0e2cef21ba7d30647ab4e901d5151aa32` |
| `system/app/PcLauncher/lib/arm64/libpl_droidsonroids_gif.so` | 40,952 | `5bf44159364c0677e10004be267b2f6915bceea0d5f4d3c8b269d6e2e4946f81` |
| `system/app/PcLauncher/lib/arm64/libvcode_ac.so` | 14,096 | `927d4ba03f6830ea055000205f449102ec0cb993bc4f600c81f110224d7483d0` |
| `system/app/PcLauncher/lib/arm64/libvivolog.so` | 5,912 | `2c23f892478d5f17ddc85a9bbdbb48394a824df3a01e1ebe47b22ba56e4befd1` |
| `system/priv-app/DesktopSystemUI/DesktopSystemUI.apk` | 6,790,496 | `bd82a2af6e865009607561aea7e332c0523b3cc54ab1d628bae5b940db69fc01` |

**取得方式**：请从自己合法持有的 X Fold6（PD2545）设备或对应的官方完整固件中提取同版本文件，
放到 `pd2303_toolbox/` 下的上述相对路径后再自行打包/刷入。不要从来源不明的第三方整合包获取。

- 这些 APK、so 的著作权归 **vivo** 或其关联权利人所有；本仓库作者不对其授予 GPL-3.0 许可。
- `system/etc/pcmode_largeAppConfig.json` 与
  `system/etc/permissions/privapp-permissions-pd2303-pcmode.xml`
  作为兼容性配置保留在仓库中，来源同为该厂商组件，权利仍归原权利人。
- 若你自行分发包含上述厂商二进制的完整模块包，请自行确认当地法律与权利人授权；
  GPL-3.0 不能替代厂商许可。

---

## 2. Mihomo 内核与 Web 资源

### 2.1 Mihomo 内核

- 上游项目：**MetaCubeX/mihomo** — <https://github.com/MetaCubeX/mihomo>
- 上游许可：**GNU GPL v3.0**
- 本仓库**不包含** `pd2303_mihomo/bin/mihomo` 二进制。
- 作者测试使用的构建为 Android arm64 ELF，版本标识 `v1.19.35`，SHA-256：
  `482a2c247334e892356598d956d492067d100cc7cc874145b0e0c96e4529db13`。
- 自行下载内核时，请从上游官方 Release 获取对应 arm64 构建，并遵守其 GPL-3.0 义务
  （包括在分发二进制时提供对应源代码或上游源码获取方式）。

### 2.2 GeoIP 数据

`pd2303_mihomo/geo/geoip.metadb` 为 GeoIP 数据文件，用于透明代理规则测试。
数据来源与许可请以其上游项目/分发页说明为准（MetaCubeX 相关数据项目）。

### 2.3 Web UI 与素材

`pd2303_mihomo/ui/` 内包含第三方 Web 仪表盘/地球纹理/字体等资源，详细署名见该目录下已有的
[`THIRD_PARTY_NOTICES.md`](pd2303_mihomo/ui/THIRD_PARTY_NOTICES.md)。

其中已明确标注的包括：

- Solar System Scope 地球纹理，**CC BY 4.0**；
- Three.js WebGPU TSL 地球示例的节点材质处理，**Three.js MIT License**；
- DB-IP City Lite 数据（运行时按需下载），**CC BY 4.0**。

这些资源的版权归各原作者所有，不受本仓库根目录 GPL-3.0 条款重新授权。

---

## 3. LSPosed / Xposed API stubs

`pd2303_fold_multitask`、`pd2303_spatial3d` 的 `stubs/` 目录只包含
编译所需的 `de.robv.android.xposed.*` 最小 API 声明，用于生成 toolbox 内置 APK；本仓库**不包含**
LSPosed 本体源码，也不包含 `zygisksu` 或 `zygisk_lsposed` 源码。

运行时依赖：

- **NyaZygisk** 或其他 Zygisk 实现；
- **LSPosed**（用于加载上述 Xposed 模块）；
- **KernelSU**（用于 KSU 模块）。

这些项目均为独立的上游项目，适用各自许可；本仓库与它们没有隶属或官方合作关系。

---

## 4. 自研预编译产物

以下 APK/JAR 由本仓库中的原创代码构建，按 **GPL-3.0-only** 分发：

- `pd2303_eq/bin/pd2303_eq.jar`
- `pd2303_toolbox/apk/pd2303_spatial3d.apk`
- `pd2303_toolbox/apk/pd2303_foldmultitask.apk`
- `pd2303_fold_multitask/PD2303_FoldMultiTask_v1.8.1.apk`
- `pd2303_spatial3d/PD2303_Spatial3D_v1.4.2.apk`

`pd2303_fold_multitask` 与 `pd2303_spatial3d` 是 `pd2303_toolbox` 内置 LSPosed 组件的开源源码；
toolbox 安装时会自动安装其 `apk/` 下的对应 APK，正常使用 toolbox 时无需再重复安装。

---

## 5. 其他说明

- 本仓库不是 vivo 官方项目，与 vivo、KernelSU、LSPosed、NyaZygisk、MetaCubeX 均无隶属关系。
- 名称、商标与产品标识归其各自权利人所有。
- 若你认为本仓库某处遗漏了必要的第三方署名，请通过仓库 Issue 提供文件路径与上游依据，
  我们会补充到本文件。
