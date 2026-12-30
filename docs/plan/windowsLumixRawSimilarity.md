<!--
version: 1.1
author: wilbur
decription: Windows 松下 RW2 显影修复、相似度性能优化方案及缺陷复验归属
-->
# Windows 松下 RW2 显影修复与相似度分析优化方案

分支 `fix/windows-lumix-raw-similarity` 从 `win` 的 `19b7778` 创建。本文记录 Windows x64 调研、拟议改动和验收方法。实施前由 `magpie/codex/gpt-6.3-astra` 以 `max` 审核，审核后的修复由接替的 `minimax/DeepSeek-Flash`（`max`）子代理完成，独立验收和最终结论由主会话执行；独立审核报告的三项阻断意见及其余约束已纳入下文，实施结果和审查去向见文末“审核修订与实施记录”。实测结果记录到 `docs/report/windowsLumixRawSimilarityAcceptance.md`。

## 复现条件和测量口径

本机使用 i5-14600KF、RTX 4060 Ti 8 GiB、驱动 617.42、CUDA 13.5。测试目录 `D:\LUMIX_Backup\111` 含 484 对同名 JPG 和 RW2，逻辑照片 484 张，拍摄日相同。JPG 总计 4.24 GB，尺寸 6000×4000。EXIF 方向 1 有 182 张，方向 8 有 302 张。相机型号为 DC-S5M2。访问原片只读。验收期间的临时脚本、局部日志和像素对照曾放在 `.tmp/lumixCheck/`，验收后已按用户确认清理；编译目录放在 `.build/`，照片、逐图特征和清单不进入版本库。

固定旧版 Release 桥接 DLL，SHA-256 为 `7c960fd34ec420fd531948abb224211bc3aba7821d9806307e6d290522d2bfdb`。用 `pickpick_analyze_start` 输入 KPP1 清单，按卷路径和文件名生成 Windows 照片 ID，读取 RW2 拍摄时间，保留配对文件长度。使用 `auto`、`hybrid`、8 个特征线程、6 个比较线程，约每 4 毫秒采样 `pickpick_analyze_poll`，完成后读取结果。排除目录扫描、构造清单、界面绘制与文件复核。清单中的版本取固定值，另用应用扫描入口进行端到端检查。

经 Astra Max 审核修订，下面的正确性、资源安全及离线身份条件均为实施验收项。测量脚本按明确的运行名称选择旧 DLL 或默认 Release DLL，显式记录绝对路径、SHA-256、依赖身份、匹配器、候选模式、设备探测和清单摘要。缺少指定旧 DLL 或复制接口失败时退出。每轮独立命名、保存逐照片 ID 摘要、五类指纹、日键、时间回退、组 ID、有序成员、正常照片、最低分对及分数、失败和计数。保留原调研证据。补充固定清单的 CPU 与 CUDA 对照，以及内部独立 C++ 入口采集实际比较集合、逐对评估、检索诊断和去重后的原始匹配索引及顺序。用旧静态库和冻结描述子分离图像处理与 CUDA 变化的验证，诊断和性能计时独立执行。生产扫描与 UI、全库 RAW 验收由主会话在代码交付后独立完成。

| 首次运行的进度区间 | 墙钟耗时 | 内容 |
| --- | ---: | --- |
| 请求开始至照片进度 484 | 73.782 秒 | 含初始化、解码、提取、签名和首批 12 对早期比较 |
| 照片进度 484 至候选计划上报 | 0.967 秒 | 生成候选和相应的调度开销 |
| 候选计划上报至请求完成 | 36.159 秒 | 剩余比较、补全、抽检、聚类和结果整理 |
| 合计 | 110.908 秒 | 单日 116,886 个可能照片对，实际比较 2,946 对，跳过 113,940 对 |

第二轮同清单运行，特征进度 484 时为 73.395 秒，候选计划上报时为 74.387 秒，总计 110.481 秒。两轮排序后的分组成员清单摘要相同。两轮均得到 72 个相似组、267 张正常照片，照片失败和比较失败均为 0。关键点中位数为 761.5，121 张达到 1,200 个上限。调度器先提取 8 张并比较时间近邻，再按 16 张一批继续提取。两段耗时按进度边界命名，避免把阶段间的早期比较算成纯 SIFT 时间。

