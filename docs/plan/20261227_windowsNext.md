<!--
version: 1.0
author: wilbur
decription: pickpick Windows 版现状与 win 分支后续开发顺序
-->

# Windows 版后续开发计划

日期：2026-12-27。对照仓库 `Cong-Wan/pickpick`，提交 `8805c131f0694bdbeff22ea572ab7e136b5d7fb4`（产品版本 2.3，提交说明「发布版本 2.3 并修复待删除复原与曲线定位」）。架构约束仍以 `docs/plan/20261227_windowsArchitecture.md`（方案 1.2）为准。本文只排已经落地的代码和本机工具链之后的实施顺序。

## 1. 仓库位置

| 位置 | 内容 |
| --- | --- |
| `C:\Users\wilbur\Documents\pickpick` | 分支 `win`，基于产品版本 2.3。Windows 初版在 `windows/`，C ABI 空桩在 `native/bridge/` |
| `C:\Users\wilbur\Documents\pickpick-windows-src` | 代理写的 Windows 初版，没有 `.git`。约 2900 行 Rust / C 桩，外加方案 1.2 |

SSH 公钥已登录为 `Cong-Wan`。初版已放入本分支：纯规则在 `windows/`，C ABI 空桩在 `native/bridge/`。`windows/target/` 已写入 `.gitignore`，不入库。

## 2. Mac 基线

进程分层与方案第 2 节一致，且源码已核对：

- Swift 应用约 16774 行。会话主体在 `appStore.swift`（2302 行）、`photoImageService.swift`（1783 行）、`resourceCoordinator.swift`（739 行）、`trashFileService.swift`（742 行）。
- `similarityCore` 约 11216 行 C++20。`CMakeLists.txt` 里 Accelerate、`.mm` 工具都在 `if(APPLE)` 内。`target_compile_options(similarityCore PRIVATE -Wall -Wextra)` 写在该条件之外，MSVC 会把 `-Wall` 当成 `/Wall`。
- 应用桥 `pickpickApp/bridge/CMakeLists.txt` 在非 Apple 上直接 `FATAL_ERROR`。Debug 的 `NDEBUG` 加在这个桥的 `similarityCore` 目标上，核心自己的 CMake 没有这条定义。
- 产品配置在 `similarityBridge.mm`：`kFeatureThreads = 8`，`kPairThreads = 6`，检索默认 `hybrid`，`PICKPICK_CANDIDATE` 只接受 `full`、`timeLayout`、`hybrid`。
- 算法版本 `2.0.0`，特征版本 `rootsift-pyramid-v1`。仓库内 OpenCV 是 4.14.0 的 Apple 静态库，`libopencv_core.a` 含 Mach-O 64 位目标，不能链进 Windows。
- 三套示例在 `sampleLibraryLoader.swift`：山野之行、东京街头、海岸漫游。图片是 `pickpickApp/resources/samples/*.webp`。
- 2.3 相对旧方案多出的行为：`reviewEngine.clearDeleteMark`；待删除清单的单张取消、勾选批量取消；`trashRestoreBuilder` 用删除前的完整照片属性恢复显示名、拍摄时间和原图尺寸；RGB 曲线固定在画布显示区域左上角，边距 12 pt（`photoCanvas.swift` 的 `histogramCanvasMargin`）。方案 1.2 第 5.5 节仍写「小框跟着变换后图像的左上角」，与当前 `master` 相反。Windows 界面按 `photoCanvas.swift` 实现。
- Mac 自己未完成的只有 `docs/plan/20261224_photoSelectionTodo.md` 的 T6（真实废纸篓验收）、T7（第二套相机图库）、T8（临时目录清理）。T6 对应 Windows 的回收站实机项，T7、T8 不阻塞 Windows。

## 3. 初版已经有的部分

`pickpick-windows-src` 的 README 写明：这是方案 P2，加上可单测的纯规则，没有窗口，不能分析照片。

