# pd2303_smooth — vivo X Fold3 (PD2303 / SM8550) 专属流畅与影像优化模块

> **作者**：bleem（酷安 @skyfjn） ｜ **License**：GPL-3.0-only ｜ [返回总仓库 README](../README.md)  
> **版本**：`v1.1.2`（甜点封版） ｜ **适配平台**：vivo X Fold3 (`V2303A` / `PD2303` / Snapdragon 8 Gen 2 SM8550 / Kernel 5.15)  
> **权限兼容**：完整支持 **未解锁 BL + KernelSU 临时 Root**（纯运行时节点调优，零只读分区改动，免重启实时生效与还原）

---

## 一、为什么 X Fold3 原厂状态下也会卡？

经实机抓取内核日志、WALT 调度与内存压测，定位到原厂系统最核心的 3 个真瓶颈：

1. **vivo `mem_qos` 慢路径 2000ms 硬阻塞（App 冷启黑屏/微信相册卡顿主因）**：
   - 原厂 `/sys/rsc/memqos/memqos_wait_time = 2000 ms`。当内存触发水位线进入慢路径分配时，实际页回收仅需 `5~15 ms`，但中/低 QoS 线程会被内核强行 `sleep 2000~4000 ms`。
   - 将其降至 `100 ms` 后，实机微信冷启动由 `3247 ms → 715 ms`（提速 4.5 倍），相机冷启动由 `973 ms → 659 ms`，全天高优先级长卡顿（≥7ms）归零。
2. **原厂 WALT 升核迟钝 & 关键渲染/相机进程与 174 个后台混跑**：
   - 原厂 `sched_upmigrate = 95 95`、`top-app / camera-daemon uclamp.min = 0`；同时 `SurfaceFlinger` 混在含 170+ 系统进程的 `foreground` 组内。
   - 本模块绝不盲目拉高 `foreground`，而是**外科手术式**将 `SurfaceFlinger` 定点归入 `cpu:/top-app` + `cpuset:/top-app`（允许 120Hz 折叠屏重合成调度 CPU7），将 `cameraserver / vendor.qti.camera.provider-service_64 / vivocameraserver` 定点归入 `cpu:/camera-daemon`（`cpu.shares=4096`）与 `blkio:/fg`，并将 `mediaserver / media.hwcodec` 纳入 `blkio:/fg`（`media.hwcodec` 仅在 `camera` 档临时归入 `camera-daemon`，避免日常看视频/投屏常驻增耗），同时对后台 `uclamp.max` 封顶（低于小核 27.3% 满载线）。
3. **高存储占用引发的 F2FS 写放大（拍视频顿挫硬件主因）**：
   - 当 `/data` 使用率 >85%~90% 时，F2FS 频繁前台 GC 会直接卡住录像码流写入。软件调优可大幅缓解调度与内存抖动，但**无法替代物理磁盘空间**；WebUI 内置「一键本机瓶颈自检」与「安全 fstrim」工具辅助定位和缓解。

---

## 二、四档模式与 12GB / 16GB 自动适配

### 1. 运行档位对比（即时切换，0 分区改动）

| 档位 | 适用场景 | `top-app` / `camera` uclamp | WALT `down / up` | 后台 `uclamp.max` | 游戏引擎 & GPU `idle_timer` |
| :--- | :--- | :---: | :---: | :---: | :---: |
| **均衡顺滑 (`balanced`)** | **日常推荐**（0 常驻） | `12%` / `22%` / `28%` | `68 78` / `80 88` | `18%` | 原厂（2 库 / `80ms`） |
| **影像高响应 (`camera`)** | 集中拍照、连拍、拍视频 | `15%` / `25%` / `30%` | `65 75` / `76 85` | `15%` | 原厂（2 库 / `80ms`） |
| **游戏性能 (`game`)** | 大型 3D 游戏稳帧 | `25%` / `22%` / `28%` | `58 68` / `70 78` | `12%` | 扩展 6 大引擎库 / `120ms` |
| **原厂观察 (`stock`)** | 对比测试 / 临时关闭 | 全部安全还原原厂 | 原厂 `85 85` / `95 95` | `max` | 原厂（2 库 / `80ms`） |

> 切换离开「游戏性能」档或执行还原时，`/proc/sys/walt/sched_lib_name` 与 `/sys/class/kgsl/kgsl-3d0/idle_timer` 会自动精准恢复原厂值，不残留高功耗状态。

