<!--
version: 1.1
author: wilbur
decription: Windows RAW 显影修复、相似度性能优化实施验收及历史配方归属
-->
# Windows RAW 显影修复与相似度性能优化实施验收记录

分支 `fix/windows-lumix-raw-similarity`，基线 `19b7778`。日期 2026-12-30。本记录汇总修复实施、独立检查与主会话最终复核的实际证据。验收后已按用户确认清理临时脚本、原始日志、隔离样本与旧暂存目录；本报告中的临时路径为验收时位置记录。现场原片只读。

## 1. 改动范围

- RAW 拆包与 C ABI：`apps/windows/native/bridge/raw_develop_cpu.cpp`、`c_api.cpp`、`c_api.h`。LibRaw 0.22.3；独立实例；识别/解包错误计数拒绝；错误分类；1280 MiB 额度；`panasonicC8_load_raw()` 厂商默认裁切 `[0]` 的绝对坐标、有效区域、CFA 和 `cblack` 相位校验；`raw_pitch` 字节对齐与宽度校验；失败清空输出；兼容旧依赖编译（宏定义顺序）。
- 依赖配方：`scripts/windows/bootstrap.ps1`、`dependencies.ps1`、`third_party/windows/sources.sha256`、`raw.cmake`、`apps/windows/native/CMakeLists.txt`、`apps/windows/crates/pickpick-ffi/build.rs`。固定 NASM SIMD 配方；OpenCV 4.14.0 内置 libjpeg-turbo 3.1.2 的 `THREAD_LOCAL` 恢复为 `__declspec(thread)`，SIMD 目标保持 `/MD`；完整 `installed.sha256`、`recipe.txt` 和生成头校验；LibRaw 0.22.3 版本校验及完整运行时版本检查。
- JPEG 方向变换：`apps/windows/native/bridge/win_image_source.cpp` 的 `orientRgb` 改为 `cv::transpose` 与原分辨率 `cv::flip`，最多两份全幅 RGB 缓冲；方向规则保持 `jpeg_orientation.h` 的唯一一次应用。Rust `jpeg_decode.c` 方向和缩放逻辑未改，只链接新 SIMD 库并验证。
- CUDA 近邻：`apps/windows/native/bridge/cuda_neighbor_matcher.cu` 二维距离矩阵、双向 warp top9、第 9 名边界、保序并列、显存工作区复用、取消/异常所有权、有界队列等待、请求级失败发布和实际发射计数；测试阶段钩子仅在 `PICKPICK_CUDA_NEIGHBOR_CHECK` 独立构建启用。
- 文档：`docs/plan/windowsLumixRawSimilarity.md` 补充审核去向与实施记录；本报告；保留既有离线说明并更新 `apps/windows/README.md` 与 `third_party/windows/README.md` 中的 NASM SIMD、TLS 修订及 LibRaw 0.22.3 信息。未修改暂存区。

## 2. 构建与依赖身份

| 检查 | 命令 | 结果 | 日志 |
| --- | --- | --- | --- |
| 依赖复跑校验 | `scripts/windows/bootstrap.ps1 -Offline` | 退出码 0，历史配方 `6A505A35B5987B089A3A`，见第 10 节 | `.tmp/lumixCheck/accept/bootstrapVerify.log` |
| Release 构建 | `scripts/windows/build.ps1 -Configuration Release` | exit 0 | `buildRelease2.log` |
| Release 验证 | `scripts/windows/verify.ps1 -Configuration Release` | exit 0；clustering/rawDevelop/abi/folder 全通过 | `verifyRelease2.log` |
| Debug 构建 | `scripts/windows/build.ps1 -Configuration Debug` | exit 0 | `buildDebug.log` |
| Debug 验证 | `scripts/windows/verify.ps1 -Configuration Debug` | exit 0；clustering/rawDevelop/abi/folder 全通过 | `verifyDebug.log` |