| 模块 | 现状 |
| --- | --- |
| `pickpick-core` 选片事务 | `apply` / `undo` / `toggle_like` / 模板弹窗取消不写历史 / 自动保留提示。测试用山野之行 6 月 18 日的 `4138`–`4141`。缺 `clearDeleteMark`、`reconcile`、预览定位与只看喜欢 |
| 直方图计算 | 长边 512、256 箱、`(prev + 2*center + next) / 4`、98.5% 分位。画布锚点不在这段计算里 |
| 身份 | SHA-256，长度前缀是 `u64` 小端。Mac `stableIdentity` 是大端。方案不共享会话库，这个差异可以保留，并写进帮助里的一句说明 |
| 分组校验 | 只查日期重复、空组 ID、相似组少于 2、正常组为空、成员重复或不在当日列表。`groupingValidator.swift` 的请求一致性、覆盖恰好一次、指纹、未知日期禁止相似组、示例预置顺序都没有 |
| 配对 | 只处理文件名。扩展名和主文件名按 ASCII 小写折叠。没有目录枚举、隐藏文件、重解析点、文件 ID |
| 输入 | 逻辑键映射。Ctrl 对应 Command，Delete 与 Backspace 同一标记动作。决策键不连发。没有按下/松开时的路由上下文核对，没有 48 DIP 触控板相位 |
| 布局 | 只有正常组列数、正常组高度、三图右列宽。日期栏 232/185、封面、相似组最小列宽、间距、单卡 520、稀疏填充、拼图高度都没有 |
| 配置与错误码 | `coreDefault` 为特征 8、比较 6、`hybrid`。错误码 1–6 与「致命码 3 但没有输入变化则改成 6」有函数。不读进程环境 |
| 预算与回收站 | 常数和 `FOF_ALLOWUNDO \| FOF_NOCONFIRMATION \| FOF_SILENT`、硬链接预检。没有 `IFileOperation` |
| `native/bridge/c_api.*` | 空桩。`pickpick_analyze_start` 返回空句柄，`wait` 返回错误码 6 |

本机当前 shell 里没有 `rustc` / `cargo`，初版自带的 `cargo test` 没有在这台机器上重跑。

## 4. 本机工具链

| 项 | 现状 |
| --- | --- |
| Visual Studio | 2022 Build Tools，MSVC 14.44，`cl.exe` 在 `C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Tools\MSVC\14.44.35207\bin\Hostx64\x64\cl.exe`。当前 bash 的 PATH 里没有 `cl` |
| CMake | 4.4.4 |
| CUDA | Toolkit 13.5，`nvcc` 可用。方案 1.2 写的是 12.x。内核仍按 `sm_61;sm_75;sm_86;sm_89` 加 `compute_75` PTX，运行库使用这份 13.5 的 `/MD` `cudart`，不另装 12.x |
| MinGW g++ | WinLibs UCRT 存在。产品链接不用它，避免和 MSVC `/MD` 混用两套 CRT |
| Rust | 未安装 |
| NVIDIA 驱动与 `nvcuda` | 工具包已在。运行期探测仍按方案 8.1，不把「装了 Toolkit」写成「用户机器必须有 Toolkit」 |

## 5. 实施顺序

每段结束都要能单独验收。`similarityCore` 的判定、阈值、HNSW 参数保持不动。Windows 差异只加在外层 CMake 的 `if(MSVC)` 和 `native/bridge`。

### W0 把初版放上 `win`

已完成：纯规则在 `windows/`，空桩在 `native/bridge/`，`windows/target/` 不入库。构建说明写明两处已接受的差异：配对键按 ASCII 小写折叠；照片 ID 长度前缀是小端。下一步从 W1 开始。

### W1 工具链

已完成。Rust 1.101.0，`x86_64-pc-windows-msvc`。`windows/` 下 `cargo test` 为 25 项通过。OpenCV 4.14.0 安装在 `C:/Users/wilbur/Documents/third_party/opencv-4.14.0-msvc`，静态库，`/MD`，没有替换 `3rdPart/opencv`。

### W2 编过核心（方案 P0）

已完成。`native/CMakeLists.txt` 编过 `similarityCore` 和 `clusteringCheck`，检查程序输出「全部通过」。MSVC 使用 `/W4` 与 `/utf-8`，Apple 仍是 `-Wall -Wextra`。Debug 给核心私有 `NDEBUG`。`clusteringCheck.exe` 依赖动态 CRT。`candidatePlanner.cpp` 的位数统计改为 `std::popcount`，因为 MSVC 没有 `__builtin_popcountll`，计数值相同。下一步从 W3 开始。

### W3 真实 C ABI 与 JPG 分析（方案 P1）

已完成。`native/bridge` 在后台线程调用 `analyze`，匹配器为空，走 CPU。配置是特征 8 线程、比较 6 线程、`hybrid`，非法 `PICKPICK_CANDIDATE` 返回错误码 2。JPG 用 libjpeg-turbo 解成 RGB 并校正 EXIF 方向。`rawPreview` 读取 RW2 `0x002E` 和 CR2 的 JPEG 区间，不把 RAW 交给 OpenCV `imgcodecs`。`rawDecode` 仍返回来源不存在。`abiCheck` 输出「全部通过」：合格 JPG 的分组和指纹与直接调用 `analyze` 一致，短边和坏文件记入失败原因并返回错误码 5，取消返回 1。下一步从 W4 开始。

### W4 补齐纯 Rust 契约

这些缺项不依赖 GPU，放在界面之前：

