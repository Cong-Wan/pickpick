<!--
version: 1.0
author: wilbur
decription: Windows 初版构建说明
-->

# pickpick Windows 初版

代码在仓库的 `windows/`。C ABI 空桩在仓库根的 `native/bridge/`，与后续的 `similarityCore` 构建目录并列。

这是方案 1.2 的 P2 到 P4，加上 W9 的系统回收站和安装包清单。`pickpick.exe` 和同目录的 `pickpick_bridge.dll`、`cudart64_13.dll` 放在一起才能分析真实相册。打开的是某一个相册文件夹，不是相册的上层目录。

## W4 纯 Rust 契约

`pickpick-core` 对齐当前 Swift：

- 照片、源文件、拍摄时间、分组快照、废纸篓 DTO
- `clear_delete_mark`，以及清单里已勾选照片的批量取消。取消标记不改喜欢，也不增加喜欢修订号
- 撤回时喜欢修订号变过，不把喜欢打回去
- `reconcile`、预览顺序、只看喜欢时的定位校正
- 分组请求和快照校验。失败只返回错误。`publish_if_valid` 失败时不替换旧快照
- `import_id`、`request_id`、`library_id`、`revision`、`dialog_id`。路由与 `appRoute.swift` 相同。废纸篓弹窗是清单、确认、执行、结果四个阶段

`pickpick-rules` 补上当前视图的布局数字，以及按下/松开：

- 日期栏宽 232 / 紧凑 185，封面 46 / 36，内容最大宽 1140
- 相似组网格最小列宽 312 / 255，间距 18 / 12，单卡最大宽 520
- 正常组取样、像素对齐的单元格宽、稀疏填充
- 相似组拼图高度夹在 150 到 208，三张时右列 `(width - 2) / 3`
- 直方图锚在画布左上角，边距 12
- 按下时记录路由、弹窗、图库（含修订号）、组、队首。松开时上下文相同才提交一次。触控板相位机还没做

这些仍然不访问磁盘，也不创建窗口。

## W5 扫描、时间、假回收站

`pickpick-platform` 做顶层扫描、7 级拍摄时间和回收站预检：

- `FindFirstFileEx` 只扫顶层。跳过 `.`、`..`、点开头、隐藏、系统、重解析点
- 文件夹对话框是可替换的函数。正式路径用 `IFileOpenDialog` 单选文件夹，单测不弹窗
- 文件身份是卷序列号加 128 位文件 ID。图库 ID 用卷 GUID 最终路径
- 配对调用已有的 `pair_file_names`
- 拍摄时间按 RAW、JPG、其他的 DateTimeOriginal，再 DateTimeDigitized、TIFF DateTime、文件修改时间、未知。RAW 不读预览 JPEG 的时间。`dayKey` 用拍摄地墙上的日期
- exiv2 0.28.5 用 MSVC `/MD` 编在仓库外的 `third_party/exiv2-0.28.5-md`。RW2 走 `Rw2Parser::decode`，不调用会并入预览 JPEG 的 `readMetadata`
- 回收站预检仍由调用方传入移动函数。`NumberOfLinks > 1` 整批拒绝。正式移动见下面的 W9

`cargo test` 需要先运行 `vcvars64.bat`，因为时间桥要链接这份 exiv2。

## W6 界面

`pickpick-ffi`、`pickpick-ui`、`pickpick-app` 在同一个 workspace 里。窗口内容区初始 1360×860 DIP，最小 960×640。颜色用方案 5.5 的 sRGB 令牌，不读系统深色主题。英文和数字是 `Segoe UI Variable Text`，中文是 `Microsoft YaHei UI`。线框图标线宽 1.5 DIP。

页面不合并导航：首页、打开方式、分析、预览、日期分组、挑选（单图、双图、模板、缓冲、快捷键）、待删除清单。文案用 Mac 界面里的中文。快捷键只调用已有的 `map_key`、`PressCommit` 和选片事务，界面自己不解释 A、D 或方向键。

主画布的原图请求键不含窗口大小和缩放。换照片、换源会先清掉纹理。适应是 1 倍，步长 0.5，上限 5。直方图小框锚在画布显示区域左上角，边距 12 DIP。指定 JPG 失败就停在 JPG，不改显 RAW。指定 RAW 目前显示“无法显影此 RAW 原图”，不用内嵌 JPEG 或配对 JPG。

JPG 像素走仓库外已经编好的 libjpeg-turbo，和 `win_image_source.cpp` 一样解成 RGB 并校正 EXIF 方向。`build.rs` 在找不到头文件或没有 `vcvars64` 的 `INCLUDE` 时不失败，解码函数会返回缺口说明。

分析 C ABI 这一段没有链进界面进程。`pickpick_analyze_start` 还在 `native/bridge` 的静态库里，那份库要带上 similarityCore 和 OpenCV。链不过时窗口和状态机仍然能编译。真实图库选择“挑选照片”会进入失败页，错误码 6，不把空结果当成分析成功。示例图库三套走预置分组，不跑真实分析。示例图库的待删除按钮只提示“不会移动文件”，不调用 `IFileOperation`，也不跑假移动。非示例清单可以打开待删除清单，确认后结果页写明没有文件被移动。

在已经调用过 `vcvars64.bat` 的终端：

```text
cargo build --manifest-path windows/Cargo.toml
cargo run --manifest-path windows/Cargo.toml -p pickpick-app
```

