# 跨平台仓库迁移验收记录

[迁移方案 1.2](../plan/crossPlatformMigration.md) 的本机实施，基线 `refactor/project-layout@8d0b54b` 加未提交 P0。所有路径均相对 `pickpick-layout`。**Windows 本机离线构建、独立副本验收和暂存包启动通过。Apple Silicon 构建、真实 Git 稀疏检出及干净安装尚待验证。** 本轮没有暂存、提交、合并、推送、签名发布或清理。

## 阶段与文件边界

| 阶段 | 操作和本机证据 |
| --- | --- |
| M0 | `.tmp/layoutBaseline.sha256` 的 537 项源码文档和 6 项临时入口均匹配。基线含 14 个已修改 Windows 文件、`protect.rs` 和 4 份未跟踪文档。先编译 `.tmp/oldTool/debug/compat.exe` 并生成独立待放回记录。保留 [P0 原报告](windowsP0Acceptance.md) |
| M1 | 从脚本位置定位工作区。旧布局用显式依赖和 `.build/m1b` 离线构建 Release。全新配置暴露 DLL 目标缺 CUDA 架构和 PowerShell 5.1 对 UTF-8 Cargo 消息的解码问题，已复用近邻目标架构并显式采用 UTF-8。日志 `.tmp/m1d.log`、`.tmp/m1d.err` |
| M2 | `similarityCore` 的 55 项进入 `core/similarityCore`，`3rdPart/opencv` 的 262 项进入 `third_party/macOS/opencv`。两端显式提供 OpenCV 配置，核心 `pipelineCheck` 改用必填样本目录。`.build/m2b` 全新原生和 Cargo Release 构建及 `clusteringCheck` 通过 |
| M3 | 逐项移动 Cargo 两文件、crates、pack、README，再移动 native，共 73 项进入 `apps/windows`。调整 CMake、JPEG、LibRaw、Exiv2、CUDA、Cargo 产物与打包。Debug 保留调试符号，使用与静态依赖一致的 `/MD` 和 `_ITERATOR_DEBUG_LEVEL=0`。临时独立入口指向新路径 |
| M4 | Mac 工程、App 和 Checks 共 103 项进入 `apps/macOS`。重设两套配置和准备阶段，保留本机路径覆盖项、锁、配置分层、响应文件、相邻 Metal 资源查找与嵌入式 MSL。实机缺口见 V03 |
| M5 | [本地源包清单](../../third_party/windows/sources.sha256) 校验通过。按原缓存显式关闭 protobuf，解决首次安装中 OpenCV 导出未安装 `libprotobuf.lib` 的问题。关闭未使用的 ADE，OpenCV 下载日志仅有缓存路径。冷构建生成 341 项 `installed.sha256`。独立中文空格目录复用缓存 |
| M6 | 双平台 README、根导航、共享路径检查、版本化 staging、忽略与换行规则已落地。原目录只执行精确 `Move-Item`，未搬入 target、dist 或既有临时目录。空旧目录和各轮构建记录保留 |

### V01 文件清单

`.tmp/map6.tsv` 逐行列出基线摘要、旧路径、当前摘要和新路径。537 项中 493 项迁移路径，518 项字节完全相同，19 项命中以下变更白名单。另有 17 个新文件，正式文件合计 554 项，见 `.tmp/layoutFinal.sha256`。临时 6 项中仅 `.tmp/p0Acceptance/Cargo.toml` 和 `src/main.rs` 发生变化。`git diff --check` 通过，索引无变更。已移动文件此时在 Git 中显示为旧路径删除和新路径未跟踪。