## RAW 问题定位

1. 截图中的第 15 张为 `P1001264.RW2`。读完目录内 484 个 RW2 文件的首个 IFD，标签 `0x002d` 都为 8，位深 14，传感器栅格 6008×4008。配对 JPG 中有餐盘、叉子和纸巾。
2. 旧 DLL 的 `pickpick_raw_display_develop` 分别指定 CPU 和 CUDA，后端标志实测为 0 和 1。两者都输出紫色噪点，768×512 的 RGBA 最大通道差仅 1。将两图分别与方向校正的配对 JPG 缩至 96×64，灰度皮尔逊相关系数均为 0.0123。只对照 CPU 和 CUDA 会漏掉这类共同上游错误。
3. `raw_develop_cpu.cpp` 的 `unpackRaw` 只检查 `open_file` 和 `unpack` 的返回值。LibRaw 0.21.4 的 `src/utils/open.cpp` 只为松下编码 6、7 选择专门解码器。对编码 8 仍走 `panasonic_load_raw()`。`derror()` 在部分损坏情形增加计数而继续执行。错误 Bayer 数据随后通过了尺寸、地址和色彩检查。
4. 用本机 MSVC 按上游 `Makefile.msvc` 分别链接旧版与 [LibRaw 0.22.3](https://github.com/LibRaw/LibRaw/releases/tag/0.22.3)，同一原片读取解码器名、`unpack()` 返回值和 `error_count()`。新版在 [open.cpp](https://github.com/LibRaw/LibRaw/blob/0.22.3/src/utils/open.cpp) 选择 [pana8.cpp](https://github.com/LibRaw/LibRaw/blob/0.22.3/src/decoders/pana8.cpp) 的专用实现。另用基于 0.22.2 的 rawpy 独立显影，能还原餐盘画面。

| 文件及方向 | 0.21.4 通用解码器，返回值 / 数据错误数 | 0.22.3 专用解码器，返回值 / 数据错误数 |
| --- | ---: | ---: |
| `P1001264.RW2` 横拍 | 0 / 897,391 | 0 / 0 |
| `P1001253.RW2` 竖拍 | 0 / 496,909 | 0 / 0 |

### 修复方法

- 使用 [GitHub 标签归档](https://codeload.github.com/LibRaw/LibRaw/tar.gz/refs/tags/0.22.3) 的 `LibRaw-0.22.3.tar.gz`，612,705 字节，SHA-256 为 `7edf96c5b70cff88980a02ab0fc8af125cb6a4a377985573c654439d9d02355c`。本机调研副本是 `.tmp/lumixCheck/LibRaw-0.22.3-gh.tar.gz`。核验长度、摘要和 `LibRaw-0.22.3/` 解包根后复制至 `third_party/windows/`，旧归档留在缓存，新清单仅引用 0.22.3。同步更新依赖配方、版本检查和说明。新配方必须有完整安装摘要及配方身份，取消旧 Exiv2 单独校验的兼容路径。保持 `/MD` 并用独立程序核对静态链接 `LibRaw::versionNumber()` 等于头文件完整版本。
- 在独立 LibRaw 实例中检查 `open_file`，记录解码器与识别阶段错误计数，校验原始尺寸和内存后再解包。先处理解包返回值，再核对错误计数。任何识别阶段已有错误、解包新增错误或无法解释的变化均拒绝。错误区分 `LIBRAW_UNSUFFICIENT_MEMORY`、`LIBRAW_TOO_BIG`、`std::bad_alloc`、普通读取及解包失败。在复制 Bayer 或显影申请前拒绝错误数据。C ABI 所有输出字段在失败时有确定初值。使用旧版正常返回但有错误计数的真实问题文件验证拒绝，再验证新版及临时截断副本。
- 保持 `pickpick-raw-cuda-v1` 的白平衡、PPG、相机矩阵、sRGB 编码、方向和缩放顺序。解包后先验证 Bayer 地址、原有效区域、原始行距和总内存。非零 `raw_pitch` 以字节计，必须 16 位对齐且足以容纳一行。只对松下编码 8 专用解码器考虑厂商默认 `raw_inset_crops[0]`，起点使用绝对传感器坐标，矩形须完全位于原有效区域与传感器内。新旧有效区域起点之差须保持 CFA 周期及黑电平行列周期。裁切不适用或不可靠时保留已验证的原有效区域，原区域、行距或 Bayer 非法则拒绝显影。忽略用户比例裁切 `[1]`。探针记录原始尺寸、边距、两组裁切、位深、CFA、黑白电平、行距与方向。本批正常文件横拍源尺寸应为 6000×4000，竖拍为 4000×6000。
- 两条入口都走同一个拆包函数。真实显影失败时主图拒绝交付像素。分析仍按 JPG、合格的 RAW 内嵌 JPEG、全幅显影的顺序取图。界面切换、清除旧像素和实际后端标记沿用现有接口。

## 特征提取耗时

按文件名排序，每隔 30 张取连续两张，共 32 张。独立程序链接相同 Release 静态库，OpenCV 内部线程为 1。逐图顺序测量，包含首次初始化。单项均值用于判断优化顺序，各线程耗时不能直接累加为整库墙钟时间。

| 单图步骤 | 平均耗时 |
| --- | ---: |
| 读取 JPG | 3.51 毫秒 |
| libjpeg-turbo 全幅解码 | 162.81 毫秒 |
| 方向校正 | 62.98 毫秒，需旋转的 20 张平均 100.77 毫秒 |
| 缩至长边 1280 | 43.01 毫秒 |
| 生成多尺度视图 | 4.34 毫秒 |
| 单图特征与质量 | 166.76 毫秒 |
| 检索签名 | 2.57 毫秒 |

`win_image_source.cpp` 中 `fetchJpeg` 为每张普通图预留 640 MiB，最多同时两张，持有许可直至完整方向变换和缩放结束。两条解码通道的平均占用约 272 毫秒/张，按 484 张估算约需 66 秒。此批配对 JPG 全部达到 1600 的来源门槛。调整 RAW 显影速度对这段等待没有直接收益。

### 优化顺序

1. `bootstrap.ps1` 固定启用 OpenCV 内置 libjpeg-turbo 3.1.2 的 NASM SIMD，缺少 NASM 或无法生成 SIMD 时冷构建明确失败。将 OpenCV 源码的 `set(THREAD_LOCAL "")` 配置恢复为 MSVC `__declspec(thread)`，补丁在引导脚本内执行并纳入现有配方摘要。确认生成头中的 TLS 与 `WITH_SIMD`、汇编目标、安装摘要及静态链接身份。此方式覆盖桥接 DLL 与 Rust 界面分别链接的库及所有 JPEG 入口。使用保留的标量安装作对照，在新进程同时首次解码多次，保持全幅 IDCT、色彩和 `INTER_AREA`。两种产物分别保留；当前正式配方固定 SIMD。
2. `orientRgb` 用 OpenCV 的分块转置、旋转和翻转完成原分辨率的方向变换，保持最多两份全幅 RGB 缓冲。检查奇数、非方形尺寸及 EXIF 1–8，覆盖独立 JPEG、内嵌预览、内嵌方向优先及 Rust 界面路径。维持 1280 MiB 解码预算和两路许可，保留大图先归还普通许可再申请独占额度的行为。始终按全幅解码、原分辨率方向校正、`INTER_AREA` 缩放的顺序执行。
3. 本阶段保持共享 SIFT 核心。提前限制 `nfeatures` 只作为后续候选，需实测关键点全部字段、对应顺序、RootSIFT、VLAD、边界同分点及弱纹理重试，并证明 Windows 整库收益及共享平台回归通过。
4. 保留 `1280/512/512`、RootSIFT、VLAD 词典、候选策略、抽检及几何和结构判定。记录每项实施情况和实测取舍。

## 相似度比较耗时

同一组 32 张中相邻两张成对，末张连首张，共 32 对。直接调用真实 CUDA `searchPair`，每对重复 8 次，平均 12.52 毫秒，中位数 12.07 毫秒。两侧各 1200 行的 4 对平均约 17.89 毫秒。串行执行 `evaluatePair` 含 CPU 复核、几何和必要的双向结构检查，CUDA 路径平均 19.90 毫秒，CPU 路径 19.53 毫秒。32 对有 7 对进入结构统计，52,424 行候选复核通过，0 行回退。

`cuda_neighbor_matcher.cu` 把 6 个比较线程的请求交给一个工作线程。原内核每个查询行一个线程，单方向最多 10 个 128 线程块，每个线程串行扫描另一图全部描述子。双向重复计算同一批距离。每对另有两次主机打包、六次显存分配与释放、四次同步读回。按 2,946 对与抽样均值估算，单一队列约占 36.9 秒，和实测后段量级相符。

### 优化方法

- 仅替换 Windows CUDA 近邻内部实现。在同一工作流中按二维块并行计算一份平方 L2 距离，双向选择分别读取行与列。可使用共享内存重排描述子，保持 128 维、8 个累加器各自顺序及末端树形归约，沿用 `--fmad=false`。不改为近似搜索、半精度或点积近似。
- 在设备端并行取每行和每列前 9 名，按平方距离、原下标排序，处理非整块尾部、并列、非有限值、两侧行数不同和非连续行。只回传前 8 名及第 9 名边界。少于 2 行沿用空匹配，2–8 行边界为正无穷。保留 `pairEvaluator.cpp` 的 CPU 距离复算和逐行回退，以及取消与后端失败的约定。
- 单对最大常规矩阵为 1200×1200×4 字节，约 5.49 MiB。保留单工作线程、深度 2、任务自有打包输入。工作线程按设备管理有上限的缓冲，检查行距及最后一行偏移、乘法、网格尺寸、扩容峰值和显存余量。超规格输入沿用现有 CPU 回退，若接口返回失败则按现有约定停用该请求的 GPU，记录原因。队列空间采用有界等待检查取消、关闭和后端失败。已接收任务统一发布成功、取消或错误，异常也必须唤醒等待者、归还 `inflight_` 和通知空间。初始化异常同样发布就绪失败。可转换的主机申请异常按现有内存或设备错误路径处理。
- 发射前、各提交阶段及发布结果前检查取消。工作线程拥有上传、内核、回读与同步的全部资源，已提交操作完成或安全终止后才允许任务结束、输入释放、缓冲复用或销毁。优先使用明确完成的同步复制及同步点，减少首次改动的异步所有权风险。保持请求级设备失败停用及未确认结果的 CPU 重算。诊断按实际发射次数填写。独立检查使用真实设备、可控容量或阶段同步点覆盖发射前、队列满、上传后、内核后、回读期间取消，6 路并发交错，扩缩及复用、资源失败和新请求恢复；难以制造的真实设备故障记录为未覆盖。
- 若近邻提速后结构检查占比上升，先单独测量。保留几何判断、双向 SSIM、CPU 验证、完全链接以及候选补全和全量回退的行为。

## 验收与回退

1. 用新依赖目录运行 `scripts/windows/bootstrap.ps1 -Offline`，复跑验证已安装依赖。构建 Release 和 Debug，运行同配置 `scripts/windows/verify.ps1` 的独立检查程序，包含 `clusteringCheck`、`rawDevelopCheck`、`abiCheck`、`folderCheck`，确认实际 CUDA 对照。默认 Release 的桥接 DLL 与 Cargo 目录副本摘要须一致。保留原有暂存目录；需要分发时另用新目录。禁止 `-ShellCopies`。
2. 强制 `PICKPICK_RAW=cpu`、`cuda` 检查 `P1001264.RW2`、`P1001253.RW2` 的长边 0、2048、1280、320，核对源尺寸、交付尺寸、方向、RGBA 长度、透明度、实际后端和最大通道误差（不超过 1）。核对独立解码参考和配对 JPG 的构图、方向及亮度结构，逐张排查相关性异常。全库 484 张记录成功数、错误计数及实际后端。只在临时目录制造截断、损坏、额度超限样本，确认失败输出清空。真实分析入口直接取 `rawDecode, 1280`，验证 JPG、内嵌预览、完整显影及全部失败。应用验收检查 JPG → RAW → JPG、失败清空像素和直方图、重试与旋转状态。真实 CR2 若缺样须列为未覆盖。
3. JPEG 验证方向 1–8、内嵌与容器方向冲突、独占额度、失败回退、全新进程并发首次解码，并用旧标量库核对像素。CUDA 在冻结描述子上逐行检查双向索引、所有距离、第九边界，覆盖 0、1、2、7、8、9、10、块边界、非连续行距、不同尺寸、1200 行、重复、并列、比值阈值、非有限值和超规格输入。CPU 与实际 CUDA 的最终判定、原因、去重匹配序列、几何、结构、候选和实际比较集合及分组须一致。检查运行使用真实后端和独立程序。
4. 同机同一批照片、同 KPP1 清单与配置，旧版和新版分别至少两轮 Release，实际 CPU、CUDA 和默认 auto 对照为必验项。完整结果包括摘要、五指纹、来源、身份、候选和实际比较对及逐对证据、检索计数、有序成员、组 ID、正常照片、最低分对及失败。允许运行诊断变化。若分数存在浮点差异须报告最大误差、涉及照片对并验证判定、排序及最低分选择边界。无法解释的结果变化必须撤回对应优化，CUDA 未通过正确性与资源安全验收时不得默认启用。RAW 正确像素变化单独验收。首次基线目标为照片完成不超过 55.34 秒、候选计划至结束不超过 18.08 秒，按相同进度口径评价实际收益及瓶颈，保留现有分析配置。
5. 全程只读现场原片、保留系统恢复索引、文件保护目录、既有暂存产物、离线缓存与文档改动。依赖、方向处理和 CUDA 近邻可分别回退，旧依赖回退仍保留错误计数拒绝逻辑。代码实施后主会话继续全库 RAW、生产扫描与 UI、独立最终性能复验，并在 `docs/report/` 汇总验收及未覆盖项目。

## 审核修订与实施记录

本节记录独立审核意见的处理去向和本轮已取得的独立证据。原调研与方案正文保持不变，作为调研记录。

### 审核意见去向

| 审核项 | 修订决策与实现去向 |
| --- | --- |
| P0-01 CPU/CUDA 逐对一致性必须通过 | 不将 CPU 对照列为可选。冻结旧 DLL（SHA-256 `7c960fd34ec420fd531948abb224211bc3aba7821d9806307e6d290522d2bfdb`）与新 DLL 均用 KPP1 清单分别运行 `cpu`、`cuda`、`auto`，保存完整照片摘要、五类指纹、有序组成员、组 ID、最低分对及分数、失败和比较计数。独立 `pairTrace` 检查构建导出 2,946 个实际比较对、`pairSlots`、检索诊断、证据字段和去重后的真实匹配序列（`M` 行）；旧/新 `auto` 及新 `cpu`/`cuda` 的 `E`/`M` 行逐对全等。新 CUDA 未通过检查不得默认启用。 |
| P0-02 CUDA 队列、异步复制与异常所有权 | 保持单工作线程、队列深度 2、任务自有打包输入。队列等待采用 5 ms 有界 `wait_for` 重查取消、关闭和后端失败；所有已接收任务经统一 `processJob` 发布成功/取消/错误并归还 `inflight_`；初始化异常也通过 `publishInit` 发布失败。上传、内核、回读各阶段使用同步点和流排空，取消后不发布结果；显存由工作线程按设备持有、扩容先释放旧块再申请、销毁时先同步流。独立 `cudaCheck` 以 `PICKPICK_CUDA_NEIGHBOR_CHECK` 检查构建在真实 GPU 覆盖发射前、队列满、排队中、上传后、内核后、回读期间取消，6 路并发，扩缩复用，可控额度失败和新匹配器恢复；未覆盖的真实设备硬件故障如实记录。 |
| P0-03 JPEG SIMD 并发首次初始化 | 选择固定 SIMD 配方。`bootstrap.ps1` 对 OpenCV 4.14.0 内置 libjpeg-turbo 3.1.2 源码应用最小补丁：将 `THREAD_LOCAL` 恢复为 `__declspec(thread)`，并为 NASM 汇编目标显式保留 `/MD`；`ENABLE_LIBJPEG_TURBO_SIMD=ON`、`REQUIRE_SIMD=ON`，缺少 NASM 或生成配置不含 `WITH_SIMD 1`/MSVC 线程局部时冷构建失败。补丁文本随 `bootstrap.ps1` 计入配方身份，`installed.sha256` 覆盖生成头与库，`recipe.txt` 记录配方和 NASM 版本。`dependencies.ps1`、原生 `CMakeLists.txt`、`pickpick-ffi/build.rs` 均校验生成头；桥接 DLL 与 Rust 静态消费者均链接同一 `libjpeg-turbo.lib`，独立检查确认新旧标量/SIMD 输出逐像素一致且全新进程并发首次解码稳定。 |
| P1-01 LibRaw 成功判定与错误分类 | `open_file` 后记录解码器和识别阶段 `error_count()`，已有错误即拒绝；`unpack()` 先处理返回码，再要求错误计数未增加；`LIBRAW_UNSUFFICIENT_MEMORY` 转 `std::bad_alloc`（ABI 返回 4），`LIBRAW_TOO_BIG` 与 1280 MiB 额度超限给出独立文案（返回 1），普通读取/解包失败带 LibRaw 错误串。复制 Bayer 与显影申请前拒绝错误数据，C ABI 所有输出在入口清空/置 `-1`。用旧版 LibRaw 0.21.4 链接当前拆包代码验证真实问题文件被拒绝（`897391`、`496909` 计数），新依赖及截断、损坏、额度、非 RAW 样本均失败且清空输出。 |
| P1-02 有效裁切、相位与行距 | 仅当 `unpack_function_name()` 为 `panasonicC8_load_raw()` 时考虑厂商默认 `raw_inset_crops[0]`；裁切置于原有效区域与传感器内，起点使用绝对坐标，校验 8×2 CFA 周期和 `cblack` 行列周期，不采用用户比例裁切 `[1]`。`raw_pitch` 按字节校验 16 位样本对齐、每行最小宽度和 `int` 上限，非零非法行距拒绝。探针确认 484 个正常文件横拍源尺寸 6000×4000、竖拍 4000×6000，方向只应用一次。 |
| P1-03 三条 RAW 使用路径 | 固定样本 `P1001264.RW2`（横）与 `P1001253.RW2`（竖）检查长边 0、2048、1280、320、768 的 CPU/CUDA 输出尺寸、源尺寸、方向、透明度、实际后端和最大通道差不超过 1；全库 484 张 CUDA 检查和独立探针确认专用解码器、零错误计数。真实 `winImageSource::fetch(rawDecode, 1280)`、`prepareFrame` 强制完整显影来源、JPG→RAW 预览→RAW 全幅→JPG 切换和损坏 RAW 隔离均已检查。真实 CR2 的后续样本和生产会话复验见[Windows 缺陷验收报告](../report/windowsIssueAcceptance.md)。 |
| P1-04 离线配方与身份 | 归档经长度 612,705 字节、SHA-256 `7edf96c5b70cff88980a02ab0fc8af125cb6a4a377985573c654439d9d02355c` 和 `LibRaw-0.22.3/` 根目录核验；`.tmp/lumixCheck/LibRaw-0.22.3-gh.tar.gz` 与 `third_party/windows/LibRaw-0.22.3.tar.gz` 摘要一致，未使用无 `gh` 的截断下载。旧 `LibRaw-0.21.4` 归档和旧依赖目录 `14.44.35207-55AD29CD2EBE7FC99FEC` 保留。历史配方为 `6A505A35B5987B089A3A`，提交 `567d2d1` 的脚本实算配方为 `6A505A35B5985EF77CAB`。修复版使用 `6A505A35B59815E7E2B3`，见[配方归属与复验](../report/windowsLumixRawSimilarityAcceptance.md)。新配方目录使用完整 `installed.sha256` 与 `recipe.txt`，取消旧 Exiv2 兼容校验路径；`rawDevelopCheck` 校验静态链接 `LibRaw::versionNumber()` 与头文件完整版本相等。 |
| P1-05 测量工具 | `measure.py` 要求明确运行名称，显式 DLL 必须存在且配套依赖根，记录绝对路径、DLL/运行库/清单摘要、依赖身份、匹配器、候选模式和设备探测；结果复制接口全部检查返回码；完整保存组 ID、有序成员、最低分对、指纹、照片摘要和失败。`pairTrace` 独立导出实际比较集合和逐对证据，`pairEvaluatorTrace.cpp` 记录去重后匹配序列。既有旧基线证据文件未改写。 |

### 实施与独立验收记录（2026-12-30）

- 历史依赖归档 `third_party/windows/LibRaw-0.22.3.tar.gz` 与 `.tmp/lumixCheck/LibRaw-0.22.3-gh.tar.gz` 均为 612,705 字节，摘要 `7edf96c5...02355c`。当时复跑通过的安装根为 `.build/windows/x64/deps/14.44.35207-6A505A35B5987B089A3A`，使用 JPEG 3.1.2 NASM SIMD MSVC TLS 与 NASM 3.01。保留该目录供历史核对。旧依赖目录保留。
- 正式构建与验证：`build.ps1 -Configuration Release`、`verify.ps1 -Configuration Release`、`build.ps1 -Configuration Debug`、`verify.ps1 -Configuration Debug` 全部通过；`clusteringCheck`、`rawDevelopCheck`（`LibRaw 0.22.3-Release runtime 5635 headers 5635`，CUDA 最大绝对误差 0）、`abiCheck`（近邻检查走 CUDA RTX 4060 Ti）、`folderCheck` 均通过；Cargo Release/Debug 的 `pickpick_bridge.dll` 与原生目录摘要一致；未执行 `-ShellCopies`。
- RAW 证据：新 DLL 在 `P1001264.RW2`/`P1001253.RW2` 长边 0、2048、1280、320、768 上 CPU/CUDA 均成功、实际后端匹配、最大通道差 0–1，源尺寸分别 6000×4000 与 4000×6000；与配对 JPG 灰度相关分别约 0.969/0.975，`P1001264` 新图与 `reference.jpg` 相关 0.96878、与 `rawpy.jpg` 相关 0.99571（旧紫噪图分别为 0.01237/0.02243）。全库 484 张 CUDA 成功 484、失败 0，相关最小/中位/最大 0.9531/0.9896/0.9978；独立探针 484 张均为 `panasonicC8_load_raw()`、`errors=0`、`rejected=0`。截断、损坏、额度超限、非 RAW 样本在 CPU/CUDA 均拒绝且输出清零、`out_path=-1`；旧依赖下当前拆包逻辑拒绝原问题文件（错误计数 897,391/496,909）。
- 方向与 SIMD 证据：生成奇数非方形 37×23、23×37 的 EXIF 1–8 样本，桥接路径与 Rust `jpeg_decode.c` 路径在标量旧依赖与 SIMD 新依赖下输出哈希/像素逐项一致；内嵌预览容器方向 6/8 与内嵌局部方向冲突时内嵌方向优先；12 线程全新进程直接解码、桥接 `winImageSource` 解码与 Rust 路径各重复 10 次全部一致；新配方静态库包含 `jsimd`/SSE2/AVX2 汇编目标，生成头 `WITH_SIMD 1`、`THREAD_LOCAL __declspec(thread)`。
- CUDA 独立检查：`cudaCheck` 链接启用 `PICKPICK_CUDA_NEIGHBOR_CHECK` 的独立检查构建，在 RTX 4060 Ti 上覆盖 0/1/2/7/8/9/10/块边界/非连续行距/不同尺寸/1200×1200/重复并列/非有限值/超规格、双向全部候选与第九名边界、发射前与队列满/排队/上传后/内核后/回读期间取消、6 路并发、扩缩复用、可控额度失败与新匹配器恢复，全部通过；显存 before/after 报告 7298355200/7298355200 字节。`ratioCheck` 在真实 GPU 上核对比值阈值 0.70–0.80 边界和非有限输入回退的 CPU/CUDA 逐对证据，全部一致。
- 逐对与业务一致性：六个完整分析结果（旧 CPU/CUDA/auto、新 CPU/CUDA/auto）均为 484 张、116,886 可能对、2,946 实际比较、113,940 跳过、72 组、267 正常、0 失败，五类指纹 `2.0.0`、`c156268f2bd0f2be`、`ae1a412120842a95`、`1abf8039c0886c22`、`2e9cc87514694bd8` 相同，组/成员/正常/失败/最低分对与分数量化差 0；2,946 条 `E` 证据和 2,946 条 `M` 去重匹配序列在旧/新 auto 与新 CPU/auto 之间逐 key 全等。旧 `frozenOldAuto.tsv` 与重新编译重跑的旧基线 trace 除 `T` 计时外 6,720 行完全一致，确认该工件完整可用。
- 整库计时（同机同清单、Release、新 DLL SHA-256 `ec5b95d5...456ffb`）：旧基线 `before.log`/`warm.log` 照片484 73.78/73.39 秒、候选计划至结束 36.16/36.09 秒、总计 110.91/110.48 秒；新 `acceptNewAuto` 照片484 52.45 秒、候选计划至结束 6.09 秒、总计 59.49 秒，达到 55.34/18.08 秒阶段目标；新 `acceptNewCuda` 总计 59.28 秒，新 `acceptNewCpu` 总计 65.11 秒。旧 `acceptOldCpu`/`acceptOldCuda` 总计 125.25/109.79 秒。前序 `after.log` 记录 97.88 秒（照片484 90.72 秒）明显受当时机器负载影响，不作为最终计时结论，原文件保留。
- [后续独立验收](../report/windowsIssueAcceptance.md)覆盖三份真实 Canon CR2、生产 Shell 切源与失败重试、现场 478 对照片、RAW 显影和 Release 暂存包。原阶段的 484 对记录保留在上文。桌面窗口截图与真实 GPU 硬件故障未复测。

### 实施阶段检查脚本与日志（已清理）

以下为实施阶段曾使用的临时路径，验收后已按用户确认清理，实测结果保留在验收报告中。

- 本轮独立检查脚本与日志曾位于 `.tmp/lumixCheck/accept/`：`bench.cpp`、`jpegCheck.cpp`、`rustJpegCheck.cpp`、`cudaCheck.cpp`、`ratioCheck.cpp`、`sourceCheck.cpp`、`rawFailureCheck.py`、`makeFixtures.py`、`compareComplete.py`、`compareTrace.py` 及对应 `.ps1` 编译脚本；日志包括 `buildRelease2.log`、`verifyRelease2.log`、`buildDebug.log`、`verifyDebug.log`、`bootstrapVerify.log`、`rawNewFinal.log`、`allRawNewFinal.log`、`rawProbeAllNew.log`、`rawFailure.log`、`jpegOrientNew.log`、`jpegOrientOld.log`、`jpegRaceStress.log`、`rustJpegNew.log`、`rustJpegRace.log`、`cudaCheck.log`、`ratioCheck.log`、`sourceCheck.log`、`oldCpu.log`、`oldCuda.log`、`oldAuto.log`、`newCpu.log`、`newCuda.log`、`newAuto.log`、`compareComplete.log`、`compareTrace.log`。
- 完整结果与逐对 trace 验收时位于 `.tmp/lumixCheck/`：`acceptOld{Cpu,Cuda,Auto}-484-complete.json`、`acceptNew{Cpu,Cuda,Auto}-484-complete.json`、`frozenOldAuto.tsv`、`acceptFrozenOldAuto.tsv`、`acceptNewTraceAuto.tsv`、`acceptNewTraceCpu.tsv`；证据 PNG 为 `acceptRawNewFinal-P1001264.png`、`acceptRawNewFinal-P1001253.png`。这些临时文件已按用户确认清理，旧证据文件在清理前未被改写。