1. 按 `models/*.swift` 补照片、源文件、拍摄时间、分组快照、废纸篓 DTO。
2. `reviewEngine.clearDeleteMark`，以及清单勾选批量取消。撤回规则不变：喜欢修订号变过则不把喜欢打回去。
3. `reconcile`、预览顺序、只看喜欢时的定位校正。
4. 把 `groupingValidator.swift` 的请求校验和快照校验补全。失败只返回错误，不替换旧快照。
5. 会话标识：`importId`、`requestId`、`libraryId`、`revision`、`dialogId`。路由枚举与 `appRoute.swift` 对齐，含废纸篓四个阶段。
6. 布局数字补全到 `libraryView` / `normalCardLayout` / `groupCardView` 的当前值。
7. 输入补上「按下时记录路由、弹窗、图库、组、队首，松开时上下文相同才提交一次」。触控板相位机可以后置，键盘与按钮必须先可用。

### W5 扫描、时间、假回收站（方案 P3）

1. `IFileOpenDialog` 单选文件夹；`FindFirstFileEx` 只扫顶层；跳过 `.`、`..`、重解析点、隐藏、系统、点开头文件。
2. 目录用 `GetFinalPathNameByHandle` 的卷 GUID 路径加目录文件 ID。文件身份是卷序列号加 128 位文件 ID。读内容走已打开句柄。
3. exiv2 实现 7 级时间。RAW 不借用预览 JPEG 的时间。`dayKey` 用拍摄地墙上的日期。
4. 回收站这一段只做预检和结果模型，移动函数先接到可替换的假实现。`NumberOfLinks > 1` 整批不动。

### W6 界面（方案 P4）

页面按 Mac 的 7 类视图，不合并导航。窗口初始 1360×860 DIP，最小 960×640。颜色用方案第 5.5 节的 sRGB 令牌，不跟系统深色主题。字体 `Segoe UI Variable Text` 与 `Microsoft YaHei UI`。

主画布：原图请求键不含窗口大小和缩放；换照片立刻清纹理；适应为 1 倍，步长 0.5，上限 5。直方图小框锚在画布显示区域左上角，边距 12 DIP。指定 JPG 失败不改显 RAW。

这一段用 W3 的 CPU 分析即可试用。示例图库三套走预置分组，不跑真实分析和真实回收站。

### W7 CUDA 近邻（方案 P5）

只实现 `neighborMatcher::searchPair`：双向平方 L2，前 8 名加第 9 名边界。`pairEvaluator` 的 CPU 复核保留。同一批描述子上，CPU 与 CUDA 的 `verdict`、组 ID、成员、最低分必须一致，否则安装包默认 `PICKPICK_MATCHER=cpu`。

### W8 RAW 显影（方案 P6）

LibRaw 只拆包和提供相机矩阵。显影公式固定为方案 8.3 的 `pickpick-raw-cuda-v1`（减黑、白平衡、PPG、`rgb_cam`、sRGB 伽马、8 位）。CPU 参考实现与 CUDA 逐步对应，不调用 `dcraw_process` 当 CPU 路径。主图禁止内嵌 JPEG。GPU 与 CPU 的有效像素最大绝对误差不超过 1 个 8 位灰度级，否则 RAW GPU 不默认开启。

### W9 真回收站与安装包（方案 P7）

`IFileOperation::DeleteItem` 必须带 `FOF_ALLOWUNDO`。在专用副本上移动两个配对文件进回收站再放回，其他文件哈希不变。放回沿用 `trashRestoreBuilder` 的删除前属性。安装包包含 `pickpick.exe`、VC++ 运行库 DLL、延迟加载的 `cudart`、三套示例。不包含 CUDA Toolkit，不包含 Mac 版 OpenCV，不使用静态 CRT。

## 6. 并行边界

W4 与 W2 可以并行：一边补状态机，一边编核心。W6 依赖 W4 的事务契约和 W3 的 JPG 解码。W7、W8 依赖 W2，不依赖界面完成。W9 依赖 W5 的预检模型和 W6 的清单界面。

UI 不自行解释快捷键，只调用 W4 的输入映射和选片事务。

## 7. 2026-12-28 已落到 win、尚未推送

W4 到 W9 已在 `win`。`pickpick.exe` 会加载同目录的 `pickpick_bridge.dll`。打开某个相册文件夹并选择挑选后，会跑相似度分析。`D:\LUMIX_Backup` 本身是相册的上层目录，要选里面的具体相册。

`D:\LUMIX_Backup\260717changsha` 只读跑过：92 张配对照片，92 条 EXIF 日期，匹配器为 CUDA RTX 4060 Ti，错误码 0，用时 19 秒，4 个日期，12 个相似组，失败 0。文件没有移动。

CUDA 13.5 的 nvcc 不能编 `sm_61`，近邻内核是 `sm_75`、`sm_86`、`sm_89` 和 `compute_75` PTX。触控板相位机仍未做。