- 根目录的 `.gitignore`、`README.md`、`AGENTS.md` 及 `docs/design/similarityIntegration.md`。
- `core/similarityCore` 的 `CMakeLists.txt`、`checks/pipelineCheck.mm`。
- `apps/macOS` 的 `pickpick.xcodeproj/project.pbxproj`、`pickpickApp/bridge/{CMakeLists.txt,buildCore.sh}`。
- `apps/windows` 的 `README.md`、`native/{CMakeLists.txt,cuda.cmake,raw.cmake,bridge/abi_check.cpp}`、`crates/{pickpick-ffi,pickpick-platform}/build.rs`、`crates/pickpick-platform/src/bin/trash_drill.rs`、`pack/{samples.txt,stage-package.ps1}`。
- 新文件是 `.gitattributes`、Mac README、9 个入口和辅助脚本、5 个依赖说明或摘要文件、本报告。`protect.rs` 和所有正式 P0 会话、保护、规则、UI 文件按迁移前工作区摘要保留。`trash_drill` 是独立演练入口。

Windows Cargo.lock SHA-256 为 `954F2F7AD0CA773A96E9AB54081AAC665B19ED345C0F25B6B2A61620C2716B03`。`vladK64V1.bin` 为 `55566927DD06B542330A46DF013FD67CE57439A18078AC684D39FE0323279BE1`。原索引 `buildCore.sh` 和 OpenCV 的 `setup_vars_opencv4.sh` 均为 `100755`。Windows `core.filemode=false`，新路径仍未入索引。日后获准暂存时必须复核两个文件的模式及重命名清单，确保纳入 `protect.rs`、方案、审查和报告。

## 验收矩阵

| 项目 | 结果与证据 |
| --- | --- |
| V02 检出 | 完整工作区通过。按方案在本树 `.build/view-windows`、`.build/view-macOS` 分别复制平台清单，未创建其他 Git 工作树。两套路径检查通过。Windows 视图在无 Mac 应用与 Mac OpenCV 的情况下离线构建 Release、暂存和运行原生检查。见 `.tmp/views.log`。这次目录副本验证不覆盖 Git cone 行为，合入后仍需两个独立克隆 |
| V03 macOS | `sh -n` 检查四个入口通过。两份 scheme XML、项目对象 ID、资源成员、Bundle ID、版本 2.3/4、arm64 和 14.0 设置一致。262 项 OpenCV 未变，17 个归档的 803 个 Mach-O 对象均为 arm64，最低 macOS 13.0。主机只生成 Unix Makefiles 和 File API 配置，使用 `clusteringCheck` 的真实 `linkLibs.rsp` 检查含空格构建路径和 18 项归档顺序。未在 Windows 链接 Mac 库。基线无预编译 `neighborSearch.metallib`，实机需验证后备 MSL、`link.txt`、锁、实际链接与两个 scheme 的 Debug/Release、签名、资源和预览 |
| V04 Windows | VS 2022 17.14.46，MSVC 14.44.35207、Windows SDK 10.0.26100.0、CUDA 13.5.79、CMake 4.4.4、Ninja 1.13.2、Rust/Cargo 1.101.0。Debug 和 Release 均构建静态桥、DLL、检查程序、六个 crate，锁定且离线。`clusteringCheck`、`abiCheck`、两张生成 JPEG 的 `folderCheck` 通过。RTX 4060 Ti CUDA 真实分析得到一组两张、错误码 0。另用 `PICKPICK_MATCHER=cpu` 对比同一混合样本。见 `.tmp/finalFull.log`、`.tmp/finalBuild.log`、`.tmp/cpu.log`，标准错误同名 `.err`。保留原生 JPEG 代码既有编译告警 |
| V05 图像 | `.tmp/benchAlbum` 只含两份 `large.jpg` 和一份 `sample.jpg` 的副本。两版日期均为 2026-12-28，`first` 和 `second` 同组，最低分 1。340×215 样本按预期分辨率不足，混合目录返回分析码 5。五项指纹为 `2.0.0`、`c156268f2bd0f2be`、`ae1a412120842a95`、`1abf8039c0886c22`、`2e9cc87514694bd8`。分别链接迁移前后 DLL 和 Rust 库，比较 EXIF 方向 1、6 的两种尺寸 RGB 和直方图，全部摘要一致，见 `.tmp/compare2.log`。配对、内嵌 RW2/CR2 预览有副本及 ABI 检查，完整相机 RAW 与跨平台结果仍待测 |
| V06 P0 | 隔离跨版本放回、真实 Shell 演练、独立会话和中断入口通过，详见下节。文件符号链接创建返回 1314。系统策略禁用、超限、回调丢失、实际并发替换、真实磁盘耗尽与断电未测 |
| V07 包 | 最终暂存包 `.build/验收 final/windows/x64/stage/0.1.0`。`MANIFEST.sha256` 8 项通过校验。EXE `D4B289637C67C98215359ED5CE27CEB57DB2212CD426C1DC32550FA0A7663C86`，DLL `E3633E8A28A8C700551083A696853D56C16BE06E58B0EA8F53DC8183B70CFF0D`。精简 PATH 后用独立空索引启动，窗口出现、同目录桥接 DLL 和 4 个 VC143 运行库加载并正常关闭，见 `.tmp/launchChecked.log`。已核 `dumpbin`、CUDA 导出、`/DELAYLOAD` 链接选项。PE 未列出 cudart 延迟导入项，RAW 路径还有显式 `LoadLibrary`。仅启动窗口未证明 CUDA 运行库加载来源。待测无开发工具的干净安装、无驱动、桌面 DPI、GPU 显示与鼠标交互。未发布 |
| V08 复现 | `.tmp/cold4.log` 是通过的源包冷构建。第二次用 `.build/验收 final`、显式 `x86_64-pc-windows-msvc` 和本树安装缓存。最终 CMakeCache、Ninja 链接、Cargo JSON、发布清单无原工作树、外部原生安装或 Mac 库路径。Rust 工具链仍按指定从 `../third_party/rust-stable-msvc/bin` 调用，Cargo registry 和 SDK 仍来自本机。尚非空白机器从零引导 |
| V09 成本 | 同机无并行编译时，Release RTX 4060 Ti 与同一三文件目录各跑三次。迁移前 479、450、445 ms，迁移后 479、462、460 ms，中位数增加 2.7%。峰值工作集的三次中位数分别为 626851840 和 627015680 字节。PowerShell 计时含进程启动和 10 ms 轮询，六次输出摘要一致。见 `.tmp/m1quiet.log`、`.tmp/finalquiet.log`。初次并行构建期间观测 613 和 517 ms，复核后采用上述空闲结果。小样本无法代表大型图库 |

