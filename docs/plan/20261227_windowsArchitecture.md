<!--
version: 1.0
author: wilbur
decription: pickpick Windows 移植方案 1.2
-->

# pickpick Windows 移植方案

版本：1.2（第二轮审核通过后，只改正指纹归属和直方图尺度两处措辞）
对照基线：`Cong-Wan/pickpick` `master`，产品版本 2.3，算法版本 `kAlgorithmVersion = 2.0.0`，特征版本 `rootsift-pyramid-v1`，仓库内 OpenCV 4.14.0（仅 macOS arm64 静态库）。

本文只规定 Windows 版怎么做。不改 Mac 工程的产品行为，也不把算法改写成 Rust。方案以当前 `master` 源码为准；`docs/plan/20261222_appFramework.md` 与 `docs/plan/20261223_photoSelection/similarityMetal.md` 里已过时的预算、卡片布局和“线程数为 2”不要再当实施依据。

---

## 0. 已锁定的决策

| 项 | 决定 | 不采用 |
| --- | --- | --- |
| 应用语言 | Rust，Windows x64 | C# / WinUI、Electron、把 Swift 用某种方式搬过来 |
| 界面实现 | `winit` + `wgpu` 自绘保留式界面，DIP 布局，图像是 GPU 纹理 | Tauri / WebView、egui、Slint、Qt |
| 选片状态机 | 按现有 Swift 模型用纯 Rust 重写，语义逐条对齐 | 把状态机留在 C++，或“大致像就可以” |
| 相似度算法 | 继续用现有 `similarityCore` C++20，CMake 编进进程 | 用 Rust 重写 SIFT、聚类、VLAD、HNSW |
| 算法 GPU | 仅替换现有 Metal 近邻后端：实现 `neighborMatcher` 的 CUDA 版本。判定、复核、指纹公式仍在现有 C++ | 把 SIFT、RANSAC、VLAD、完全链接搬上 CUDA |
| RAW | LibRaw 只负责拆包与相机元数据；有合格 NVIDIA GPU 时，显示用的完整显影和分析用的 `rawDecode` 都在 CUDA 上做。没有 GPU 时走同一套公式的 CPU 参考实现 | 用内嵌 JPEG、WIC 缩略图或“草稿显影”冒充 RAW 原图 |
| GPU 范围 | 只做 NVIDIA，计算能力 6.1 及以上（GTX 10 系及更新）。检测失败、驱动过旧、显存不够或内核失败时，该子系统回退 CPU，应用仍可打开 | AMD、Intel、DirectML、通用 wgpu 计算着色器充当算法后端 |
| 系统废纸篓 | `IFileOperation` 移入 Windows 回收站，标志必须含 `FOF_ALLOWUNDO`，可放回原处 | `DeleteFile` 永久删除，或自己做一个假废纸篓目录 |
| 运行库 | C++、OpenCV、Rust 都用动态 CRT（`/MD`，Rust 不启用 `crt-static`）。安装包自带 VC++ 运行库 DLL 和延迟加载的 `cudart` | `/MT` 与动态 `cudart.dll` 混用。两套 CRT 会在分配边界出错 |
| 最低系统 | Windows 10 21H2 x64 与 Windows 11 x64，每监视器 DPI V2 | 32 位、Windows on ARM（本期内没有 NVIDIA 适配价值） |

“界面和操作逻辑不变”的含义在本文里是：页面、文案、状态机、分组规则、标记语义、快捷键功能与当前 `master` 的 Swift 实现一致。`docs/plan/20261222_appFramework.md` 只在源码没有改口的地方作参考；预算、正常组卡片和线程数以源码为准，见第 2、5、10 节。允许且必须替换的只有操作系统没有的东西：⌘ 变为 Ctrl，废纸篓 API，文件夹对话框，触控板事件来源，字体从苹方/SF 变为 Segoe UI + 微软雅黑。不允许借 Windows 习惯改工作流，例如把“标记待删除”做成按键即删文件。

---

## 1. 目标与非目标

### 1.1 目标

做一款可安装的 `pickpick.exe`，给同一类摄影选片流程使用：

1. 选择或拖入一个文件夹，只扫顶层图片。
2. JPG 与 RAW 按主文件名配对成一张逻辑照片。
3. 本地读取拍摄时间，按拍摄日分析相似组。
4. 主画布显示所选来源的完整原图，不使用内嵌预览充当第一帧。
5. 正常组单张挑选，相似组左右对比，模板、自动保留、撤回与 Mac 版同一套规则。
6. 当日待删除清单确认后移入系统回收站，结果页可放回原处。
7. 进程启动时检测 NVIDIA GPU。可用则：算法的双向近邻搜索走 CUDA；RAW 原始数据显影走 CUDA。不可用则两条都走 CPU，并在分析诊断里写明原因。

### 1.2 非目标

- 不改相似度阈值、聚类、候选路由、指纹算法。
- 不追求与 Mac 上 Core Image RAW 逐像素相同。显影参数单独版本化，见第 8 节。
- 不把 Mac 的 Metal 着色器翻译成 wgpu。Metal 路径留在 Mac 工程。
- 不做云同步、账号、自动更新服务器。
- 不做目录递归扫描。Mac 版只扫顶层，Windows 版同样只扫顶层。
- 不在本期支持 CR3、NEF、ARW、DNG、RAF。格式表与现在的 README 相同：`.jpg` `.jpeg` `.png` `.cr2` `.rw2`。工程里扫描器还接受 `.webp` `.avif` `.heic` `.heif`，Windows 版必须同样接受，不能只做 README 表格里的五项。
- 不实现 `rescore` 的产品入口。Mac 桥接也明确首版不发布 `rescore`。
- 不共享 Mac 会话数据库。Windows 首版同样只保存在进程内存里，退出即结束会话。

---

## 2. Mac 实现里必须认清的事实

这些事实决定 Windows 方案的切分，避免把“整条算法都在 GPU 上”误当成现状。

### 2.1 进程分层

```text
SwiftUI / AppKit
  appStore、inputRouter、reviewEngine、folderScanner、metadataReader
  photoImageService、resourceCoordinator、trashFileService
        │  Objective-C++ 桥（similarityBridge.mm）
        ▼
similarityCore（C++20）
  analyze()：按日分区 → 预处理取图 → OpenCV SIFT → RootSIFT
           → VLAD / HNSW 候选 → 近邻匹配 → 几何复核 → 完全链接
        │  neighborMatcher 可空
        ▼
Metal 近邻后端（metalNeighborMatcher.mm）
  只做双向 RootSIFT 平方距离的前 8 名 + 第 9 名边界
  判定仍回到 C++ CPU，并有误差界复核
```

公开入口是 `pickpick::similarity::analyze(analysisRequest)`，见 `similarityCore/include/similarityCore/similarityAnalyzer.h`。可选 GPU 只通过 `analysisRequest.matcher`，类型是 `neighborMatcher`（`nearestNeighbor.h`）。匹配器为空时核心走 CPU 全量路径，指纹规则不变。

特征提取是 CPU：`featureExtractor.cpp` 里 `cv::SIFT::create` 之后做 L1 归一、开方、稳定排序，得到 128 维 float RootSIFT。质量指标、结构比较、RANSAC、完全链接、组装都不在 GPU 上。

检索里唯一的 Apple 专用计算是 `vladIndex.cpp` 的 `exactNeighbors`：`__APPLE__` 时用 Accelerate `cblas_sgemm`，`#else` 已是双精度点积。`vladIndex.cpp` 和 `candidatePlanner.cpp` 的 `Accelerate.h` 都已经包在 `#if defined(__APPLE__)` 里，后者没有 `cblas_` 调用。`CMakeLists.txt` 链接 Accelerate、编译 `.mm` 工具也都在 `if(APPLE)` 内。Windows 配置不要再为这三处打补丁，也不要删掉这些条件编译。

`parallelFor.h` 在线程构造失败时会停止派发并 `join` 已启动线程。旧对接文档里的 `std::terminate` 描述已过时。

