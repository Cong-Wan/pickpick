<!--
version: 1.0
author: wilbur
decription: Windows 照片分析历史的独立验收、基线对比及复核方法
-->
# Windows 照片分析历史验收

## 结果

`feature/analysis-history` 基于 `feb10b2`。Windows V1.2 的 Debug 和 Release 构建均通过原生检查和 20 个跨进程验收阶段。Release 暂存包已在 Windows 10 x64 上启动并完成窗口操作。macOS 本次完成[接入方案](../plan/analysisHistory.md)，代码和运行验收留待 macOS 环境。

本次可执行文件位于 `.build/analysisHistory/windows/x64/stage/1.2/pickpick.exe`，运行时需保留同目录的 DLL。首页右下角选择“分析历史”，打开文件夹后选择“挑选照片”。新用户首次完成分析后才会出现记录。

## 基线对比

使用 `abiCheck.exe` 生成的 1600×1200 JPEG。目录甲含 3 张照片，分为两天，其中一天有一组相似照片。目录乙含 1 张照片，两个目录的末级名称相同。原生匹配器设为 `cpu`，检索设为 `hybrid`。从 `Shell.accept_drop` 开始计时，到进入日期分组为止，包括扫描、复核、结果读取或计算。表内为本机各一次 Release 运行的实测值。

| 场景 | 基线耗时 | 功能分支耗时 | 基线分析循环次数 | 功能分支分析循环次数 |
| --- | ---: | ---: | ---: | ---: |
| 首次打开甲 | 627 ms | 621 ms | 108 | 102 |
| 切换到乙 | 215 ms | 242 ms | 37 | 37 |
| 从乙返回甲 | 598 ms | 6 ms | 101 | 0 |
| 新进程重新打开甲 | 未测 | 3 ms | 未测 | 0 |

`analysis_calls` 记录在分析页面执行 `Shell.pump` 的次数。原生 `start_analysis` 由该循环启动。恢复时，验收程序检查点击“挑选照片”后立即进入分组页、分析循环次数增量为零、快照绑定本次请求与修订号，并核对完整分组、统计、选片记录和日期。旧版在从乙返回甲时再次启动分析，触发了恢复断言。

## 场景

[analysisHistoryCheck.rs](../../apps/windows/crates/pickpick-ui/examples/analysisHistoryCheck.rs) 在 `.tmp/` 下创建独立目录，每个阶段启动独立进程，使用隔离的 `LOCALAPPDATA` 和 `PICKPICK_PROTECT_INDEX`。两个构建配置均通过下列阶段。

| 阶段 | 实际结果 |
| --- | --- |
| `cancel`、`failed` | 示例、首次仅预览、主动取消、空目录、全部解码失败均未生成历史文件 |
| `switch`、`restart`、`undo` | 直接切换、返回首页和跨进程重启保留分组、日期、预览位置及筛选。甲恢复 2 张保留、1 张喜欢、1 张待删除。待删除清单无勾选，撤回后重启仍为 0 张待删除 |
| `manual`、`offline` | 取消重新分析后内存和磁盘仍保留上次快照。完成重算后请求标识改变，原有喜欢标记保留。离线目录提示后可继续打开其他目录 |
| `changed`、`replaced`、`removed` | 新增、同名替换及移走文件后重新分析。替换文件使用相同 JPEG 字节和修改时间，新文件未继承原标记和撤回步骤，未变化的照片保留进度 |
| `paired`、`pairedReuse` | 加入同名 `SOLO.RW2` 后，3 张逻辑照片中有 1 张 JPG 与 RAW 配对。首次重算，配对照片未继承旧标记。重开时恢复，分析循环次数为零 |
| `corrupt`、`repaired`、`invalidGroup` | 截断快照后重新分析，再次打开可恢复。清空某天的有序照片并重新编码后，快照校验发现分组不一致，应用重新分析 |
| `corruptProgress`、`corruptIndex` | 进度校验失败时提示用户，保留有效分组，打开并返回后原进度文件字节不变。索引截断后手动打开目录可复用分组并重建索引 |
| `config`、`unwritable` | 检索由 `hybrid` 改为 `full` 后重新分析。用普通文件占用用户数据目录时，应用提示保存失败，仍能完成喜欢并保留操作 |
| `recent` | 依次分析 13 个长中文路径目录，最近列表保留 12 项，可滚动查看完整路径。手动打开已移出列表的目录后直接恢复并回到首位 |

验收比对了两个样本目录下的 JPEG 字节和文件数，以及配对后的 JPG 和 RW2 字节。隔离恢复索引没有生成。未执行回收、放回或真实图库操作。原生检查输出的 JPEG 截断和 PanasonicRaw 元数据警告来自生成样本。

## 窗口与构建

- 在 960×640 和 1360×860 窗口验证历史入口、同名目录、空列表、长路径、滚动、恢复状态和重新分析入口。离线目录返回首页并显示设备连接提示。
- 在已分析目录的预览页标记喜欢，约 0.8 秒后关闭窗口。重启后显示“已喜欢”。取消喜欢并保持窗口打开，定时保存只改动 1 个 `.prog` 文件，`.snap` 未改动。再次启动显示喜欢数为 0。
- 从暂存包使用 `auto` 匹配设置打开之前用 `cpu` 分析的目录，生成 1 份新快照。退出后重新打开显示已恢复，快照摘要和最后写入时间保持不变。
- 运行 `clusteringCheck`、`rawDevelopCheck`、`abiCheck` 和 `folderCheck`，CUDA 近邻使用 GeForce RTX 4060 Ti，RAW 对照最大绝对误差为 0。暂存包内 8 个文件的 SHA-256 均符合 `MANIFEST.sha256`。程序和桥接 DLL 与验收构建一致，普通导入及延迟导入检查通过。
- `cargo clippy --workspace --lib --examples --no-deps --locked --offline --release` 与基线各有 30 条警告。按文件和诊断文本比较，未新增警告。`git diff --check` 通过。Cargo 依赖及锁文件未变。

## 复核

本机使用 PowerShell 5.1、MSVC 14.44.35207、Rust 1.101.0、CUDA Toolkit 13.5 和已校验的离线依赖。仓库根目录下可用以下命令重新构建。`-Stage` 需要新的暂存目录。

```powershell
$dep = (Resolve-Path .build/issueVerified/windows/x64/deps/14.44.35207-6A505A35B59815E7E2B3).Path
$build = '.build/analysisHistoryReplay'
& ./scripts/windows/build.ps1 -Configuration Debug -BuildRoot $build -DependencyRoot $dep
& ./scripts/windows/verify.ps1 -Configuration Debug -BuildRoot $build -DependencyRoot $dep
& ./scripts/windows/build.ps1 -Configuration Release -BuildRoot $build -DependencyRoot $dep -Stage
& ./scripts/windows/verify.ps1 -Configuration Release -BuildRoot $build -DependencyRoot $dep
```

本次构建日志位于 `.build/analysisHistory/logs/windows/feb10b2/`，基线日志和窗口截图位于 `.build/analysisHistory/evidence/`。验收使用本地生成的小型图库。大规模图库的扫描耗时、异常断电和多进程同时编辑同一目录的行为尚未实测。