## 独立副本和放回证据

- 样本 `sample.jpg` 的 SHA-256 为 `B878785595CAE63EDEE38F74428C551254501BC2A52FF250D5886A02CF36600C`，`large.jpg` 为 `B6D05314A2FA8D390086181608C679D129B471FF38AEFA3032DC895D761B4D4F`。没有使用真实图库或历史索引。
- `.tmp/compat/fc8230a48fa247309de20e5fffc946e4` 的 `probe.jpg` 由旧工具暂存，操作 `adbdab6f1aa25d7ed1b475d6af80ee98`。新工具只在该目录的 `index` 对账并按 token、文件名放回。卷序列号 `9421006832775968661`，文件 ID `562949954502151`，前后摘要相同，未选 `z.jpg` 内容一致。见 `.tmp/compat-result.log`。旧程序与记录保留，不重放既有记录。
- `.tmp/validate.log` 的演练使用 `.tmp/trashDrill/b68e54551dd6a65921731d48bf369e2f/index`。JPG/RW2 成对回收 Pre `0x282`、Post `0x270008`，子进程放回、同名占用、重试、单侧、硬链接整批拒绝、重命名已完成但日志落后及根替换拒绝通过。根替换样本按设计仍待放回。无参数、裸 `--restore-only`、不匹配隔离索引均拒绝，`C:\pickpick-protect` 的 SDDL 前后一致。普通构建和打包不设置恢复索引。
- 临时 `p0Acceptance` 首轮通过。冷构建复跑时，旧断言把末行固定为 `img29.jpg`，实际末行是 `img28.jpg`。对本轮目录 `951ab193870f7dbf8de652ca9c4d7c6a` 逐项核验索引、根、恢复目录、身份、摘要和空目标后，按 `b9548084bdfc6b792c87d5016612a0e5` 与 `img28.jpg` 显式放回，30 个文件身份与内容均一致，见 `.tmp/restore28.log`。对同一目录用迁移前后库分别只读生成清单，30 行摘要均为 `fa2890e7fe4d02ed397568232f5e80c27d38b2569978365f95661c94792c281c`。末两张修改时间同为 09:04:54.195268300，按照片 ID 再排序，`d37a…` 在 `fc45…` 前。见 `.tmp/image-{old,new}/order.log`。未改生产排序。
- 本树临时入口现按实际选中行冻结 ID 和相对文件名，核对记录、选中项缺席、29 项未变及放回后的原件身份和全量字节。`.tmp/p0final.log` 使用新副本 `1245f48be4a3581f517b8ed55038dc06`，首行 `img26.jpg`、末行 `img16.jpg`。30 行、缩略图长边 160、取消、Esc、旧凭据、等量换选、重复执行、长中文配对、图片失效与复核锁定通过。`5e15a84b9a63ac74f0f2f322373fcf6b` 的中断入口通过 7 个主动停点、目录联接与空间预检。该目录含联接。应用异常强杀和系统策略等剩余项继续按原报告跟踪。