产品实际送给核心的配置不是 `analysisConfig` 结构体的默认值。结构体默认是 `featureThreads = 0`、`pairThreads = 0`、`retrieval.mode = full`，`resolveThreads(0)` 才会变成 `hardware_concurrency - 2`。Mac 应用桥接不是这样调的：`similarityBridge.mm` 的 `coreDefault` 把 `featureThreads` 设为 8、`pairThreads` 设为 6，检索模式设为 `hybrid`，只有环境变量 `PICKPICK_CANDIDATE` 显式写成 `full`、`timeLayout` 或 `hybrid` 时才改模式，非法值直接失败。`full` 与 `hybrid` 的候选集合不同。`configFingerprint` 混入的是配置里的线程数（`mixExecution`），不是运行后的核数；`retrieval.mode` 进入 `retrievalFingerprint`，不进入 `configFingerprint`。Windows 的正式请求必须与这份 `coreDefault` 相同，否则分组和这两条指纹都会和 Mac 应用分叉。旧 Metal 方案里“特征和比较各 2 线程”不要拿回来。

README 第 20 行和第 187 行写“特征匹配与几何复核使用 Metal”。这与源码不符。GPU 上唯一的计算内核是 `metalNeighborMatcher.mm` 的双向近邻（`neighborTop9`）。RANSAC、结构比较、完全链接在 C++。Windows 不要按 README 把几何复核搬上 CUDA。

### 2.2 图像两条管道不能混

| 用途 | Mac 行为 | Windows 必须对齐的语义 |
| --- | --- | --- |
| 主画布 JPG | ImageIO 主图全尺寸解码，不用缩略图 | 独立 JPG 文件的完整主图 |
| 主画布 RAW | `CIRAWFilter`，`scaleFactor = 1`，关闭草稿，方向只校正一次，输出方向校正后的原生分辨率 | 对 RAW 原始采样显影，禁止内嵌 JPEG |
| 导航小图 | 独立于主图的降采样，永不进入主画布 | 同样隔离 |
| 分析 `jpeg` | 普通图，长边至少 `minSourceLongEdge`（1600），再缩到 `detailLongEdge`（1280） | 同一门槛与同一尺寸公式 |
| 分析 `rawPreview` | 从 RW2 `0x002E` 或 CR2 标明的独立 JPEG 区间读取，确认不了就当该来源不可用 | 这是容器里的 JPEG，不是 RAW 显影。不叫“RAW GPU 解码” |
| 分析 `rawDecode` | 系统 RAW 全解码后再缩小。`imagePreprocessor` 对此来源不做 1600 长边限制 | 有 NVIDIA 时用第 8 节的 GPU 显影再缩小；无 GPU 用 CPU 参考实现 |

来源顺序保持默认：`jpeg` → `rawPreview` → `rawDecode`。配对且 JPG 长边够 1600 时，分析不会读 RAW。Lumix 样本的内嵌预览长边 1920，也不走全幅显影。所以 GPU RAW 主要影响主画布，以及 JPG 不够大且没有合格内嵌预览的照片。分组是否和 Mac 一致，首先取决于 JPG 与内嵌 JPEG 的解码，而不是 RAW 显影像不像 Core Image。

像素契约不变：分析侧交付 `pixelFormat::rgbx8`，sRGB，方向已校正，首行是视觉顶部，长边等于 `min(源长边, maxLongEdge)`，禁止放大，允许 1 像素取整误差。透明图合成到黑色背景。

### 2.3 操作逻辑的权威来源

以这些文件为准，Windows 重写时按行为移植，不按“看起来像”：

- 路由与会话：`pickpickApp/app/appRoute.swift`、`appStore.swift`、`librarySession.swift`
- 输入：`inputRouter.swift`，手势阈值 48 pt，斜向不累计，缓冲页纵向占优立即返回
- 选片事务：`review/reviewEngine.swift`，规则摘要在框架方案第 6 节
- 扫描配对：`services/folderScanner.swift`
- 时间优先级：`services/metadataReader.swift` 与框架方案 4.2 节的 7 级表
- 分组校验：`services/groupingValidator.swift` 与对接文档第 8 节
- 删除：`trashFileService.swift`、`trashSelectionBuilder.swift`、`docs/plan/20261223_photoSelection/trashConfirmation.md`
- 视觉：`views/designSystem.swift` 与框架方案 5.1 节
- 直方图：`views/rgbHistogramView.swift`。采样长边 512，256 箱。平滑是 `(previous + 2 * center + next) / 4`，端点用截断后的邻居。三个通道里大于 0 的箱放在一起排序，取 98.5% 分位（`index = (count - 1) * 0.985`）。非空时尺度为 `max(1, 分位值)`，空数据尺度为 1。各箱再除以该尺度并夹到 `[0, 1]`。画布上 `rgbHistogramBoxSize` 为 138×84，锚在变换后图像的左上角。不要写成“按最大值归一化”。

示例图库三套（山野之行 19、东京街头 11、海岸漫游 11）及帧变换必须原样打包进 Windows 资源。示例不跑真实分析和真实回收站。

---

## 3. 总体架构

```text
pickpick.exe
├─ Rust 界面线程（winit + wgpu）
│    只做布局、输入、纹理绘制、文案
├─ Rust 会话核心（无 UI、无 CUDA）
│    路由、扫描编排、元数据编排、reviewEngine、清单校验、回收站编排
├─ Rust 资源调度
│    与 Mac resourceCoordinator 同一组上限
└─ C ABI 边界（新增，不改 similarityCore 的判定代码）
     ├─ similarityCore 静态库
     ├─ imageSource 的 Windows 实现
     │    JPG/PNG/WebP/AVIF/HEIC 解码
     │    RAW 容器解析（LibRaw）
     │    rawPreview = 内嵌 JPEG
     │    rawDecode / 显示显影 = CUDA 或 CPU 参考
     └─ cudaNeighborMatcher
          实现 neighborMatcher::searchPair
```

Rust 不链接 OpenCV，不包含 SIFT。C++ 不创建窗口，不调用 WinRT 对话框。回收站、文件对话框、拖放、DPI 留在 Rust（`windows` crate）。

分析调用是同步阻塞的，和现在的 `analyze` 一样。Rust 把它放进单独的分析线程。进度回调只拷贝计数，禁止在回调里等 UI 线程。取消用 `cancelToken`，从 UI 线程置位。

```mermaid
flowchart LR
  ui[Rust 界面] --> store[会话核心]
  store --> scan[扫描与配对]
  store --> meta[EXIF 时间]
  store --> review[选片状态机]
  store --> trash[回收站编排]
  store --> ffi[C ABI]
  ffi --> core[similarityCore C++]
  ffi --> img[Windows imageSource]
  core --> matcher{neighborMatcher}
  matcher -->|有 NVIDIA| cuda[CUDA 近邻]
  matcher -->|无或失败| cpu[CPU BFMatcher]
  img --> raw{RAW 显影}
  raw -->|有 NVIDIA| rawGpu[CUDA 显影]
  raw -->|无或失败| rawCpu[CPU 同公式显影]
```

---

## 4. 仓库与构建

新目录与 Mac 工程并列，不把 `.rs` 塞进 `pickpick.xcodeproj`。建议仓库结构：

```text
windows/
  Cargo.toml                  workspace
  crates/pickpick-core        纯模型、状态机、校验、无平台 API
  crates/pickpick-platform    扫描句柄、回收站、对话框、拖放
  crates/pickpick-ui          winit/wgpu 页面
  crates/pickpick-ffi         对 C ABI 的安全封装
  app/                        二进制入口
native/
  CMakeLists.txt
  bridge/c_api.h              稳定 C ABI
  bridge/c_api.cpp            异常转错误码、进度、取消
  bridge/win_image_source.cpp
  bridge/cuda_neighbor_matcher.cu
  bridge/raw_develop.h
  bridge/raw_develop_cuda.cu
  bridge/raw_develop_cpu.cpp  与 CUDA 同一公式
  third_party/                仅 Windows：OpenCV、LibRaw、libjpeg-turbo、exiv2、libheif、libavif、libpng、libwebp
similarityCore/               现有目录，逻辑保持
```

