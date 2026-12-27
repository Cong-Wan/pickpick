<!--
version: 1.0
author: wilbur
decription: Windows 初版构建说明
-->

# pickpick Windows 初版

代码在仓库的 `windows/`。C ABI 空桩在仓库根的 `native/bridge/`，与后续的 `similarityCore` 构建目录并列。

这是方案 1.2 的 P2，加上可以单测的纯规则（配对、输入映射、布局数字、错误码、`coreDefault`、预算常数、回收站预检），以及 W4 的纯 Rust 契约。不是可安装的 `pickpick.exe`，没有窗口。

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

## 未做

- wgpu / winit 界面
- CUDA 近邻
- RAW 显影
- `IFileOperation` 回收站
- OpenCV / similarityCore 链接

仓库根的 `native/bridge/c_api.cpp` 只是 C ABI 空桩。`pickpick_analyze_start` 返回空句柄，`pickpick_analyze_wait` 得到错误码 6，消息说明初版未链接 similarityCore。`pickpick_matcher_probe` 报告 CUDA 不可用，原因是初版未链接驱动。

## 测试

在 `windows/` 目录：

```text
cargo test
```

两个 crate 都要过：`crates/pickpick-core`、`crates/pickpick-rules`。库代码没有 `unsafe`。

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