- 第 2 至 9 节的历史验收使用 `.build/windows/x64/deps/14.44.35207-6A505A35B5987B089A3A`。`recipe.txt` 记录 `6A505A35B5987B089A3A`、`JPEG 3.1.2 NASM SIMD MSVC TLS`、`NASM version 3.01 compiled on Oct 17 2026`。旧目录 `14.44.35207-55AD29CD2EBE7FC99FEC` 保留。提交 `567d2d1` 和修复工作树的实算配方见第 10 节。
- `LibRaw-0.22.3.tar.gz`：612,705 字节，SHA-256 `7edf96c5b70cff88980a02ab0fc8af125cb6a4a377985573c654439d9d02355c`；与 `.tmp/lumixCheck/LibRaw-0.22.3-gh.tar.gz` 一致，包根 `LibRaw-0.22.3/`；无 `gh` 的 97,893 字节截断件未使用。
- 生成头：`jconfig.h` 含 `LIBJPEG_TURBO_VERSION_NUMBER 3001002`、`WITH_SIMD 1`；`jconfigint.h` 含 `THREAD_LOCAL __declspec(thread)`。`libjpeg-turbo.lib` 成员包含 `simd.dir/x86_64/jsimd.c.obj`、`jsimdcpu.asm.obj`、SSE2/AVX2 汇编目标。桥接 DLL 与 Rust 静态消费者均通过新配方构建；Cargo Release/Debug 目录中的 `pickpick_bridge.dll` 与原生目录摘要一致（当前 Release `ec5b95d55b4e5fe3f618558ee05f211153f139fd3c87dc56ece440d63d756ffb`）。
- `rawDevelopCheck` 输出：`LibRaw 0.22.3-Release runtime 5635 headers 5635`，`CUDA 最大绝对误差 0`，全部通过。
- Release `verifyRelease2.log` 中 `abiCheck` 记录 `近邻检查走 CUDA NVIDIA GeForce RTX 4060 Ti`；`folderCheck` 匹配器为 CUDA。未执行 `-ShellCopies`。

## 3. RAW 正确性证据

| 检查 | 结果 | 日志/工件 |
| --- | --- | --- |
| 两个固定样本长边 0/2048/1280/320/768 | `P1001264.RW2` 横拍源 6000×4000，`P1001253.RW2` 竖拍源 4000×6000；实际后端 0/1 与请求一致；CPU/CUDA 最大 RGBA 差 ≤1；与配对 JPG 灰度相关 0.9688/0.9745 左右 | `accept/rawNewFinal.log`，`acceptRawNewFinal-*.png` |
| 旧紫噪对照 | 旧 `before-P1001264.png` 与 `reference.jpg`/`rawpy.jpg` 相关 0.01237/0.02243；新图 0.96878/0.99571 | `accept/rawReferenceCompare.log` |
| 全库 484 张 CUDA 显影 768 | 成功 484，失败 0；相关 min/median/max = 0.95308/0.98959/0.99775；全部实际后端 cuda | `accept/allRawNewFinal.log` |
| 独立探针全库 484 张 | `panasonicC8_load_raw()` ×484，`identifyErrors=0`、`unpack=0`、`errors=0`、`rejected=0` | `accept/rawProbeAllNew.log` |
| 失败隔离（CPU/CUDA） | 截断 1 MiB、损坏 IO、800 MiB 额度超限、非 RAW：code 1，`out=None`、宽高/源尺寸 0、`out_path=-1`、error 非空；额度样本文案含 1280 | `accept/rawFailure.log` |
| 旧依赖回退 | 当前 `raw_develop_cpu.cpp` 链接旧 LibRaw 0.21.4 可编译；拒绝原问题文件：错误计数 897,391 / 496,909 | `accept/rawOldCheck.log` |
| 真实分析来源入口 | `prepareFrame` 默认 JPG；强制 `rawDecode` 得到源 6000×4000、细节 1280×853；`winImageSource.fetch(rawDecode,1280)` 与 `developRawFile` 像素一致；CPU/CUDA 源显影最大差 1；JPG→RAW 预览→RAW 全幅→JPG 切换恢复一致；损坏 RAW 单独失败不污染后续有效来源，配对 JPG 时仍走 JPG | `accept/sourceCheck.log` |

## 4. JPEG SIMD 与方向证据

- 独立样本覆盖 37×23 与 23×37 奇数非方形 EXIF 1–8、`maxLongEdge=320`、内嵌预览容器方向 6/8、内嵌局部方向 8 覆盖容器 6、内嵌方向 1 覆盖容器 8。
- 新 SIMD 依赖与旧标量依赖分别构建的 `jpegCheck` 和 Rust `jpeg_decode.c` 检查程序：全部通过；两套日志 40 行哈希逐行一致（diff=0）；Rust 路径与桥接路径 16 个整幅方向输出哈希一致。
- 全新进程并发首次解码：桥接内部 `decodeJpeg` 12 线程、`winImageSource.fetch` 12 线程、Rust 路径 12 线程各重复 10 个新进程，全部 `RACE_OK`/`RUST_RACE_OK` 且哈希一致（`6722394105853357736`），无竞态失败。
- 日志：`accept/jpegOrientNew.log`、`jpegOrientOld.log`、`jpegRaceStress.log`、`rustJpegNew.log`、`rustJpegOld.log`、`rustJpegRace.log`。