- Rust：稳定版工具链，`x86_64-pc-windows-msvc`，使用该目标默认的动态 CRT。不要开 `+crt-static`，不要给 C++ 传 `/MT`。
- C++：CMake + Ninja + MSVC，C++20，运行库 `/MD`（Debug 为 `/MDd`）。`similarityCore` 用 `add_subdirectory`。
- 只在 Debug 配置给 `similarityCore` 这个目标私有定义 `NDEBUG`，与 Mac 桥接 `pickpickApp/bridge/CMakeLists.txt` 相同。原因是 `photoFeatures::memoryBytes` 会对空的弱纹理描述子调用 `cv::Mat::elemSize()`，OpenCV Debug 头会断言。桥接、应用和检查程序自己保持各自的 Debug 配置。核心若以后对空描述子做了显式处理，再去掉这个定义并复测。
- 警告选项不要把现有的 `-Wall -Wextra` 原样加到 Windows 目标上。MSVC 会把 `-Wall` 当成 `/Wall`，并不认识 `-Wextra`。Windows 目标使用 `/W4`，关闭已知无害且会淹没输出的单项后再谈加严。Apple 目标保持原选项。
- CUDA：用户机器只需要显卡驱动。安装包自带与 `/MD` 匹配的 `cudart` DLL，延迟加载。开发机需要 CUDA Toolkit 12.x。内核编译 `sm_61;sm_75;sm_86;sm_89`，并带 `compute_75` PTX 给更新架构。
- 不把 Mac 的 `3rdPart/opencv` 静态库拿来链接。那是 arm64 Mach-O。Windows 另编 OpenCV **4.14.0**，同样 `/MD`，组件与现有 `similarityCore/CMakeLists.txt` 一致：`core imgproc imgcodecs features2d calib3d`。不要额外要求 `flann`，源码没有 `cv::flann` 调用。打开主库自带的 SIFT。SIFT 创建参数必须原样传入：特征数 0、`siftOctaveLayers`、对比度阈值、边缘阈值、sigma 全部来自现有 `featureConfig`，应用层不准再包一层别的检测器。

`similarityCore` 源文件允许的差异只有：不为 Windows 修改判定代码。预处理和 Apple 专用编译已经在 `master` 完成，不要再改 `candidatePlanner.cpp`、`vladIndex.cpp` 的头文件条件，也不要改 `CMakeLists.txt` 里已有的 `if(APPLE)`。Windows 构建只在外层 `native/CMakeLists.txt` 增加：

1. `add_subdirectory(similarityCore)`，并加上面的 Debug `NDEBUG` 与 MSVC 警告选项（用目录作用域或生成器表达式，避免改坏 Apple 的 `-Wall` 行；若必须改核心 CMake，只追加 `if(MSVC)` 分支，不动 Apple 分支）。
2. 不编译 `similarityEval` 的 `.mm` 工具。Windows 另写一个小的 C++ 检查程序调用同一个 `analyze`。
3. 不改 `decisionPolicy`、`completeLinkage`、`groupAssembler`、`pairEvaluator` 的判定与误差界。CUDA 匹配器只作为新的 `neighborMatcher` 实现，放在 `native/bridge`，核心通过现成接口调用。

正式 `analyze` 的配置与 Mac `makeConfig` 的 `coreDefault` 对齐，而不是结构体默认值：

- `execution.featureThreads = 8`
- `execution.pairThreads = 6`
- `retrieval.mode = hybrid`
- 读取 `PICKPICK_CANDIDATE`，只接受 `full`、`timeLayout`、`hybrid`，缺省 `hybrid`，其他字符串按错误码 2 拒绝，不进入核心
- 其余阈值、`indexExactPhotos`、`memoryBudgetBytes = 1536 MiB` 保持核心默认，Swift 侧不复制一份阈值表

OpenCV 的 `imgcodecs` 不作为 RAW 显影器。它可以偶尔读到预览，这正是要禁止的路径。RAW 文件只交给 LibRaw。

---

## 5. Rust 应用层

### 5.1 模块与 Mac 文件的对应

| Rust | 移植自 | 职责 |
| --- | --- | --- |
| `pickpick-core::ids` | 框架方案 3.1 | 图库 ID、照片 ID、正常组 ID。SHA-256，长度前缀，不用哈希表的随机散列 |
| `pickpick-core::models` | `models/*.swift` | `photoAsset`、`sourceFile`、`captureTime`、分组、选片、废纸篓 DTO |
| `pickpick-core::review` | `reviewEngine.swift` | 无 I/O 的事务、模板、自动保留、撤回 |
| `pickpick-core::route` | `appRoute.swift`、`appStore` 的路由部分 | 第 3.2 节那张状态图，含候选 `importId`、请求 `requestId`、弹窗 `dialogId` |
| `pickpick-core::validate` | `groupingValidator.swift` | 发布前校验，失败不替换旧快照 |
| `pickpick-core::histogram` | `rgbHistogramView.swift` | 同样的采样、箱、平滑、归一化 |
| `pickpick-platform::scan` | `folderScanner.swift`、`verifiedFile.swift` | 顶层枚举、配对、句柄复核 |
| `pickpick-platform::time` | `metadataReader.swift` | 7 级时间 |
| `pickpick-platform::trash` | `trashFileService.swift` | 回收站 |
| `pickpick-platform::budget` | `resourceCoordinator.swift` | 第 10 节额度 |
| `pickpick-ffi` | `similarityBridge.mm` | 错误码 1–6、进度、输入变化 |
| `pickpick-ui` | `views/*.swift` | 像素布局与画布 |

`pickpick-core` 必须能在无 GPU、无窗口的 `cargo test` 里跑完选片事务。测试用例直接来自框架方案 E05–E08 的数字例子（山野之行 6 月 18 日四张组、三张组、喜欢修订号）。这些测试不依赖 Windows。

### 5.2 会话语义

照搬，不简化：

- 喜欢、删除标记、保留、模板、旋转、组内撤回只活在当前进程会话。
- 新图库被接受，或进程退出，旧会话结束。同一路径再次导入也是新会话、新 `revision`。
- 返回首页、切换预览/挑选、切换日期、关窗再开（进程还在）都保留会话。
- 关窗时取消候选、分析、弹窗和忙碌态。重开规则按框架方案 3.2 节第 6 点：候选中的回到来源页；分析中回到恢复模式；组还在则按是否还有待选进入挑选或缓冲页。
- 后台结果必须核对 `importId` / `requestId` / `libraryId` / `revision`。旧回调不能关新弹窗、不能覆盖新画布。
- 分析失败保留旧快照。输入变化才提示重新导入。取消分析回到首页并弹出当前会话的模式选择，不自动改跑别的分组器。

真实图库默认走 `similarity`。三套示例走预置分组。保留一个仅供检查程序使用的按日分组器，正式界面不提供“关闭分析”的产品开关，以免和 Mac 面向用户的默认路径分叉。

### 5.3 选片状态机

正常组：

| 操作 | 结果 |
| --- | --- |
| 标记待删除 | 队首 `deleted`，清掉当时的喜欢，出队 |
| 保留 | 队首 `kept`，原有喜欢保留，出队 |
| 喜欢并保留 | 队首 `kept` 且 `liked`，出队 |

相似组，`a` 为左、`b` 为右：

| 操作 | 结果 |
| --- | --- |
| 保留左侧 | `b` 删除并出队，`a` 留在队首 |
| 保留右侧 | `a` 删除并出队，`b` 成为队首 |
| 两张都保留 | 待选多于两张时先弹模板，选 `a` 或 `b`；最后两张不弹。两张都 `kept` 并出队 |
| 两张都标记待删除 | 两张都 `deleted`，清喜欢，出队 |

