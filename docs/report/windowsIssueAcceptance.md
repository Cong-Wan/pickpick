<!--
version: 1.0
author: wilbur
decription: Windows 第 1 至 13 号缺陷的整合验收、复现命令与实测结果
-->
# Windows 第 1 至 13 号缺陷验收记录

2026-12-30 至 31 日，在 `fix/windows-lumix-raw-similarity` 分支上，以 `567d2d1a3a3cff57181fa15e6056d361e46704f4` 为对照。13 项均通过合并工作树的对应验收。六个工作树的职责和每项复现步骤见[修复方案目录](../plan/windowsIssues/README.md)。本次没有创建提交、推送或改动 GitHub 问题状态。

## 1. 逐项结果

| 问题与方案 | 基准现象 | 合并版结果 |
| --- | --- | --- |
| [#1 RW2 条带](../plan/windowsIssues/issue01.md) | 重叠条带仍交付 185848 个黑像素，完整显影产生 210 个特征点 | CPU 和 CUDA 均在解包前拒绝重叠与缺口。显示码 1，强制显影分析码 5，失败 1 张。合法换序与原图逐字节一致 |
| [#2 截断 JPEG](../plan/windowsIssues/issue02.md) | 残缺 JPG 和预览分别取得 82、27 个特征点，两种场景均漏组 | 分别回退到内嵌预览和完整显影，都恢复成 1 个相似组。显式 JPG 显示失败后清空图像和直方图 |
| [#3 厂商裁切](../plan/windowsIssues/issue03.md) | 4×4000 和 4×4 的源图都得到 0 个特征点 | 两者都回退至 6008×4008，取得 324 个特征点。合法 16∶9 仍为 6000×3376 |
| [#4 尾分隔符](../plan/windowsIssues/issue04.md) | `opencv` 被截成 `pencv` | 三个脚本入口分别接受无尾分隔符、末尾 `\` 及末尾 `/`，缺失摘要时完整报告相对路径 |
| [#5 配方归属](../plan/windowsIssues/issue05.md) | 历史安装与 `567d2d1` 实算摘要不同 | 区分历史、问题提交、中间修复和最终配方。新建两个独立安装，分别通过 342 项核验，三个旧配方均被拒绝 |
| [#6 RAW 配置](../plan/windowsIssues/issue06.md) | 显示码 1，分析码 5，混合图库出现部分结果 | 需要完整显影时两个入口均返回 2，无可读快照。合格 JPG 和预览仍可单独完成分析 |
| [#7 渐进 JPEG](../plan/windowsIssues/issue07.md) | 大图单路和中图双路分别达到 1378.45、1378.79 MiB | 超额大图在启动解压前被拒绝。中图两路均成功，原生直接读取峰值 689.95 MiB，完整分析 991.79 MiB |
| [#8 CUDA 少行输入](../plan/windowsIssues/issue08.md) | 一侧 1 行时可跳过对侧列数、行距和额度检查 | 在同一实际 CUDA 实例上拒绝 36 组非法组合，均无内核发射。合法 0、1、2 行恢复请求分别发射 0、0、2 次 |
| [#9 CR2 预览](../plan/windowsIssues/issue09.md) | 两份样本分析失败，5D 错用完整显影 | 三份原样本在 CPU、CUDA 和生产 Shell 中均取 `rawPreview`，各 1200 个特征点，0 失败 |
| [#10 白平衡](../plan/windowsIssues/issue10.md) | 缺绿样本交付 341097 个纯蓝像素 | 缺绿、缺蓝均明确报白平衡错误，无像素残留。正常三色样本允许第四项为零 |
| [#11 方括号目录](../plan/windowsIssues/issue11.md) | 误读邻居清单，带额外文件的安装也能通过 | 真实 `case [1]` 冷构建通过。错误邻居不干扰有效安装，有效邻居也无法掩盖目标清单缺项、额外文件及隐藏文件 |
| [#12 诊断编码](../plan/windowsIssues/issue12.md) | 隐藏设备时 CUDA 诊断在字节偏移 5 处无法按 UTF-8 解码 | 公开 ABI、命令输出、静态库和暂存 DLL 校验通过。含中文、emoji 的未知选项保留完整回退提示 |
| [#13 解码并发](../plan/windowsIssues/issue13.md) | RAW 显示后 1.04 秒启动 JPEG 分析，峰值 1438.31 MiB | 相同时序为 923.00 MiB。反向启动、同请求、失败后重试均通过 |

## 2. 环境与构建复现

Windows 10 x64，PowerShell 5.1，MSVC 14.44.35207，CUDA Toolkit 13.5，RTX 4060 Ti，NASM 3.01，LibRaw 0.22.3，OpenCV 4.14.0，libjpeg-turbo 3.1.2 SIMD。使用仓库固定离线源包、真实生产库与独立可执行程序。下列命令从仓库根运行，首次复现使用新目录，第二次 `bootstrap` 核验同一安装。

```powershell
$buildRoot = '.build/issueVerified'
& ./scripts/windows/bootstrap.ps1 -Offline -BuildRoot $buildRoot
& ./scripts/windows/bootstrap.ps1 -Offline -BuildRoot $buildRoot
& ./scripts/windows/build.ps1 -BuildRoot $buildRoot -Configuration Release -Stage
& ./scripts/windows/verify.ps1 -BuildRoot $buildRoot -Configuration Release
& ./scripts/windows/build.ps1 -BuildRoot $buildRoot -Configuration Debug
& ./scripts/windows/verify.ps1 -BuildRoot $buildRoot -Configuration Debug
```

两种配置均通过 `clusteringCheck`、`rawDevelopCheck`、`abiCheck` 和 `folderCheck`。LibRaw 静态库与头文件版本号均为 5635，构造的 Bayer 对照在 CUDA 上最大通道差为 0。原生检查中故意截断的 JPEG 会触发 libjpeg 的 `Premature end of JPEG file` 警告。构建保留了基准已有的编译器警告，包括 MSVC 对 `setjmp` 的可移植性提示。C++ 解码器把像素和解压状态放在跳转函数的外层，失败仍经过析构。

`third_party/windows/sources.sha256` 和 `scripts/windows/bootstrap.ps1` 均为 LF。按前者 SHA-256 前 12 位与后者前 8 位计算，最终配方为 `6A505A35B59815E7E2B3`。默认安装根为 `.build/issueVerified/windows/x64/deps/14.44.35207-6A505A35B59815E7E2B3`。`recipe.txt` 前三行依次为该配方、`JPEG 3.1.2 NASM SIMD MSVC TLS`、`NASM version 3.01 compiled on Oct 17 2026`。

| 文件 | SHA-256 |
| --- | --- |
| `bootstrap.ps1` | `15E7E2B369A622E3B8FB29C87AE35B875174C72424957C7A3FEB15760ED1AD3F` |
| 默认安装的 `installed.sha256` | `95E0B07BDBDCC7A028949E907424EAA22F97689284F526D9389BE198D8E983DA` |
| `567d2d1` 独立重建的 Release DLL | `C353322077EF0ABE83A7EC1FA20766683BD2EF0C48B898473CCDFBC5570A4358` |
| 合并版 Release DLL | `5F5EF7E9C04A1BC08870FC65EC8851973A7952784C1E33F3F166884039224450` |
| 合并版 Debug DLL | `B3884470F91050E4F87563971CBE7EFB1D05BB6BF79C940C3819728DFDD0A8AE` |
| 最终暂存包 `pickpick.exe` | `95646B58E309414F811485247F24609EEF96CD67A4ECF43F6B71C1EC91852183` |

两种配置的原生与 Cargo 目录 DLL 摘要分别一致。首次 `-Stage` 输出保留在 `.build/issueVerified/windows/x64/stage/1.0.0/`。整理 C 解码器内部命名后，重新构建并验证两种配置，用同一打包脚本将最终应用输出到 `.build/issueVerified/windows/x64/stageFinal/1.0.0/`，通过 `checkLayout.cmake`。两次 `MANIFEST.sha256` 各 8 条，逐一复算均匹配。仅 `pickpick.exe` 的摘要变化，最终 EXE 和桥接 DLL 与 Cargo Release 目录逐字节一致。历史记录与各配方归属见[原报告第 10 节](windowsLumixRawSimilarityAcceptance.md)。

### 路径与清单检查

```powershell
$buildRoot = '.build/irCold'
$dependencyRoot = '.build/irCold/case [1]/'
& ./scripts/windows/bootstrap.ps1 -Offline -BuildRoot $buildRoot -DependencyRoot $dependencyRoot
& ./scripts/windows/bootstrap.ps1 -Offline -BuildRoot $buildRoot -DependencyRoot $dependencyRoot
& ./scripts/windows/build.ps1 -Configuration Release -BuildRoot $buildRoot -DependencyRoot $dependencyRoot
& ./scripts/windows/verify.ps1 -Configuration Release -BuildRoot $buildRoot -DependencyRoot $dependencyRoot
```

冷构建、复用和原生验证均成功。含方括号的依赖根使用无模式字符的 `BuildRoot` 放置 OpenCV 源码和编译目录，安装保留指定路径。两套安装各有 342 个唯一相对路径，按各自清单复算全部通过。

另用 `test space[1]` 与相邻的 `test space1` 在隔离副本检查 54 次独立 PowerShell 进程。10 次合法调用返回 0，44 次异常调用返回 1，逐项比对错误原因。

- 无邻居、错误邻居、有效邻居分别组合无尾分隔符、尾 `\`、尾 `/`，三个入口均通过。重复尾分隔符也能复用。
- 删除记录的副本在三种写法下均报告 `Missing dependency checksum: opencv-4.14.0-msvc\LICENSE`。缺清单、空清单、重复行、`.`、`..`、绝对路径、清单多列非组件文件、普通或隐藏额外文件、摘要错误均被拒绝。
- `6A505A35B5987B089A3A`、`6A505A35B5985EF77CAB` 和 `6A505A35B5983F5BC517` 在三个入口均返回 `Dependency recipe mismatch`。卷根和 UNC 共享根的 6 个字符串用例均保留 `jpeg\jconfig.h`，未连接网络共享。

## 3. RAW、JPEG 与生产会话

对 `D:/LUMIX_Backup/111` 只读扫描，损坏输入全部由隔离副本生成。横拍 `P1001264.RW2` 与竖拍 `P1001253.RW2` 的实际显影后端分别核对为 CPU 0、CUDA 1。长边 0、320、768、1280、2048 的方向正确，透明度均为 255，最大 RGB 通道差 1。原片 768 输出的纯黑、纯蓝、纯绿计数均为 0。正常横拍完整显影源 6000×4000，323 个特征点。

- 条带先检查边界和高度，再检查相互重叠和总覆盖宽度。有效换序副本与正常副本的 768 输出相同。重叠、缺口和无效白平衡均返回空指针、四个零尺寸、`out_path=-1`。需要完整显影的混合清单保留正常 JPG，损坏 RAW 单独记失败。只保留预览时仍可用预览参与分析。
- 可选裁切各边至少保留有效区对应边的 1/4，长短边比最多 3∶1。该值为本次工程取值。4×4000、4×4、越界、4∶1 等均回退到有效区，前两者的 Shell 显示为 2048×1366。1∶1、2∶1、4∶3、16∶9、65∶24 和相位正确的偏移裁切均保留。奇数起点样本经 LibRaw 校正后得到 5998×4000，按校正后的坐标验收。
- 白平衡校验使用 LibRaw 最终给出的整组系数。缺绿、缺蓝、异常微小绿值和竖拍缺绿副本均拒绝。红色标签为零的样本由 LibRaw 取得完整替代组，仍能正常显影。三色第四项为零、非有限系数和负值另由 `rawDevelopCheck` 覆盖。

| 输入 | 分析来源 | 特征点 | 与同次拍摄的完整 JPG 比较 |
| --- | --- | ---: | --- |
| 完整 JPG 加 RW2 | `jpeg` | 639 | 同组，1.000000 |
| JPG 保留前 1/4，另含手工补 EOI 的对照 | `rawPreview`，1920×1280 | 645 | 两种均同组，1.000000 |
| 内嵌预览截断或缺失 | `rawDecode`，6000×4000 | 323 | 两种均同组，0.944132 |
| 仅残缺 JPG | 无 | 0 | 失败 1 张，Shell 进入失败页 |

C 与 C++ 解码器均拒绝提前耗尽和扫描中断。JFIF 版本警告、EXIF 前的无害填充、EOI 后的尾部填充均放行，完整图在两个入口的全尺寸 RGB 逐字节一致。生产 Shell 中从损坏 JPG 切换到 RAW 得到 2048×1365，切回及重试后尺寸为零，无像素、无直方图。

`PICKPICK_RAW=bad` 时，单张无预览 RAW、混合清单及 8 张强制显影清单均返回码 2，日期数为 0。Shell 失败页显示变量名、实际值与允许值。仅 JPG 或合格内嵌预览时仍成功。另用 6 组 ASCII、中文、emoji 及混合值逐一核对 1 至 64、511、512 字节缓冲，共 396 次。全部保留最长合法 UTF-8 前缀、终止零和缓冲区边界。

### 三份真实 Canon 样本

[文件出处、长度与 Git 对象 ID](../plan/windowsIssues/issue09.md)均已复核。40D sRAW 与 `M0054341_01_00005.cr2` 使用 1936×1288，5D Mark II 使用 5616×3744。40D 从偏移 49416 独立提取的 481778 字节 IFD0 JPEG 与原 CR2 预览的摘要一致，分数 1.000000。显式 RAW 显示仍要求真实显影，40D sRAW 和损坏的 M005 保持失败，5D 返回 5634×3752 的显影源。

CR2 最多遍历 8 个目录，每段检查前 1 MiB 的头部，排除 RAW IFD 和无损 SOF3。按长边、面积、压缩长度依次排序，解码失败继续下一个候选。另验收大候选截断、超额、字节数较大的缩略图、目录环、大小端、方向覆盖和仅无效候选。1599×1599 与 1801×1201 同时存在时，选择满足 1600 长边门槛的后者。

## 4. 进程内存与 CUDA

每组内存用例启用独立进程，记录 `PeakPagefileUsage` 减入口前 `PrivateUsage`，按 1048576 字节换算 MiB。原生直接读取固定 `cv::setNumThreads(1)`、交付长边 1280。完整分析使用 KPP1、CPU 匹配器。表内数值依次为单路和双路峰值增量。

| 输入 | 直接调用 `fetch`，MiB | 完整分析，MiB | 结果 |
| --- | --- | --- | --- |
| 16000×10000 顺序 4∶4∶4 | 466.86 / 933.68 | 467.00 / 933.75 | 无转置时允许两路 |
| 16000×10000 渐进 4∶4∶4 | 1.89 / 3.72 | 2.11 / 2.13 | 拒绝超额请求，有合格 RW2 预览时回退成功 |
| 10000×8000 顺序 4∶4∶4 | 235.94 / 471.43 | 302.62 / 600.57 | 两路成功 |
| 10000×8000 渐进 4∶4∶4 | 689.29 / 689.95 | 689.51 / 991.79 | 先释放 640 MiB 许可，再独占解码 |
| 16000×10000 渐进 4∶2∶0 | 918.89 / 919.31 | 单路 919.08 | 按分量计算后可解码 |

1801×1201 奇数尺寸的渐进 4∶2∶0 与 4∶4∶4 双路均成功。同一 DLL 中，RAW 显示、RAW 分析和 JPEG 分析共享 1280 MiB。RAW 显示单项 515.84 MiB，带 EXIF 6 的顺序 JPEG 分析单项 922.14 MiB。串行 922.85 MiB，显示先行 0.60 秒和 1.04 秒各为 923.06、923.00 MiB，分析先行 0.10 秒为 922.27 MiB，同一清单含两种来源为 922.20 MiB。依次制造无效配置、坏条带和超额 JPEG 后，下一次合法显示及分析成功，峰值 922.70 MiB。

直接链接 `pickpickCudaNeighbor.lib`，将 0、1、2 行与非法列数、短行距、空指针、溢出行距、负行数、120000 行超额视图双向组合。36 组均失败且未分配候选数组，同一实例可复用。`abiCheck` 另核对真实 CUDA 与 CPU 参考值、发射前取消及隐藏设备的小容量错误缓冲。

在新进程中设置 `CUDA_VISIBLE_DEVICES=-1`，`auto` 和 `cuda` 都回退 CPU，`folderCheck` 仍生成 1 组。取消隐藏后实际选择 RTX 4060 Ti。中文未知值、大小写与空白、超长值分别验证 ABI 和命令输出。CUDA 静态库和两份 Release DLL 中的设备枚举、驱动缺失、非法描述子提示均为 UTF-8。

## 5. 整库对照与检查范围

通过实际 Rust `Shell` 导入 478 对 JPG/RW2，将 `PICKPICK_PROTECT_INDEX` 指向独立空路径。对照版本、合并版和加载暂存 DLL 的进程均得到 68 个相似组、269 张普通照片、0 失败。共 114003 对，实比 2899 对，跳过 111104 对，无计算失败和诊断项。

| 产物 | 分析用时 | 运行条件 |
| --- | ---: | --- |
| `567d2d1` 重建版 | 67.928 秒 | 基准记录 |
| 合并版 Cargo Release | 94.814 秒 | 与构建及 RAW 显影等任务并行 |
| 合并版暂存 DLL（首次） | 57.480 秒 | 单独运行，核对进程实际加载的模块路径 |
| 最终暂存 DLL | 57.367 秒 | 单独运行，核对进程实际加载 `stageFinal/1.0.0` 模块 |

四次输出去除扫描和耗时行后，逐字节比较 478 份照片摘要、69 份组记录（含普通组）、有序成员、最低分和对应照片对、诊断与指纹。统一为 UTF-8 和 LF 后，`metadata=` 之后的文本 SHA-256 均为 `f1d28b86b0c597ea67c32e3f0515ce6ec07c386563e0c5238a3320211eb18e0f`。计时采用单次记录，运行负载不同。

478 张现场 RW2 另逐一强制 CUDA 显影，长边 768。横拍 178 张，源尺寸 6000×4000，竖拍 300 张，源尺寸 4000×6000，全部成功。现场原片均为双条带。三条带采用 `rawDevelopCheck` 内的倒序完整布局、重叠与缺口结构，尚无真实三条带相机原片。历史报告的 484 对照片保留原始统计。

界面检查覆盖生产 Shell 的导入、选择、切源、重试、分析和结果发布，没有执行桌面窗口截图、真实 GPU 硬件故障注入或文件回收。原片、历史安装、保护目录及恢复索引均保留。

## 6. 返修与本地证据

配置、CUDA、图像来源、依赖四组在独立验收中发现问题后，均交回原执行者修复。配置组补齐超长中文与小缓冲截断。CUDA 组修复隐藏设备和未知中文选项的编码。图像组修复按面积漏选合格预览、误拒扫描前填充以及重复读头。依赖组修复两处 CMake 模式匹配及清单越界。合并后共用环境变量读取、UTF-8 前缀、JPEG 预算与解码许可，再对正式产物复验。

本地证据保存在 `.tmp/issueReview/`，不纳入版本库。`baseCases.out`、`baseCanon.out`、`baseMemory.out` 和 `baseLibrary3.out` 对应对照版本。`releaseVerified.out`、`debugVerified.out`、`literalVerified.out`、`pathsReal.out` 和 `rebuild.out` 记录构建、路径复验及最后重建。`vRaw.out`、`vAllraw.out`、`vImages.out`、`vCanon.out`、`vPreview.out`、`vConfig.out`、`vShell.out`、`vShellBad.out`、`finalBudget.out`、`vMemory.out`、`finalDirect.out`、`vLibrary.out`、`stageMore.out`、`stageLibrary.out` 和 `stageFinalLibrary.out` 记录合并版验收。