## 5. CUDA 边界、取消与资源证据

独立检查构建命令（`nvcc` 增加 `-DPICKPICK_CUDA_NEIGHBOR_CHECK`，实际 GPU RTX 4060 Ti 8.9，`--fmad=false`）：

- 双向全部候选索引/平方距离与第 9 名边界逐位核对覆盖 0/1/2/7/8/9/10 行、块边界、非连续行距、不同尺寸、1200×1200、重复描述子与 8/9 并列、每行全非有限/部分非有限值。
- 超规格（60000×60000）、负数行、非法列数、行距溢出返回错误且不取消；空/单行空匹配成功且不发射内核；非法输入后匹配器仍可正常使用。
- 取消：预先取消、队列满等待取消（确认 `queueFull` 钩子命中且 `dispatches=0`）、排队任务取消、上传后/内核后/回读提交后阶段取消（发射计数 0/2/2，返回 `cancelled` 且不交付候选），每个阶段取消后同一匹配器复用成功。
- 6 路并发交错提交 72 组请求全部与参考一致、无跨任务污染；扩缩复用 5×7 → 200×120 → 1200×900 → 10×12 → 64×80 → 1200×1200 → 3×4 → 900×1100 全部一致；可控工作区额度 1024 字节触发失败、同匹配器保持停用、释放后新匹配器恢复；`cudaMemGetInfo` before/after 均为 7,298,355,200 字节。
- 比值阈值与评估器一致性：`ratioCheck` 在真实 CUDA 上比较 0.70/0.775/0.779/0.78/0.781/0.785/0.80 比值边界、有限基准与含 NaN 描述子；CPU/CUDA `pairEvidence` 全部字段一致，比值边界改变匹配数（2→1），非有限输入整体回退 CPU（`fallbackPairs=1`、`fallbackRows=4`）。日志 `accept/ratioCheck.log`。
- 日志：`accept/cudaCheck.log`；脚本 `accept/compileCudaCheck.ps1`、`cudaCheck.cpp`、`compileRatioCheck.ps1`、`ratioCheck.cpp`。

## 6. 完整结果、逐对 trace 与性能

六个完整分析结果（同 KPP1 清单摘要 `cc37c79f...2a0826397`，484 张）：

| 运行 | DLL/依赖 | 结果 | 照片 484 | 候选计划 | 计划至结束 | 总耗时 | 日志 |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- |
| 旧 auto | `before.dll` `7c960fd3...` / 旧依赖 | 72 组/267 正常/0 失败 | 73.78 s（既有） | 74.749 s | 36.16 s | 110.908 s | `.tmp/lumixCheck/before.log` |
| 旧 auto 复测 | 同上 | 同上 | 72.40 s | 73.325 s | 35.97 s | 109.292 s | `accept/oldAuto.log` |
| 旧 CPU | 同上 | 同上 | 112.55 s | 113.465 s | 11.79 s | 125.251 s | `accept/oldCpu.log` |
| 旧 CUDA | 同上 | 同上 | 72.79 s | 73.747 s | 36.04 s | 109.788 s | `accept/oldCuda.log` |
| 新 auto | 新 DLL `ec5b95d5...` / 新依赖 | 同上 | 52.45 s | 53.402 s | 6.09 s | 59.487 s | `accept/newAuto.log` |
| 新 CUDA | 同上 | 同上 | 52.49 s | 53.384 s | 5.89 s | 59.276 s | `accept/newCuda.log` |
| 新 CPU | 同上 | 同上 | 52.58 s | 53.511 s | 11.60 s | 65.110 s | `accept/newCpu.log` |