出队后若只剩一张：同一事务里把它记为 `autoKept`，标 `kept`，并覆盖模板。只有这一步处理了三张且存在 `autoKept` 时，缓冲页才显示“已自动保留最后一张”。最后两张留一侧只处理两张，不显示这句话。

撤回只弹出本组最后一步，恢复选择、队列位置和模板。`likeRevision` 只在预览里显式改喜欢时增加。撤回时若修订号已经变过，不把喜欢状态打回去。这是 E08 的两条路径，必须有测试。

待选变成 0 进入缓冲页。缓冲页：有历史才能 ⌘Z / Ctrl+Z；点击空白、Esc、普通键返回分组；组合键不返回、也不打开文件夹。这是对“Esc 总是返回”的有意例外，Mac 文档写明了，Windows 照做。

单侧删除按钮等于保留另一侧。删除标记在确认回收站之前不碰磁盘。

### 5.4 输入

功能对齐 README 的表。修饰键替换：

| 功能 | Mac | Windows |
| --- | --- | --- |
| 打开文件夹 | ⌘O | Ctrl+O |
| 撤回 | ⌘Z | Ctrl+Z |
| 帮助 | ? | ?（同样在缓冲页当作普通键，即返回分组） |
| 相似组都不保留 | ⌫ | Backspace。另外接受 Delete，因为 Windows 键盘上的 Delete 不是 Mac 的 ⌫，但用户会按它。这是唯一多出来的按键，两个键都映射到同一动作，仍然只做标记 |
| 其余 | ← → 空格 A D + − R Esc | 相同，不要求 Command |

重复键：只允许预览连续翻页和连续缩放。决策键长按不连发。按下时记下路由、弹窗、图库、组、队首照片；松开时上下文必须还是同一套，才提交一次。双击按钮只算第一下。

触控板：若是精确式触摸板，水平位移换成 DIP，阈值仍是 48，规则与 Mac 相同（水平分量必须严格大于垂直分量，反向清零，230 ms 无相位时切分手势）。没有触摸板事件就只用键盘、按钮和鼠标，不发明鼠标手势代替滑动。双指双击在 Windows 上不可靠，不作为必达项；空格和画布双击必须可用。

拖拽只接受一个文件夹。文件、多个项目、空目录、打不开的目录，各自有与 Mac 相同含义的提示。扫描可取消。

文本输入、Tab、输入法组字交给系统。界面几乎没有文本框，只有对话框按钮。

### 5.5 界面

窗口内容区初始 1360×860 DIP，最小 960×640。宽度 ≤960 与高度 ≤780 的紧凑规则分开生效。颜色用 sRGB，禁止跟着 Windows 深色主题变：

| 令牌 | 色值 |
| --- | --- |
| 背景 | `#F5F6F8` |
| 表面 | `#FFFFFF` |
| 分隔 | `#E0E3E9` |
| 主文字 | `#1B1F27` |
| 次文字 | `#636C7B` |
| 强调 | `#1769ED` |
| 选中底 | `#E9F1FF` |
| 画布底 | `#E9EAEC` |
| 保留 | `#168058` |
| 删除 | `#D73D3D` |
| 喜欢 | `#E23867` |

字体：英文和数字 `Segoe UI Variable Text`，中文 `Microsoft YaHei UI`。不用 SF Symbols，图标用自绘的 1.5 DIP 线框，语义与 Mac 相同（文件夹、心、旋转、废纸篓）。不从苹果系统里导出 SF Symbols。

页面清单与 Mac 一一对应，不合并、不增加主导航：

1. 首页：标识、恢复当前图库、快捷键、虚线拖放区、选择文件夹、三张示例卡、只读说明。
2. 打开方式弹窗：图库名、逻辑张数、警告、预览 / 挑选、复核进度。
3. 分析页：阶段、实际计数、取消。失败后有原因、重试、返回；输入变化时多一个重新导入。
4. 预览：大图、胶卷、只看喜欢、源切换、旋转缩放、喜欢。
5. 日期分组：左侧日期、右侧正常组横条与相似组网格、当日保留/喜欢/待删除、右上角进入当日待删除清单。
6. 正常组单图、相似组双图、模板弹窗、完成缓冲页、快捷键弹窗。
7. 待删除清单、确认、执行进度、结果与放回原处。

文案用 Mac 界面里的中文，不重写语气。包括“标记待删除”与“移入废纸篓”的区分、“尚未进行相似度分析”只出现在按日检查路径、示例图库标明预置分组、未知日期的固定句子。待删除清单的规则照 `trashConfirmation.md`：只列当日已标记的，初始不勾选，喜欢且待删除的禁选，确认按钮写明照片数和文件数，示例图库禁用真实移动。

布局数字以当前视图源码为准，不用框架方案 5.1 节里已经过时的“正常组占宽 48%、最多三张等宽”：

- 日期栏宽 232，紧凑 185。封面 46 与 36。日期内容最大宽 1140。相似组网格最小列宽 312，紧凑 255，间距 18 与 12。只有一张相似组卡片时最大宽 520。
- 正常组是整栏宽的横条，不是半宽拼图。列数 `min(max(round(cardWidth / 120), 1), 8)`，再不超过成员数，按成员等距抽样。高度为窗口高度的 15%，夹在 106 到 150。单元格宽按整栏扣除间距后均分，并做像素对齐。稀疏填充规则沿用 `normalCardUsesSparseFill`。
- 相似组拼图高度为 `min(max(150, 窗口高度 * 0.21), 208)`。两张及以下等宽。三张是左图占满高度，右侧两张上下堆叠：右列宽 `(width - 2) / 3`，左列占剩余，间距 2。这仍是大约 2∶1，不要改成三张等宽。

主画布：

- 原图请求键不含窗口大小和缩放。缩放只改绘制。
- 换照片、换源、文件失效、移入回收站时立刻清掉纹理，禁止用上一张或缩略图顶替。
- 适应为 1 倍，步长 0.5，上限 5。旋转 90° 后按新宽高重新适应并清掉平移。
- 只允许溢出的轴平移。双图共用缩放、平移、旋转指令，但每侧按自己的图像限制边界。
- 放大后的图在画布矩形内裁剪，不准画到工具栏上。
- 直方图小框跟着图像变换后的左上角，不跟窗口左上角。
- 指定 JPG 失败就显示 JPG 失败，不自动改显 RAW。指定 RAW 显影失败就显示“无法显影此 RAW 原图”，不自动改用内嵌 JPEG 或配对 JPG。

分析进度的计数沿用核心字段：日期、已提取特征的张数、照片对总数、实际比较对数。候选路由跳过的对不算进“已比较”。UI 不自己用 `n(n-1)/2` 冒充已比较数。

---

## 6. 文件、身份、时间

### 6.1 扫描