## W9 真回收站与安装包

`IFileOperation::DeleteItem` 的标志是 `FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT`，不多加别的位。移入后用回收站 `IShellFolder` 按原始路径匹配刚刚进去的项，记下解析路径。匹配不到就记待核实，不猜 `$R` 文件。放回只用这条记录做 `MoveItem`。原路径已经有文件时这一份失败，不覆盖。放回后的清单沿用删除前的显示名、拍摄时间和原图像素尺寸。相似组只剩一张时并入当日普通列表。示例图库仍然不移动文件。

检查程序只在 `C:\Users\wilbur\Documents\third_party\trash-drill` 里新建副本，不碰别的目录：

```text
cargo build --manifest-path windows/Cargo.toml -p pickpick-platform --bin trash_drill
windows\target\debug\trash_drill.exe
```

通过时打印「全部通过」。

安装包脚本在 `windows/pack/stage-package.ps1`。它列出并收集 `pickpick.exe`、`vcruntime140.dll`、`vcruntime140_1.dll`、`msvcp140.dll`、延迟加载的 `cudart64_13.dll`，以及三套示例的构建说明 `samples.txt`。不包含 CUDA Toolkit，不包含 Mac 版 OpenCV，并用 `dumpbin /dependents` 确认依赖 `VCRUNTIME140.dll`。产物在 `windows/pack/dist/`，不入库。

## 未做

- 把 `native/bridge` 的分析 C ABI 链进 `pickpick.exe`
- CUDA 近邻作为界面默认后端
- RAW 显影显示

仓库根的 `native/bridge/c_api.cpp` 只是 C ABI 空桩。`pickpick_analyze_start` 返回空句柄，`pickpick_analyze_wait` 得到错误码 6，消息说明初版未链接 similarityCore。`pickpick_matcher_probe` 报告 CUDA 不可用，原因是初版未链接驱动。

## 测试

在 `windows/` 目录：

```text
cargo test
```

六个 crate 都要过：`pickpick-core`、`pickpick-rules`、`pickpick-platform`、`pickpick-ffi`、`pickpick-ui`、`pickpick-app`。core、rules、ui 没有 `unsafe`。平台 crate 调用 Win32 和 exiv2。ffi 在链上 libjpeg 时才有解码用的 `unsafe`。先运行 `vcvars64.bat`，再在 `windows/` 执行 `cargo test`。

单独编译空桩（不要把目标文件留在仓库里）：

```text
g++ -std=c++20 -Wall -Wextra -c native/bridge/c_api.cpp -o /tmp/pickpick_c_api.o
```

这条命令在仓库根目录执行。产品链接不用 MinGW，这里只确认空桩能单独编过。

## 正式分析配置

与 Mac `similarityBridge.mm` 的 `coreDefault` 相同，不是结构体默认的 0 线程和 `full`：

- `feature_threads = 8`
- `pair_threads = 6`
- 检索模式 `hybrid`

`parse_candidate_mode(None)` 得到 `hybrid`。只接受 `full`、`timeLayout`、`hybrid`，其它字符串返回错误码 2，不进入核心。

## 留给后续实现的环境变量

名字先留着，本版不读取进程环境：

- `PICKPICK_MATCHER`：`auto` / `cpu` / `cuda`
- `PICKPICK_RAW`：`auto` / `cpu` / `cuda`
- `PICKPICK_CANDIDATE`：`full` / `timeLayout` / `hybrid`，缺省 `hybrid`

## 本机工具链

Rust 1.101.0，宿主 `x86_64-pc-windows-msvc`。OpenCV 4.14.0 用 VS 2022 Build Tools 的 `cl.exe` 静态编出，运行库 `/MD`，安装在仓库外的 `C:/Users/wilbur/Documents/third_party/opencv-4.14.0-msvc`。组件是 `core imgproc imgcodecs features2d calib3d`，`features2d` 带上了它依赖的 `flann`。libjpeg-turbo 的 NASM SIMD 在这份 CMake 4.4 上会把 `MSVC_RUNTIME_LIBRARY` 套到汇编目标，所以关闭了 `ENABLE_LIBJPEG_TURBO_SIMD`。SIFT 仍在 `features2d` 里。

在已经调用过 `vcvars64.bat` 的终端，于仓库根目录：

```text
cmake -G Ninja -S native -B build/native -DCMAKE_BUILD_TYPE=Release
ninja -C build/native
build/native/similarityCore/clusteringCheck.exe
```

`clusteringCheck` 与 `abiCheck` 已在本机跑过，输出都是「全部通过」。`abiCheck` 对照 C ABI 和直接调用 `analyze`，并检查取消、坏 JPEG、短边不足、RW2 与 CR2 内嵌预览。`similarityCore.lib` 的默认库是 `MSVCRT`，没有 `LIBCMT`。`clusteringCheck.exe` 依赖 `VCRUNTIME140.dll` 和 UCRT，不包含 Mach-O。

## 与 Mac 源码有意不同的两处

- 配对键按 ASCII 小写折叠主文件名。`Rose.JPG` 与 `rose.RW2` 是一张。Mac 扫描器的配对键区分大小写。
- 照片 ID 的长度前缀是 `u64` little-endian。Mac `stableIdentity` 用 big-endian。方案正文只写了“长度前缀”。