- 新 auto 达到计划阶段目标：照片完成 52.45 s ≤ 55.34 s，候选计划至结束 6.09 s ≤ 18.08 s；总耗时相对既有旧基线 110.908 s 下降约 46.4%。
- 六个 `*-complete.json` 的业务字段全部一致：清单摘要/库 ID/结果码/信息/五类指纹/日期键/时间回退/比较计数/组 ID/有序成员/最低分对及分数/正常成员/失败/484 张照片摘要；最低分量化差 0.0。`accept/compareComplete.log` 输出 `全部一致`。
- `pairTrace`：旧基线重编译重跑 `acceptFrozenOldAuto.tsv` 与既有 `frozenOldAuto.tsv` 6,720 行除 `T` 计时外逐行相同（旧工件完整可用）；新 auto 与新 CPU trace 各 2,946 条 `E` 逐对证据、2,946 条 `M` 去重匹配序列、484 `P`、72 `G`、267 `N` 与旧 auto 逐 key 完全一致；新 auto `B` 行诊断 `gpuPairs=2946`、`fallbackPairs=0`、`commandBuffers=2946`、`dispatches=5892`，后端 `auto→cuda`、版本 `cuda-l2-topk8-v2`；新 CPU `B` 行后端 `cpu`。`accept/compareTrace.log` 两段均 `一致`。
- 特征与候选未被修改：关键点分位 `[109, 503.75, 761.5, 1198.5, 1200]`、121 张达到 1200；116,886 可能对、2,946 实际比较、113,940 跳过、72 组、267 正常、0 照片/比较失败。

## 7. 未覆盖与移交事项

1. 真实 CR2 原片缺样：本轮未验证真实 CR2 解包回归；现有 `abiCheck` 的 CR2 仅验证内嵌预览容器。
2. 交互式窗口：主会话复查了生产 `Shell` 的 JPG→RAW→JPG、RAW 失败清空像素及直方图、重试与旋转状态（见第 9 节）；实际桌面窗口逐状态截图未重新执行。
3. 主会话已独立复核真实生产扫描入口、全库 RAW、整库计时与 `-Stage` 分发构建（见第 9 节）；未执行 `-ShellCopies` 与真实回收/移动。
4. 真实 GPU 硬件故障无法稳定制造：已用可控额度失败与阶段钩子覆盖失败/取消清理路径；未覆盖真实驱动/硬件故障。
5. `.tmp/lumixCheck/accept/corrupt/` 下的本轮临时样本（含 800 MiB `quota_800m.rw2`、截断/损坏/杂项文件）及早期未使用的 `corrupt_mid.rw2`/`probe_mut.rw2` 已按用户确认在验收后清理。

## 8. 实施阶段检查脚本与日志（已清理）

以下为实施阶段曾使用的临时路径，验收后已按用户确认清理；具体结果保存在本报告。

- 脚本：`.tmp/lumixCheck/accept/{bench,jpegCheck,rustJpegCheck,cudaCheck,ratioCheck,sourceCheck,rawOldCheck}.cpp`、`{makeFixtures,rawFailureCheck,compareComplete,compareTrace}.py`、`{compileBench,compileJpegCheck,compileRustJpegCheck,compileCudaCheck,compileRatioCheck,compileSourceCheck}.ps1`。
- 关键脚本工具：`.tmp/lumixCheck/measure.py`、`compileAfter.ps1`、`runTrace.ps1`（既有共享工具未破坏；本轮新工具在 `accept/` 子目录且工件独立命名）。
- 结果：`acceptOld{Cpu,Cuda,Auto}-484-complete.json`、`acceptNew{Cpu,Cuda,Auto}-484-complete.json`、`frozenOldAuto.tsv`、`acceptFrozenOldAuto.tsv`、`acceptNewTraceAuto.tsv`、`acceptNewTraceCpu.tsv`、`acceptRawNewFinal-*.png`、`accept/` 下全部 `*.log`。

## 9. 主会话独立验收

本节的整库性能、RAW 和暂存包记录使用历史配方 `6A505A35B5987B089A3A`。后续复验见[Windows 缺陷验收报告](windowsIssueAcceptance.md)。

独立验收由主会话在修复交付后重新执行，脚本和原始日志在验收时位于 `.tmp/acceptanceLumix/`，验收后已按用户确认清理。