- 对话框：`IFileOpenDialog`，只要文件夹，单选。
- 枚举：`FindFirstFileEx`，不要递归。跳过 `.` `..`、重解析点（符号链接、junction）、隐藏属性、系统属性、以及名字以 `.` 开头的文件。这样对齐 Mac 的 `skipsHiddenFiles` 加“不跟随链接”。
- 根目录先 `CreateFile` 打开目录，取最终路径（`GetFinalPathNameByHandle`，卷 GUID 路径）和目录文件 ID。扫描结束和确认时再核对还是同一个目录。
- 每个文件：`FILE_FLAG_OPEN_REPARSE_POINT` 打开，确认不是重解析点，再读 `FILE_ID_INFO`、大小、`LastWriteTime`、`ChangeTime`。读内容用这个句柄的 `OVERLAPPED` 读取，不用重新拼路径，避免 TOCTOU 把文件换成管道。
- Windows 没有 inode。身份是卷序列号加 128 位文件 ID。`contentVersion` 仍是这些字段的确定性摘要。
- 扩展名比较用不变文化的大小写折叠。配对键也用大小写折叠后的主文件名。NTFS 默认不区分大小写，`IMG.JPG` 与 `img.RW2` 必须配成一张。显示名保留目录里的原始大小写。这是与 Mac 大小写敏感卷的有意差异，要写进帮助里的一句说明，不改变“同名 JPG+RAW 为一张”的规则。
- 同一折叠主文件名恰好一张 JPG/JPEG 和一张 RAW 才配对。某一侧多于一张，全部独立并警告。PNG、WebP、AVIF、HEIC 永远独立。
- 支持表：`jpg jpeg png webp avif heic heif cr2 rw2`。其他扩展名忽略。
- 长路径：内部统一 `\\?\` 或 NT 路径，对外显示去掉前缀的路径。

照片 ID：图库 ID 加排序后的相对路径集合，UTF-8 长度前缀后 SHA-256。相对路径以 `\` 规范成一种分隔符，再用不变文化小写后参与 ID，避免同一次枚举里大小写报告不同就变成两张照片。图库 ID 用卷 GUID 最终路径的小写 UTF-8，而不是盘符，避免同一目录因 `D:` 与另一挂载点变成两个库。用户看到的仍是文件夹显示名。

### 6.2 时间

优先级与 Mac 相同，RAW 不借内嵌 JPEG 的时间标签：

1. RAW 的 `DateTimeOriginal`
2. JPG 的 `DateTimeOriginal`
3. 其他普通图的 `DateTimeOriginal`
4. `DateTimeDigitized`，顺序仍是 RAW、JPG、其他
5. TIFF `DateTime`，同样顺序
6. 文件修改时间，配对时先 JPG 再 RAW
7. 没有则日期未知，进正常组，不参与相似度

用 exiv2 读主 IFD。RW2/CR2 要明确丢掉预览 JPEG 那条 IFD 的时间。子秒补到纳秒或截断到 9 位。偏移无效则记未知。`dayKey` 是拍摄地墙上的 `YYYY-MM-DD`，不要先转成 UTC 再取日期。日内排序与 `dayPartitioner.cpp` 一致：有偏移时用墙上秒减偏移，没有偏移就比墙上秒，然后纳秒，然后照片 ID。

文件修改时间从 `FILETIME`（UTC）转到导入那一刻的本地时区。导入时调用 `GetTimeZoneInformationForYear` 记下偏移，整批共用，不要每张照片重新读一次“现在”的时区。

HEIC 若有多帧，像素和时间都以主图为准，不对齐 Mac 的 `CGImageSourceGetPrimaryImageIndex` 时就当这次移植未完成。检查样本沿用框架方案里的双帧 HEIC 期望：主图长边 1440，时间取主图。

### 6.3 回收站

移入：

- 只处理清单里勾选的、且仍是 `deleted`、且不是“喜欢同时待删除”的文件。
- 预检：仍在本次根目录下、文件 ID 与大小与时间未变、不是重解析点、没有重复文件 ID、父目录仍是当时的父目录。`NumberOfLinks > 1` 视为硬链接歧义，整批不动，与 Mac 的 `st_nlink > 1` 相同。任一失败则整批不动，已标记状态保留。
- 执行：`IFileOperation::DeleteItem`。标志必须同时包含 `FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT`（确认框已经由应用自己显示过）。缺了 `FOF_ALLOWUNDO` 才会变成永久删除，那是禁止的。不要再加会把文件直接抹掉的标志。
- 配对两侧不是一个事务。第一个文件成功、第二个失败时停下来，结果页分别写明，不自动补删。
- 移入后通过回收站 `IShellFolder`（`CSIDL_BITBUCKET`）按原始路径匹配刚刚进去的项，记下回收站内的解析路径，供放回使用。匹配不到就记“待核实”，不要猜一个 `$R` 文件。
- 成功移入的文件从当前选片列表去掉，沿用 `trashConfirmation.md` 的成员映射：不重新跑分析，空组消失，相似组只剩一张时并入当日单图列表，未受影响的组保留历史。侧栏说明“沿用上次分组，已排除移入废纸篓的照片”。残留的单侧文件新 ID，界面写“配对仅剩一个文件，待核对”，并取消它的自动删除资格。

放回：

- 用记录的回收站项 `MoveItem` 回原始路径。
- 原路径已被占用则该文件失败，不覆盖。
- 放回后重新扫描，同样尽量沿用分组和审核状态。

示例图库、只读介质、操作中文件被替换，都是失败路径，不是静默成功。进程在移动过程中被杀死后，下次启动以磁盘为准，不自动续传。

---

## 7. C ABI 与错误

不把 `std::vector`、`std::function`、异常穿过 Rust。`native/bridge/c_api.h` 只用 POD、明确长度和调用方分配的缓冲。

建议的最小面：

- `pickpick_matcher_probe`：返回是否选中 CUDA、设备名、计算能力、失败原因。
- `pickpick_analyze_start`：拷贝照片清单与版本记录，创建 `imageSource` 和匹配器，返回句柄。
- `pickpick_analyze_cancel`：可从任意线程调用，幂等。
- `pickpick_analyze_poll`：取最新进度（有界，只留最大序号）。
- `pickpick_analyze_wait`：阻塞到结束，填写结果或错误。
- `pickpick_analyze_release`：释放句柄和核心结果里的大数组。结果拷进 Rust 之后，C++ 侧的 `pairs` 立即释放，不要进 UI。

错误码取值与 `similarityBridge.h` 的 1–6 相同，但归类以 `similarityBridge.mm` 为准，不要收成下面这种过窄的表：

| 码 | 何时使用 | UI |
| --- | --- | --- |
| 1 | 用户取消，或核心抛出 `analysisCancelled` 且没有更优先的致命码 | 不显示成失败，回首页模式弹窗 |
| 2 | `std::invalid_argument`，以及配置或清单在进入核心前就被判定不合法（含非法的 `PICKPICK_CANDIDATE`） | 原因 + 重试 |
| 3 | 已确认的输入变化，且 `inputChanges` 非空 | 带变化列表，隔离对应源或整库，提示重新导入 |
| 4 | `std::bad_alloc`，以及内存、句柄、显存额度不足 | 保留旧快照，提示资源 |
| 5 | `executeAnalysis` 里除 `invalid_argument` 与 `bad_alloc` 以外的 `std::exception`，以及结果转换时 `computeFailedCount > 0` | 拒绝新快照。文案用异常原文或“相似度计算失败” |
| 6 | 未知异常（`catch (...)`）、请求内容已释放、结果转换失败、其他未归类的 I/O。整批复核 `verifyBatch` 里的 `std::exception` 和未知异常也记 6，不记 5 | 拒绝新快照，可重试 |

裁定顺序与源码一致：先采用已记录的致命码；若致命码是 3 但 `inputChanges` 为空，改写成 6；否则用户取消为 1；否则用上面的 deferred 码。不要把 code 5 只理解成“照片对 computeFailed”。`computeFailed` 只是 code 5 的一种来源。

输入变化结构与对接文档相同：`scope = source` 时带照片 ID、相对名、扫描时的 `contentVersion`；`scope = root` 时隔离该 revision 全部源。即使请求已经取消，变化记录也要先登记再丢弃业务结果。

进入 `analyze` 之前和正常返回之后各做一次已知日全量复核。单次 `fetch` 前后只复核这一张的全部源（含没被选中的那一侧）和根目录。

发布条件沿用对接文档 8.2：日期、成员覆盖、组 ID、最低分、摘要、指纹。核心结果里有 `featureFingerprint`、`evidenceFingerprint`、`configFingerprint` 和 `retrievalFingerprint`。匹配器诊断（CUDA 还是 CPU、回退比例）不写入其中任何一条。算法版本串保持核心的 `2.0.0`，不要因为换了操作系统就改这个串。显影管道版本单独叫 `rawPipelineVersion`，只出现在图像诊断里。

峰值估算沿用 Mac `estimatePeak` 的阶段：特征、聚类的 `n×n` 表、组装配对副本、最终转换。超预算在进入 `analyze` 前拒绝，不静默减分辨率、不拆日。Windows 额外把 GPU 显存预估算进 RAW 全幅显影额度，见第 10 节。不要把 GPU 显存和那 1536 MiB 的 CPU 分析预算混成一个数字。

进度：回调里只复制 `days/photos/pairs/comparedPairs/skippedPairs` 这些计数。UI 限频大约每秒 10 到 20 次。取消或终态之后丢掉迟到进度。

---

## 8. NVIDIA：检测、近邻、RAW

### 8.1 检测

启动后后台做一次，不阻塞窗口出现：

1. `LoadLibrary` 系统目录里的 `nvcuda.dll`。不存在就是没有 NVIDIA 驱动。
2. `cuInit`、`cuDeviceGetCount`。
3. 选择第一块计算能力 ≥ 6.1 且可用显存满足下限的设备。多卡时选可用显存最大的那块，不使用 CUDA_VISIBLE_DEVICES 以外的隐式规则；若环境变量 `CUDA_VISIBLE_DEVICES` 已设置，则尊重它。
4. 记录设备名、计算能力、驱动版本、总显存。
5. 近邻与 RAW 各自再试一次最小内核。失败则只关闭失败的那条，另一条仍可用。

环境变量，供检查和回退，默认都是自动：

| 变量 | 取值 | 作用 |
| --- | --- | --- |
| `PICKPICK_MATCHER` | `auto` `cpu` `cuda` | 对应 Mac 的 `PICKPICK_MATCHER=cpu/metal`。`auto` 有 GPU 就用 CUDA |
| `PICKPICK_RAW` | `auto` `cpu` `cuda` | 显影路径。`auto` 有 GPU 就用 CUDA |

界面关于页或分析完成诊断里用一行字说明实际后端，例如“近邻：CUDA（NVIDIA GeForce RTX 4070），RAW 显影：CUDA”。不要把这行放进选片主按钮区。

显存下限：近邻几乎只吃描述子，几兆到几十兆，不单独设高门槛。RAW 全幅按第 8.3 节预估，预估超过当前可用显存的 70% 时，这一次显影回退 CPU 或排队等上一张释放，不把进程打到 TDR。可用显存在每次显影前重读，不使用启动时的旧值。

驱动或 `nvcuda` 缺失不是错误弹窗。首页可以照常选文件夹，分析走 CPU，RAW 走 CPU 参考显影。

### 8.2 算法 GPU：只做近邻搜索

CUDA 类实现 `neighborMatcher`：

- `backendName` 返回 `cuda`。
- `backendVersion` 固定一个字符串，例如 `cuda-l2-topk8-v1`。改内核数值时才改它。
- `searchPair` 接收两份 `descriptorView`（行主序 float，列数 128，允许 `rowStride`）。
- 两个方向都算：每行平方 L2，按 `(distanceSquared, 原始下标)` 稳定选出前 8，并给出第 9 名距离作为边界。行数不足 8 时候选数等于实际行数，边界为 `+inf`。
- 任一侧少于 2 行：不启动内核，返回与 CPU 相同的空匹配。
- 一次 `searchPair` 在一次同步范围内完成两个方向。取消在发射前检查；已经提交的批次做完再丢弃结果。
- 设备失败：该请求后续对全部改走 CPU，已完成且通过复核的对保留。这与 Metal 方案“停用本次请求的 GPU 路径，未确认的对按 CPU 重做”一致。
- 不把完整距离矩阵读回内存。一对 1200 对 1200 的矩阵大约 5.5 MiB，禁止按全天分配。

现有 `pairEvaluator` 的 CPU 复核必须保留：用 OpenCV 的 L2 路径重算候选，只有误差界能排除“还有更近的点被漏掉”时才采纳 GPU 候选。边界并列、非有限数、复核顺序有疑问，就整行或整对退回 CPU。比值检验仍是次近邻大于 `1e-6`、最近邻严格小于 `0.78 × 次近邻`，然后互近邻、2 像素去重、弱纹理重试。这些常数在 C++ 里，Rust 和 CUDA 都不复制一份。

因此“有 GPU 时算法处理走 GPU”在本方案里的准确定义是：Mac 上真正跑在 GPU 上的那一段（双向近邻）在 Windows 上跑在 NVIDIA GPU 上。SIFT、几何与聚类继续留在 C++ CPU。把 SIFT 改成 CUDA 会改变关键点，从而改变分组，这与“算法不动”冲突，本期禁止。

验收：同一批描述子，CPU 与 CUDA 的最终 `verdict`、原因、去重后的匹配、组 ID、成员、最低分照片对必须一致。允许诊断字段不同。这是 Metal 方案里“任何判定或分组差异都停止启用 GPU”的同一条标准。做不到就默认 `PICKPICK_MATCHER=cpu` 发布，CUDA 留在检查开关后面，不能带着会改分组的内核出安装包。

性能不作为能否启用的条件。Mac 文档里的 1.3 倍也只是建议。正确性先于速度。

线程：比较线程可以共用一个 `CUcontext`（线程栈上 push/pop）或使用 MPS。首期更简单的做法是比较线程把描述子交给单独的 CUDA 工作队列，深度为 2，避免每个 CPU 线程各占一份上下文。取消和工作失败的所有权要写死：队列里的任务要么给出 `neighborPairResult`，要么明确 `cancelled` 或 `error`，不能丢对。

### 8.3 RAW 显影

LibRaw 负责：识别 CR2/RW2、解包成 Bayer、黑电平、白电平、`cam_mul`、`rgb_cam`、马赛克相位、裁切后的有效宽高、EXIF 方向。不调用 LibRaw 的 `dcraw_process` 作为 GPU 路径的像素来源，否则就变成两套显影。CPU 回退实现要调用我们自己的 `raw_develop_cpu.cpp`，逐步对应 CUDA 内核，而不是“GPU 用 CUDA、CPU 用 dcraw”这种看不出差异的组合。

冻结的管道 `pickpick-raw-cuda-v1`：

1. 减黑电平，除以白电平减黑电平，得到线性相机 RGB 马赛克。
2. 白平衡乘 `cam_mul`，并归一使绿色增益为 1。
3. 去马赛克使用 PPG（Patterned Pixel Grouping）。选它是因为有确定的参考实现，能在 CPU 上逐像素对照。不用线性插值，也不用“看起来不错”的未写明算法。
4. 用 LibRaw 的 `rgb_cam` 乘到线性 sRGB。负值截断为 0。
5. 固定伽马：`sRGB` 电光转换（IEC 61966-2-1），不是 LibRaw 默认的 2.222。这样显示和普通 JPG 的 sRGB 语义一致。
6. 量化到 8 位。中间计算用 float32。
7. EXIF 方向只应用一次，5–8 交换宽高。用户后来的 90° 旋转不进这条管道。
8. 高光不做恢复，饱和通道保持截断。不启用自动亮度。不读相机 JPEG 的色调曲线来“模拟机内风格”。这是与 Core Image 不同的地方，必须在诊断里可见，不能假装和 Mac 预览一样。

显示路径：比例固定 1，输出原生有效分辨率的 sRGB RGBA8。6000×4000 方向为 8 时，交付 4000×6000，与 Mac 对 `P1004658.RW2` 的尺寸验收相同。尺寸对不上就视为显影失败，不准改画布去迁就。

分析 `rawDecode`：同一管道生成全幅后，在 GPU 上缩小到 `detailLongEdge`（默认 1280），长边公式与 `imageSource` 契约相同，再把小图下载为 `rgbx8`。禁止为了省显存直接在 Bayer 上抽点缩放。缩小用区域平均，固定下来，CPU 参考实现用同一滤波器。

显示纹理优先走共享纹理，但不能假设 wgpu 打得开。CUDA 写入 D3D11 shared texture 后，wgpu 在 Windows 上经常选 DX12，D3D11 的 `HANDLE` 不能直接当成 wgpu 纹理。实施时先确认当前 wgpu 后端：若是 DX12，用 D3D11On12 或已验证可用的 NT handle 共享；打不开、设备丢失或后端是 Vulkan 时，改为把显影结果下载到 CPU，再由 wgpu 上传。这条回退只影响显示路径，不改变像素，也不改用 WebView。分析用的小图本来就可以下载，它只有大约 1280 长边。共享纹理失败不得算成显影失败，除非下载同样失败。

失败文案：

- 解包失败：“无法读取此 RAW”。
- 显影内核或尺寸失败：“无法显影此 RAW 原图”。
- 显存不足：“显存不足，无法显影此 RAW 原图”，提供重试。若 `PICKPICK_RAW=auto` 且 CPU 参考实现可用，是否自动改 CPU：不允许自动改完还假装成功来源是 GPU；可以自动改 CPU，但交付记录里的路径必须是 `raw-cpu`，并且同一分析请求内所有 `rawDecode` 使用同一种路径。禁止一张 GPU、一张 CPU。请求开始时选定路径，中途 GPU 失败则整次请求的 RAW 显影都改 CPU 并重做尚未交付的张，已交付给核心的像素不替换（核心已经在用它们提特征）。若这时路径被迫改变，尚未开始的 `rawDecode` 全部改 CPU；已经返回的不重提。这个窗口很小，因为显影在 `fetch` 内完成。更严格的做法：`fetch` 在返回前若 GPU 失败，本次 `fetch` 直接用 CPU 重算这一张再返回，对核心来说这一次调用只有一份像素。采用这个更严的做法。不同照片之间允许前一张 GPU、后一张 CPU，但必须在该请求的诊断里计入回退张数。分组可能因此和“全程 GPU”有细微差别，所以只要出现过回退，这次请求的图像诊断标成 `mixed`，检查程序默认把 mixed 视为未通过发布门槛。正式安装包里，内核一旦失败就禁用本进程剩余时间的 RAW GPU，后续请求全程 CPU，避免一张库里混用。

`rawPreview` 不走这条管道。它仍按 Mac 文档从句柄解析 JPEG 区间：RW2 标签 `0x002E`，CR2 的 `JPEGInterchangeFormat` 或单条 JPEG 压缩条带。校验 SOI/EOI、不越界、不用缩略图标签冒充。解码用 libjpeg-turbo，得到方向校正后的尺寸。确认不了就 `sourceError`，让核心试下一个来源。

JPG 显示与分析共用 libjpeg-turbo，解码到全尺寸后再按需缩小，色彩用 libjpeg 的 sRGB。不要分析用 turbo、显示用 WIC，否则同一文件两套像素。PNG 用 libpng，WebP 用 libwebp，AVIF 用 libavif + dav1d。HEIC 用 libheif；HEVC 解码依赖系统 Media Foundation 的 HEVC 视频扩展。没有该解码器时，这张 HEIC 显示“无法解码 HEIC（系统缺少 HEVC 解码器）”，不要静默跳过扩展名。检查环境要安装 HEVC 扩展或链入一个允许再分发的解码器，并在构建说明里写清楚许可证，不能把不明来源的 HEVC 二进制打进安装包而不声明。

---

## 9. 主图、小图与缓存

与现在的显示方案一致：

- 预览、正常组、相似组的第一帧必须是完整原图。
- 胶卷、日期封面、卡片拼图用小图。配对时小图优先来自 JPG 主图缩小；只有 RAW 时，用第 8.3 节的显影结果再缩小。小图逻辑也不读内嵌 JPEG。这点和“分析可以使用 rawPreview”不同，不要合成一条捷径。
- 缓存键：revision、照片 ID、文件身份、来源种类、管道版本、输出色彩。不含缩放。
- 命中缓存仍要复核文件身份。迟到结果核对请求代次，RAW 结果不能覆盖已经切回的 JPG。

直方图在原图的 CPU 副本上按 Mac 算法算。若显示走共享纹理、没有 CPU 副本，则额外做一次最多长边 512 的回读，只为直方图。不要在全幅 4000×6000 上数直方图。

---

## 10. 内存与并发上限

CPU 侧与 Mac 现行 `resourceCoordinator` 一致，不用框架方案 §4.4 里过时的 384 MiB：

| 类别 | 上限 |
| --- | --- |
| 缩略图缓存 | 64 MiB |
| 主图缓存 | 1 GiB |
| 可见图 | 1 GiB，双图每侧一半 |
| 在途解码 | 1280 MiB，最多 2 个解码，其中 RAW 全幅最多 1 个 |
| 解码等待 | 最多 32 个不同键 |
| 分析执行 | 全进程 1 个执行、1 个最新等待 |
| 分析 CPU 预算 | 1536 MiB，只约束核心的特征与照片对，不含 GPU 显存 |
| 元数据与整批复核 | 各 1 个执行位、1 个最新等待 |

1280 MiB 是为了盖住一张全幅 RAW。Mac 注释写明全尺寸 RAW 预留约 1035 MiB，1280 MiB 还要留给并发的一张 JPG 原图。单次 RAW 申请按现行 `makeRawQuota` 把这些加在一起：压缩输入、`geometry.width * geometry.height * 8` 的工作区、方向校正后整幅输出一份（色彩转换）、该整幅输出的 7 倍（GPU 临时，对应实测约 972 MiB）、以及交付尺寸的输出缓冲。行字节按 16 对齐。缩略图如果来源是 RAW，同样走全幅显影再缩小，额度按全幅算，不能按 320 像素的小图去申请。超过在途额度的申请直接拒绝，不排队空等一个永远得不到的名额。

RAW 的 GPU 显存不和这 1280 MiB 的 CPU 在途字节混成一个计数器，但申请 RAW 槽位时两边都要够。一张 6000×4000 的 float Bayer 加 float RGB 工作区大约 0.5–1.0 GiB，Mac 上 Core Image 实测约 972 MiB。预留常数用第一条真实 RW2 校准后写进 `rawPipelineVersion` 的注释。全进程同时只允许 1 个 RAW GPU/CPU 全幅显影。双图都是 RAW 时，第二张排队，界面写“正在显影”，不准用小图占着。

单张原图超过可见额度：直接失败并说明，禁止降成小图交差。

取消：等待项立刻丢弃；已经在 LibRaw 或 CUDA 里的，等这次调用返回再归还槽位。CUDA 使用可查询的事件，取消不调用会重置整个设备的 `cuCtxSynchronize` 死等而不看标志。已提交的小内核可以等完，因为近邻一次只有几毫秒到几十毫秒；RAW 全幅要在多阶段之间看取消标志，下一阶段不再提交。

句柄不足（Windows 的等价情况）按错误码 4，不把已经扫到的半截清单当成完整图库。

---

## 11. 与 Mac 分组一致性的预期

必须写明，避免验收时用错误标准：

| 数据 | 预期 |
| --- | --- |
| 同一套描述子上的 CPU 与 CUDA 近邻 | 分组与判定一致，否则不能默认开 CUDA |
| 同一 Windows 构建、同一 `PICKPICK_MATCHER`、同一张 JPG 库，跑两次 | 组 ID、成员、最低分一致 |
| Windows 与 Mac 的 JPG 库 | 目标是一致。两边都要用产品配置（特征 8 线程、比较 6 线程、`hybrid`），不要一边用 `hybrid`、一边用结构体默认的 `full`。OpenCV 4.14.0 的 SIFT 在 MSVC 与 Apple Clang 上仍可能有个别关键点差异。发布前用现有 136 张 Lumix JPG 对照 Mac 的组。若只有个别边界照片不同，记录差异，不改阈值去“凑”Mac。若大面积不同，先查解码像素、SIFT 版本和检索模式，而不是调 `ratioThreshold` |
| 仅 RAW、且走到 `rawDecode` 的库 | 不要求与 Mac Core Image 分组一致。要求 Windows GPU 与 Windows CPU 参考实现在容差内一致：有效像素最大绝对误差 ≤ 1 个 8 位灰度级，超出则 GPU RAW 不能默认开启 |
| 内嵌预览路径 | JPEG 字节与 Mac 解析出的区间一致（同一 RW2 上偏移和长度可对照文档中的样例：`P1004658.RW2` 偏移 6144、长度 540013）。其后解码允许与 ImageIO 有压缩差，按 JPG 库同一标准处理 |

`vladIndex` 的精确扫描在 Windows 上会走已有的双精度点积，而不是 Accelerate 的 `sgemm`。1024 张以内的精确模式可能与 Mac 的并列排序不完全相同。HNSW 路径是纯 C++，应一致。验收时把“精确模式下列表差异”单独记录。若 136 张库的阈值落在精确模式（`indexExactPhotos` 默认 1024，136 会走精确扫描），这是 Windows 与 Mac 分组差异的首要可疑点。处理办法不是换一个近似索引，而是：用同一批向量在 Mac 上导出 `sgemm` 分数，在 Windows 上对比双精度点积的 topK。若 topK 集合不同，再为 Windows 精确路径加一个与 Accelerate 同序的 float GEMM（OpenBLAS，`gemm` 单线程、FTZ 关闭），并固定 `OPENBLAS_NUM_THREADS=1`。在对比完成之前，方案规定默认仍用现有 `#else` 双精度代码，不提前引入 OpenBLAS。这是验收项，不是现在就改核心。

