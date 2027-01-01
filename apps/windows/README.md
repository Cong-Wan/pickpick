# pickpick Windows

## 安装与首次使用

运行 `pickpick-windows-v1.2-x64.exe`，选择可写入的文件夹和需要的快捷方式。向导会在所选位置新建 `pickpick-V1.2`，逐个校验文件。安装完成后可直接启动。使用便携包时，将 ZIP 完整解压至新目录，再打开 `pickpick.exe`。旧版本可独立保留。

启动后将照片文件夹拖到首页，或按 `Ctrl+O` 选择文件夹。选择“预览照片”可以浏览和标记喜欢。选择“挑选照片”后，左侧按拍摄日期导航，右侧可逐张挑选正常照片或进入相似组对比。点击首页右下角的“原件恢复”可查看本机保存的记录，核对放回位置，再手动放回暂存的原件。

## 分析历史

首次完成“挑选照片”分析后，应用在本机保存该文件夹最近一次有效的分析结果。下次从首页右下角打开“分析历史”，选中文件夹并点击“挑选照片”，即可继续上次的挑选。也可以拖入原目录或按 `Ctrl+O`。列表按最近使用顺序显示 12 个文件夹，点击“路径”可查看完整位置。较早的目录仍可手动打开。

应用每次重新导入都会扫描并复核原片。照片和分析配置一致时直接恢复日期分组、相似组、选中日期以及保留、喜欢和待删除标记。分组页左上角会显示上次分析时间。增减、替换照片或更改 JPG 与 RAW 的配对会触发重新分析，只有身份和版本均一致的照片保留原标记。点击分组页的“重新分析”可以主动重算，取消时返回原分组。

记录位于 `%LOCALAPPDATA%\pickpick\analysis-history`。选片进度有改动时约每 2 秒写入一次，返回首页、切换文件夹和正常关闭窗口时保存余下改动。首次仅预览、示例图库和未成功完成的分析不会新增历史。重新打开待删除清单时需要重新勾选和确认。历史与原件保护、放回索引分别保存。详见[设计方案](../../docs/plan/analysisHistory.md)和[验收记录](../../docs/report/windowsAnalysisHistoryAcceptance.md)。

## 构建

在 Windows x64 构建时需要 VS 2022 Build Tools 的 C++ 工具、Windows SDK、CMake、Ninja、NASM、CUDA Toolkit 13.5 和 Rust 1.101.0 MSVC。预先准备 Cargo 锁文件对应的离线缓存及[依赖源包](../../third_party/windows/README.md)。用 PowerShell 5.1 从仓库根目录运行。示例使用 PATH 中的 Rust。如需指定工具链，向各入口传入 `-RustBin <目录>`。脚本从自身位置定位仓库。构建机无需 NVIDIA 设备即可编译所有 CPU 和 CUDA 后端，但必须提供所列 Toolkit、JPEG、OpenCV、LibRaw、Exiv2 静态库和 MSVC 动态 CRT。

```powershell
& ./scripts/windows/bootstrap.ps1 -Offline
& ./scripts/windows/build.ps1 -Configuration Debug
& ./scripts/windows/verify.ps1 -Configuration Debug
& ./scripts/windows/build.ps1 -Configuration Release -Stage
& ./scripts/windows/verify.ps1 -Configuration Release
```

首次构建时，`bootstrap.ps1` 默认从仓库内的 `third_party/windows/` 读取三个源包，生成 LibRaw 0.22.3 和启用线程局部 SIMD 分派的 libjpeg-turbo 3.1.2。NASM 必须可用。再次运行时直接校验当前配方的完整安装清单。要从其他目录读取源包，可在首次构建时传入 `-CacheRoot <目录>`。要复用指定的安装目录，向各入口传入相同的 `-DependencyRoot <目录>`。可通过 `PICKPICK_VCVARS64` 指定批处理，通过 `-CudaRoot` 覆盖 `CUDA_PATH`。构建机需要 Toolkit。`-BuildRoot` 可换用新的输出目录。显式编译目标时，构建和验证同时传 `-Target x86_64-pc-windows-msvc`。