| 项目 | 结果 |
| --- | --- |
| 依赖与构建 | `bootstrap.ps1 -Offline` exit 0，旧验收产物安装目录 `14.44.35207-6A505A35B5987B089A3A`（归属见第 10 节）；Release、Debug 各自 `build.ps1` 与 `verify.ps1` 均 exit 0；`clusteringCheck`、`rawDevelopCheck`、`abiCheck`、`folderCheck` 全部通过，CUDA 对照为实际 RTX 4060 Ti。Release DLL `ec5b95d5…456ffb`，Debug `44fee82d…dd343f`。 |
| 固定 RAW 横竖样张 | 独立调用当前 Release DLL，长边 0、2048、1280、320、768：`P1001264.RW2` 源尺寸 6000×4000，`P1001253.RW2` 源尺寸 4000×6000；方向与配对 JPG 一致；CPU/CUDA 实际后端与请求一致，最大 RGBA 差 0–1；与配对 JPG 灰度相关约 0.968–0.975。已目视核对横拍餐盘和竖拍人像。 |
| 全库 RAW | 484 张 RW2 均以 `PICKPICK_RAW=cuda` 走实际 CUDA，成功 484、失败 0；与配对 JPG 灰度相关最小/中位/最大为 0.95308 / 0.98959 / 0.99775。 |
| CUDA 与阈值检查 | 当前源码重新编译的 `cudaCheck` 与 `ratioCheck` 在真实 GPU 上 exit 0；边界、第 9 名、并列、非有限值、取消阶段、并发、扩缩复用、可控制额度失败均通过；`cudaCheck` 前后显存均可读回 7,304,384,512 字节；比值 0.70–0.80 边界及 NaN 回退对照一致。 |
| 逐对证据与匹配序列 | 独立脚本核对冻结旧基线、当前 `auto` 与当前 `cpu` trace：各 2,946 条 `E` 逐对证据和 2,946 条 `M` 去重匹配序列逐键相同，484 `P`、72 `G`、267 `N` 相同；当前 `auto` 诊断 `gpuPairs=2946`、`fallbackPairs=0`、`commandBuffers=2946`、`dispatches=5892`。 |
| 生产 Rust 扫描与分析 | 独立探针调用真实 `pickpick_platform::scan_directory` 和 `pickpick_ffi::start_analysis`/`snapshot`：只读扫描 484 张、484 对、968 文件、484 张 RAW 拍摄时间、警告 0，耗时 0.109940 秒；原生分析（auto）59.715384 秒；日期、分组、最低分对、照片数、关键点数、比较计数及指纹与同清单桥接结果一致。 |
| 生产 UI 会话 | 对隔离副本运行生产 `Shell`：JPG 原图 6000×4000 与直方图成功；旋转 90° 后切 RAW 得到实际显影 2048×1365、直方图存在、旋转仍为 90°，与 JPG 像素相关 0.94273；切回 JPG 后像素与首次 JPG 逐字节相同。配对损坏 RAW 切 RAW 失败并清空 RGBA、尺寸、直方图，错误以“无法显影此 RAW 原图”开头且不含“内嵌”，重试仍失败，切回 JPG 完整恢复。 |

### 整库性能独立计时

同机、同固定 KPP1 清单（摘要 `cc37c79f…82a6397`）、Release、同配置（`hybrid`、默认 8/6 线程）；无其他重负载并行。阶段按进度回调口径：照片完成（484）到候选计划上报，候选计划上报到结束。

| 运行 | DLL | 照片 484 | 候选计划上报 | 计划至结束 | 总耗时 |
| --- | --- | ---: | ---: | ---: | ---: |
| 原始旧基线 `before.log` | 旧 DLL | 73.782 秒 | 74.749 秒 | 36.159 秒 | 110.908 秒 |
| 原始旧基线 `warm.log` | 旧 DLL | 73.395 秒 | 74.387 秒 | 36.093 秒 | 110.481 秒 |
| 独立旧版 `pAcceptOldAuto1` | 旧 DLL `7c960fd3…2dbfdb` | 72.585 秒 | 73.535 秒 | 35.956 秒 | 109.491 秒 |
| 新 auto 第 1 轮 `pAcceptNewAuto1` | 新 DLL | 52.905 秒 | 53.835 秒 | 6.175 秒 | 60.010 秒 |
| 新 auto 第 2 轮 `pAcceptNewAuto2` | 新 DLL | 52.668 秒 | 53.596 秒 | 6.210 秒 | 59.806 秒 |
| 新 CUDA `pAcceptNewCuda` | 新 DLL | 52.746 秒 | 53.681 秒 | 6.193 秒 | 59.874 秒 |
| 新 CPU `pAcceptNewCpu` | 新 DLL | 53.318 秒 | 54.246 秒 | 11.693 秒 | 65.939 秒 |
| 新暂存包 `pAcceptStageAuto` | 暂存 DLL | 52.850 秒 | 53.801 秒 | 6.448 秒 | 60.249 秒 |