---

## 12. 分期

每期结束都要能运行，不把“半套 UI + 半套 GPU”当成里程碑。

| 期 | 内容 | 完成标准 |
| --- | --- | --- |
| P0 | Windows 上编过 `similarityCore` 与 `clusteringCheck`。不改已经存在的 Apple 条件编译。Debug 配置带核心私有 `NDEBUG`。OpenCV 4.14.0 用 `/MD`，组件不含额外的 flann | `clusteringCheck` 通过。`dumpbin` 确认没有 arm64 的 Mac 静态库混进来，也没有把 `/MT` 和 `/MD` 混链 |
| P1 | C ABI、Windows `imageSource` 的 JPG 与 `rawPreview`、CPU 近邻 | 命令行对一个 JPG 文件夹跑出与核心直接调用相同的组。取消、坏文件、短边不足回退有记录 |
| P2 | `pickpick-core` 状态机与校验的移植和测试 | E05–E08 的事务测试全部通过，且不链接 GPU |
| P3 | 扫描、时间、会话路由、回收站预检（先不真的移动，用假回收站接口） | 配对、未知日期、输入变化码 3 的单测通过 |
| P4 | 界面骨架：首页、分析、分组、单图、双图、缓冲、快捷键。JPG 原图纹理、直方图、裁剪 | 1360×860 与 960×640 下五类页面齐全。缩放不重新解码。指定源失败不换源 |
| P5 | CUDA 近邻，默认 `auto` | 第 11 节的判定一致性通过；失败时进程还在，下一次请求能跑 |
| P6 | LibRaw + CUDA/CPU 显影，主画布与 `rawDecode` | `P1004658` 类 RW2 方向校正后尺寸正确。禁用 GPU 时仍能显影。全程不读内嵌 JPEG 作为主图 |
| P7 | 真回收站、放回、移入后的列表映射、安装包 | 在专用副本上移动两个配对文件进回收站再放回，其他文件哈希不变 |

