# pickpick Windows

在 Windows x64 安装 VS 2022 Build Tools 的 C++ 工具、Windows SDK、CMake、Ninja、CUDA Toolkit 13.5 和 Rust 1.101.0 MSVC。预先准备 Cargo 锁文件对应的离线缓存及[依赖源包](../../third_party/windows/README.md)。用 PowerShell 5.1 从仓库根目录运行。若 Rust 在 PATH，省略 `-RustBin`。脚本从自身位置定位仓库。

```powershell
$tools = @{ RustBin = '../third_party/rust-stable-msvc/bin' }
& ./scripts/windows/bootstrap.ps1 @tools -Offline -CacheRoot ../third_party
& ./scripts/windows/build.ps1 @tools -Configuration Debug
& ./scripts/windows/verify.ps1 @tools -Configuration Debug
& ./scripts/windows/build.ps1 @tools -Configuration Release -Stage
& ./scripts/windows/verify.ps1 @tools -Configuration Release
```

`-CacheRoot` 只在冷构建时传入。复用缓存时去掉该参数，或向各入口显式传入 `-DependencyRoot`。旧安装过渡配置是 `-DependencyRoot ../third_party`。可通过 `PICKPICK_VCVARS64` 指定批处理，通过 `-CudaRoot` 覆盖 `CUDA_PATH`。构建机需要 Toolkit。`-BuildRoot` 可换用新的输出目录。显式编译目标时，构建和验证同时传 `-Target x86_64-pc-windows-msvc`。

构建使用 CMake Ninja 的 `native/<配置>` 和 Cargo 的 `cargo/[目标三元组/]<配置>`，均在 `.build/windows/x64` 下。`build.ps1` 自动传入桥接 DLL、JPEG 与 Exiv2 路径，从 Cargo JSON 获取 EXE。`-Stage` 只接受 Release。`stage/<应用版本>` 必须尚不存在，目录内的 `MANIFEST.sha256` 记录 EXE、桥接 DLL、VC143 CRT、CUDA 运行库与示例说明。重新验收使用新的 `-BuildRoot` 并显式复用依赖目录。暂存包仍需干净机器安装及许可证核对。

## 验证与文件保护

`verify.ps1` 运行 `clusteringCheck`、`abiCheck` 和 `folderCheck`，只使用新生成的样本。额外显式传入 `-ShellCopies` 才会调用 `trash_drill --shell` 执行真实 Shell 副本回收和放回。此入口独立创建 `.tmp/trashDrill` 下的随机目录和索引。子进程放回校验目录身份与日志摘要。禁止拿真实索引运行验收。

正式应用读取 `%LOCALAPPDATA%\pickpick\protect-index`，在同卷 `pickpick-protect` 中保留待放回原件。清单确认时回收的是副本，应用放回取回原件。根目录替换拒绝场景会保留待放回的隔离记录。不要将保护目录、索引或验收副本纳入构建清理。详见 [P0 验收](../../docs/report/windowsP0Acceptance.md)。

## 平台行为

Rust 工作区包含 app、ui、core、rules、platform、ffi 六个 crate。顶层扫描跳过隐藏项与重解析点，优先读取 RAW 主图拍摄时间。配对键按 ASCII 小写折叠主文件名，照片 ID 长度前缀为小端。Mac 配对区分大小写，长度前缀为大端。正式分析沿用 8 个特征线程、6 个照片对线程及 `hybrid` 检索。示例图库使用预置分组。