构建使用 CMake Ninja 的 `native/<配置>` 和 Cargo 的 `cargo/[目标三元组/]<配置>`，均在 `.build/windows/x64` 下。`build.ps1` 自动传入桥接 DLL、JPEG 与 Exiv2 路径，从 Cargo JSON 获取 EXE，并核对 EXE 目录下的桥接及 CUDA 运行库摘要。缺少必须的库、头文件或运行库时构建失败。`-Stage` 只接受 Release，显式使用同一构建的 `pickpick.exe` 与 `pickpick_bridge.dll`。`stage/<应用版本>` 必须尚不存在，目录内的 `MANIFEST.sha256` 记录 EXE、桥接 DLL、VC143 CRT、CUDA 运行库与示例说明，递归检查包内 PE 普通和延迟导入。重新验收使用新的 `-BuildRoot` 并显式复用依赖目录。暂存包仍需干净机器安装及许可证核对。

## 生成安装包

准备与本次构建依赖一致的第三方许可目录，包含 `THIRD-PARTY.txt`、`NVIDIA-CUDA-EULA.txt`、`Rust-crates.txt`、`OpenCV/`、`LibRaw-0.22.3/`、`exiv2-0.28.5/` 和 `Rust/`。在仓库根目录运行以下命令，`-LicenseRoot` 指向该目录，`-Destination` 指向尚未创建的目录。脚本使用 .NET Framework 4.x 自带的 x64 C# 编译器生成中文安装向导、便携 ZIP 和 `SHA256SUMS.txt`。

```powershell
& ./apps/windows/pack/buildInstaller.ps1 -Stage .build/windows/x64/stage/1.2 -LicenseRoot .build/licenses -Destination .build/windows/x64/release/1.2
```

## 运行方式与格式

直接启动对应配置目录下的 `pickpick.exe` 或暂存包中的 EXE。程序加载同目录的 `pickpick_bridge.dll`；正式图库通过这份 DLL 执行真实相似度分析。`cudart64_13.dll` 和 VC143 CRT 随暂存包分发，Windows 系统 DLL 由系统提供。目标机无需编译工具链，CUDA 加速另需可用的 NVIDIA 驱动和受支持设备。

- `PICKPICK_MATCHER=auto`（默认）选择可用 CUDA 近邻，否则使用 CPU。`cpu` 强制 CPU，`cuda` 请求加速并在后端不可用时回退 CPU。
- `PICKPICK_RAW=auto`（默认）优先使用可用 CUDA 显影，`cpu` 强制 CPU，`cuda` 请求 CUDA 并在不可用或显影后端失败时使用 CPU。实际显影使用的后端由原生接口返回。
- 独立 JPG/JPEG 原图走 libjpeg-turbo；CR2/RW2 由 LibRaw 拆包，JPEG 配对切换按各自来源。RAW 原图显示走显影接口，分析可使用内嵌预览；纯 RAW 缩略图走显影，配对小图优先 JPG。不能显影的 RAW 显示失败原因。PNG、WebP、AVIF、HEIC、HEIF 由 Windows WIC 处理，支持情况取决于本机解码器。

本机已验证真实 CPU/CUDA 显影、CUDA 近邻和暂存包实际加载路径。独立无驱动和无 Toolkit 目标机环境仍需实测。

## 验证与文件保护

`verify.ps1` 核对桥接和 CUDA 运行库摘要并运行 `clusteringCheck`、`rawDevelopCheck`、`abiCheck`、`folderCheck` 和 `analysisHistoryCheck`。分析历史检查在 `.tmp/` 下使用生成的照片、独立子进程和隔离的用户目录，覆盖切换、重启、选片进度、记录损坏和配对变化。CUDA 不可用时原生检查报告跳过 CUDA 对照。额外显式传入 `-ShellCopies` 才会调用 `trash_drill --shell` 执行真实 Shell 副本回收和放回。此入口独立创建 `.tmp/trashDrill` 下的随机目录和索引。子进程放回校验目录身份与日志摘要。禁止拿真实索引运行验收。

正式应用打开“原件恢复”时读取 `%LOCALAPPDATA%\pickpick\protect-index`。启动时直接显示首页。同卷 `pickpick-protect` 目录保存待放回的原件。清单确认时回收的是副本，应用放回取回原件。根目录替换拒绝场景会保留待放回的隔离记录。不要将保护目录、索引或验收副本纳入构建清理。详见 [P0 验收](../../docs/report/windowsP0Acceptance.md)。

## 平台行为

Rust 工作区包含 app、ui、core、rules、platform、ffi 六个 crate。顶层扫描跳过隐藏项与重解析点，优先读取 RAW 主图拍摄时间。配对键按 ASCII 小写折叠主文件名，照片 ID 长度前缀为小端。Mac 配对区分大小写，长度前缀为大端。正式分析沿用 8 个特征线程、6 个照片对线程及 `hybrid` 检索。示例图库使用预置分组。