P4 可以先于 P5、P6，用 CPU 让界面可试用。P5、P6 未通过第 11 节时，安装包里默认 `cpu`，不能为了“有 GPU 功能”强行默认打开。

人力上这是一个完整桌面端，不是一层外壳。P0–P3 与 P5–P6 需要同时懂现有 C++ 核心的人。P4 与 P7 可以并行，但状态机以 P2 的测试为契约，UI 不准私自处理按键。

---

## 13. 验收清单

功能：

- 格式与配对表，含大小写折叠、歧义警告、隐藏文件与子目录不进入。
- 7 级时间、未知日期不进核心、日期降序。
- 三套示例的张数、日期、四张组顺序、帧 0–3 的缩放与亮度。
- 快捷键表，含缓冲页 Ctrl+O 无效、Ctrl+Z 只撤回一步、决策键不连发。
- 模板取消不产生历史。自动保留文案只在处理三张时出现。
- 待删除清单初始未勾选，喜欢冲突禁选，确认后才移动。
- 主图第一帧不是缩略图。RAW 主图路径计数里，内嵌 JPEG 解码次数为 0。
- 无 NVIDIA 的机器能完成 JPG 选片与 RAW CPU 显影。
- 有 NVIDIA 的机器，诊断中近邻后端为 `cuda`，且分组与 CPU 跑同一库的结果一致。
- 回收站里能看到文件，放回后原路径字节相同。应用目录之外的未选文件哈希不变。