## 复跑入口

从本工作树根目录运行 PowerShell 5.1。若本机执行策略阻止脚本，可用单次 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File <脚本> <参数>`，无需修改系统策略。已验证缓存可直接使用下列命令。冷构建另传 `-CacheRoot ../third_party` 和全新 `-DependencyRoot`，详见 [Windows 依赖](../../third_party/windows/README.md)。

```powershell
$tools = @{ RustBin = '../third_party/rust-stable-msvc/bin' }
& ./scripts/windows/bootstrap.ps1 @tools -Offline
foreach ($config in 'Debug','Release') {
    & ./scripts/windows/build.ps1 @tools -Configuration $config
    & ./scripts/windows/verify.ps1 @tools -Configuration $config
}
$tools.DependencyRoot = '.build/windows/x64/deps/14.44.35207-55AD29CD2EBE8DE990E2'
$tools.BuildRoot = '.build/验收 ' + [guid]::NewGuid().ToString('N')
$tools.Target = 'x86_64-pc-windows-msvc'
& ./scripts/windows/build.ps1 @tools -Stage
& ./scripts/windows/verify.ps1 @tools
cmake -Dplatform=windows '-Dstage=.build/验收 final/windows/x64/stage/0.1.0' -P scripts/shared/checkLayout.cmake
cmake -Dplatform=macOS -P scripts/shared/checkLayout.cmake
node .tmp/map.cjs 6
node .tmp/inventory.cjs
node .tmp/macAudit.cjs
git diff --check
git diff --cached --name-only
```

仅当明确需要真实 Shell 副本验收时执行以下命令。`.tmp` 下入口只在本机存在，包含联接和专用样本，不能递归搬运。不要用真实照片、真实索引或旧 token 复跑。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/windows/verify.ps1 -RustBin ../third_party/rust-stable-msvc/bin -Configuration Debug -ShellCopies
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .tmp/p0final.ps1
```

Apple Silicon 上按 [Mac 入口](../../apps/macOS/README.md) 运行 `sh scripts/macOS/bootstrap.sh --offline`，分别运行 `sh scripts/macOS/build.sh Debug` 和 `sh scripts/macOS/verify.sh Debug "$PICKPICK_CHECK_INPUT"`，再切换 Release。实机需独立核验两套 scheme、Metal、链接、签名和流程检查。

## 回退和后续

后续只对获准范围归档。先复核未跟踪文件、可执行位与平台实测，再讨论合入。可退役候选仅包括旧构建缓存、被新配方替代的外部原生安装、过渡工作树和历史分支，须按项确认依赖和回退需求。本轮全部保留。任何阶段都不得批量清空 `.tmp`、恢复索引、卷根保护目录或系统回收站。