独立旧版复测为 109.491 秒，新 auto 两轮为 60.010 / 59.806 秒，下降约 45.2%–45.4%；相对原始旧基线 110.908 秒下降约 45.9%–46.1%。照片完成 52.7–52.9 秒和计划至结束 6.2 秒达到原定阶段目标 55.34 / 18.08 秒。旧/新及 CPU/CUDA/暂存共六份完整结果的业务字段逐项相同，最低分量化差 0.0；484 张、116,886 可能对、2,946 实际比较、113,940 跳过、72 相似组、267 正常、0 失败及五类指纹保持一致。独立结果文件：`pAcceptOldAuto1/NewAuto1/NewAuto2/NewCuda/NewCpu/StageAuto-484-complete.json`。

### 独立暂存包与剩余边界

- 使用新构建根 `.build/lumixStageRoot`、显式复用新依赖执行 Release `build.ps1 -Stage`，新暂存包位于 `.build/lumixStageRoot/windows/x64/stage/1.0.0/`；`verify.ps1` exit 0，`MANIFEST.sha256` 8 项摘要全部匹配，暂存桥接 DLL `2435110c…3d1d46` 与独立构建根一致。旧 `.build/windows/x64/stage/1.0.0/` 已按用户确认清理。暂存 DLL 的完整 auto 实测 60.249 秒，业务结果与源码构建一致。
- 本次历史验收缺少实际 CR2 相机原片。后续已对三份真实 Canon 样本复验，见[问题 #9 的记录](windowsIssueAcceptance.md)。桌面窗口逐状态截图、真实 GPU 硬件故障与真实回收或移动未复测。原片、保护目录和恢复索引保持不变。
- 独立验收阶段曾生成以下临时脚本与结果（已按用户确认清理，本报告保留实测汇总）：`.tmp/acceptanceLumix/{compareResults.py,traceCheck.py,runRustProbe.ps1,runUiProbe.ps1,runPerf2.ps1}`、`rustProbe.tsv`、`rawSample.log`、`allRaw.log`、`uiProbe.out.log`、`cudaCheck.out.log`、`ratioCheck.out.log`、`stageVerify.out.log` 及 `perf-*.log`。

## 10. 依赖配方归属与复验

`environment.ps1` 取 `third_party/windows/sources.sha256` 的 SHA-256 前 12 位与 `scripts/windows/bootstrap.ps1` 的 SHA-256 前 8 位拼接为配方。四次计算的前 12 位均为 `6A505A35B598`。下表将已有产物和两次独立冷构建分开记录。

| 版本 | 配方 | 复验结果 |
| --- | --- | --- |
| 本报告第 2 至 9 节的历史安装 | `6A505A35B5987B089A3A` | 留存于 `.build/windows/x64/deps/`，新脚本拒绝复用 |
| 问题提交 `567d2d1` | `6A505A35B5985EF77CAB` | 使用该提交的脚本在 `.build/issueBase` 完成离线构建和 Release 验证，新脚本拒绝复用 |
| 路径修复中间版本 | `6A505A35B5983F5BC517` | 未通过含方括号的 OpenCV 构建，新脚本拒绝复用 |
| 13 项修复合并后的工作树 | `6A505A35B59815E7E2B3` | 默认安装根为 `.build/issueVerified/windows/x64/deps/14.44.35207-6A505A35B59815E7E2B3`，另在 `.build/irCold/case [1]` 独立冷构建，每个根核对 342 项摘要 |

路径修复保留严格的配方核验。OpenCV 的源码发现与安装后加载配置均涉及 `GLOB`。当依赖路径含方括号时，源码和编译目录位于普通构建根的 `deps-staging/` 下，安装目录保留指定路径。安装后校验模板，精确加载 `OpenCVModules-release.cmake`，再生成安装清单。

合并版的 Release 暂存、Debug 构建及两套 `verify.ps1` 均通过。完整命令、产物摘要、478 对照片的回归结果与三份真实 CR2 的复验见[独立验收报告](windowsIssueAcceptance.md)。