工程：

- `cargo test` 覆盖状态机。
- `clusteringCheck` 在 Windows 通过。
- CUDA 与 CPU 描述子一致性检查是发布门禁。
- RAW CPU/GPU 的 8 位误差门禁是发布门禁。
- 不链接 Mac 版 OpenCV。
- 安装包在一台没有 CUDA Toolkit、只有游戏驱动的机器上能启动。没有驱动也能启动。

明确不测：

- 与 Mac 截图像素级相同（字体不同）。
- 与 Core Image 的 RAW 观感相同。
- 1000 张单日的压力是否纳入，沿用 Mac TODO：用户已取消大图库压力测试。Windows 仍保留“超预算在进核心前拒绝”的小测试，用调低的预算触发，不要求真的准备 1000 张。

---

## 14. 风险与对策

| 风险 | 对策 |
| --- | --- |
| MSVC 上的 OpenCV SIFT 与 Mac 分组不完全相同 | 先对照解码像素和 OpenCV 版本。不改阈值。差异写成发布说明 |
| 精确 VLAD 在 Windows 走双精度、Mac 走 Accelerate | 第 11 节的对比。确认 topK 不稳定再引入单线程 OpenBLAS，仍不改 HNSW 参数 |
| RAW 显影和用户在相机回放里看到的不一样 | 文案写“由原始数据显影”，不写“与相机或 Mac 一致”。参数冻结在 `pickpick-raw-cuda-v1` |
| GPU TDR 或驱动重置 | 全幅分块提交，块间看取消；失败禁用本进程 RAW GPU |
| 回收站 API 拿不到新路径 | 结果记待核实，提供打开回收站的说明，禁止永久删除来“补救” |
| HEIC 的 HEVC 许可证 | 不内置未授权解码器；缺失时单张失败，其余照片继续 |
| 自绘 UI 工期被低估 | P4 的完成标准是页面和行为，不是动画。不做毛玻璃、不做额外主题 |
| 有人顺手把 SIFT 换成 CUDA 或 OpenCV CUDA 模块 | 代码评审拒绝。OpenCV 的 CUDA 模块不进入链接清单 |
| `similarityCore` 为了 Windows 被大改 | 除第 4 节允许的外层 CMake（`if(MSVC)`、Debug `NDEBUG`）外，核心差异应为空。审查用 diff 确认没有人再去改已经包好的 Accelerate 头 |

---

## 15. 实施时不要做的事

- 不要用 wgpu 计算着色器重写近邻来“顺便支持 AMD”。本期只有 NVIDIA。
- 不要用 Windows 照片应用的预览缓存或资源管理器缩略图。
- 不要在 Rust 里再实现一套比值阈值。
- 不要把分析 `rawPreview` 的内嵌 JPEG 叫做 GPU RAW 解码。
- 不要默认递归子文件夹。
- 不要为了像资源管理器而把 Delete 做成直接删除文件。
- 不要把 Mac 工程的 bundle id、签名和 Swift 桥接拷进 Windows 安装包。

---

## 16. 交付物

1. `windows/` 下可构建的 Rust 工程与 `native/` CMake。
2. 本方案对应的实现，以及一份短的构建说明：VS 2022、CUDA Toolkit、Rust、如何打开 `PICKPICK_MATCHER=cpu`。
3. 一致性检查的输出：CPU/CUDA 分组对比、RAW 误差、136 张 JPG 与 Mac 结果的差异列表（可以为空）。
4. 安装包：`pickpick.exe`、VC++ 运行库 DLL、`cudart` DLL、三套示例资源。不包含 CUDA Toolkit，不包含 OpenCV 的 Mac 库。不使用静态 CRT。