### 2. 12GB / 16GB 内存规格自动适配
- **12GB 机型**（`MemTotal ≤ 13 GiB`）：`swappiness=80`、`max_cached_processes=24`、`read_ahead_kb=128`、保持原厂 `watermark_scale_factor=48`（在 12GB + 12GB LZ4 ZRAM 架构下保住热代码页减少磁盘回读）。
- **16GB 机型**（`MemTotal > 13 GiB`）：`swappiness=60`、`max_cached_processes=36`、`read_ahead_kb=128`、保持原厂 `watermark_scale_factor=48`。

---

## 三、安全底线与工程设计

- **默认 0 常驻守护**：核心参数一次性写入即持久生效，无高频死循环，0% 额外 CPU 占用。
- **坚决不解锁温控、不触碰充电硬件**：
  - 折叠屏机身轻薄，强锁频/清除温控节点会导致 77~82°C 过热甚至硬件保护死机；
  - 绝不碰 `/sys/kernel/debug/pmic-votable/*` 等充电节点，与独立充电模块（如 `pd2303_charge`）完全零节点重叠、天然互补。
- **可选「充电感知高温自动柔化」守护**（默认关闭）：
  - 零 fork 纯内建读取真实外壳温区 `tz_shell_tmax` + 电池温度，双屏 + AOD 感知（息屏自动进入 30s 休眠）；
  - 双温分档退让：**充电中 外壳≥40.5°C 或 电池≥39°C**（<37°C/<36.5°C 恢复）、**离电日常 外壳≥42°C 或 电池≥40°C**（<38°C/<37.5°C 恢复）、**离电游戏 外壳≥44°C 或 电池≥41.5°C**（<40°C/<38.5°C 恢复）；柔化时仅释放激进升核与前台算力地板，保留 `mem_qos=100ms` 与后台封顶，防止撞上系统温控红线断崖停核；
  - 附带每 60s 亮屏静默检查 `camera.provider` / `cameraserver` / `vivocameraserver` 是否因异常重启掉组，掉组即自动归位。
- **跨软重启 100% 防堆叠**：采用 `boot_id + pid + starttime + cmdline` 四重校验目录锁，软重启或重复刷入绝不堆叠僵尸脚本。
- **冲突自动退让**：启动时自动检测 `xfold3turbo` / `AppOpt` / `uperf` / `fas-rs` 活进程，发现即主动暂停互写并在 WebUI 提示。

---

## 四、安装、使用与一键回滚

1. **安装前准备**：若此前安装过 `xfold3turbo`、`AppOpt`、`uperf` 或 `fas-rs`，请先在 KernelSU 管理器中**禁用**它们，避免两套调度脚本互殴。
2. **刷入模块（热部署即装即用）**：在 KernelSU 管理器选择 `pd2303_smooth_v1.1.2.zip` 刷入。
   - **无需重启或软重启**（尤其适合未解锁 BL 临时 Root）：模块安装末尾会自动脱离应用 cgroup 在后台完成热部署并实时生效，返回模块页刷新即可直接点「打开」进入 WebUI。
   - *(若刷入时提示存在旧模块冲突，请在 KSU 禁用旧模块后，进入本模块 WebUI 点击「立即应用优化」即可。)*
3. **WebUI 功能**：
   - **调优控制**：四档一键切换、5 项分开关（含高温自动柔化与 1 天诊断采集）、三大按需维护工具（相机/SF 归组、安全 fstrim、3 个核心包 4 重门禁 `speed-profile` 编译）。
   - **核验与自检**：一键本机瓶颈自检（存储/Trim/温控/归组/冲突）、实时遥测、直读内核真值核验矩阵。
   - **日志与导出**：实时查看 `run.log`，一键将诊断 CSV 导出至 `/sdcard/Download/pd2303_smooth_diag/` 或清空历史 CSV。
4. **一键还原 / 卸载**：
   - 在 WebUI 点「一键还原原厂」或命令行执行 `sh /data/adb/modules/pd2303_smooth/bin/smooth_ctl.sh revert`；
   - 在 KernelSU 卸载模块时，`uninstall.sh` 会自动先停守护、精准还原所有被触碰过的节点并清理 `/data/adb/pd2303_smooth/` 状态目录。
