# pickpick 跨平台仓库迁移计划（方案 B）

版本 1.2，进入实施阶段。基线为本地 `master@8805c13`（macOS 2.3）与 `win@8d0b54b` 加当前已验收的 P0 工作区改动。主工作树保留，迁移在同级 `pickpick-layout` 工作树进行。执行范围包括目录调整、构建链、文档和本机验证。合并、发布和清理另行处理。

## 1. 决策与边界

采用一个 Git 仓库、一条长期主分支 `master`、两个平台应用目录、一份 C++ 相似度核心。每个平台独立构建、签名、发布和维护版本。开发者可用 Git 稀疏检出只显示当前平台、核心、依赖描述和文档。

- macOS 保留 Swift、SwiftUI、Objective-C++、Metal、Xcode 工程和 `appFlowCheck`。
- Windows 保留 Rust 工作区、Win32 Shell、wgpu、C ABI、CUDA、LibRaw 和 PowerShell 打包脚本。根目录 `native/` 当前实现依赖 Windows，随 Windows 应用迁移。
- `similarityCore` 继续提供 C++20 算法、配置、公开头、特征资源和检查程序。平台代码实现图像来源和近邻匹配接口。第一阶段保留现有 `if(APPLE)` 中的评估工具，避免 Windows 引入 Objective-C++。
- `pickpick-core` 是 Windows 端 Rust 会话与选片逻辑，留在 Rust 工作区。短期以跨平台行为案例约束 Swift 和 Rust 的一致性。合并状态机、重写 UI、调整分组阈值均另立任务。
- 目录迁移不改变照片 ID、配对规则、选片事务、回收记录、应用标识、文件关联、用户配置与数据目录。P0 进行中的暂存原件及恢复索引绝不能进入构建缓存或清理清单。

## 2. 目标目录与所有权

```text
pickpick/
├── apps/
│   ├── macOS/
│   │   ├── pickpick.xcodeproj/
│   │   ├── pickpickApp/                 # 含 bridge、Metal 和资源
│   │   ├── pickpickAppChecks/
│   │   └── README.md
│   └── windows/
│       ├── Cargo.toml
│       ├── Cargo.lock
│       ├── crates/                      # app、ui、core、rules、platform、ffi
│       ├── native/                      # Windows CMake、bridge、CUDA、RAW
│       ├── pack/
│       └── README.md
├── core/
│   └── similarityCore/                  # include、src、checks、resources、tools
├── third_party/
│   ├── macOS/                           # 过渡期保留已有 OpenCV 归档
│   ├── windows/                         # 版本、校验值、构建参数及许可证清单
│   └── README.md
├── scripts/
│   ├── macOS/                           # bootstrap.sh、build.sh、verify.sh
│   ├── windows/                         # bootstrap.ps1、build.ps1、verify.ps1
│   └── shared/                          # 路径及发布清单检查
├── docs/                                # design、plan、codeReview、report 等
├── .build/                              # 本机生成，Git 忽略
├── .tmp/                                # 临时调研材料，Git 忽略
├── .gitignore
├── .gitattributes
├── AGENTS.md
└── README.md
```

共享核心不能依赖 `apps/` 的私有头文件或本机用户名。平台应用通过公开头与 CMake 目标链接核心。公共 C++ 包含路径继续使用 `similarityCore/...`。平台桥接保留在所属应用内，应用和算法均不直接引用另一平台的库。`scripts/` 只提供构建与验证入口，不复制具体的业务实现。

### 路径映射

| 当前路径 | 目标路径 | 操作及校验 |
|---|---|---|
| `pickpick.xcodeproj/` | `apps/macOS/pickpick.xcodeproj/` | 与两个相邻目录同批迁移，保留共享 scheme、工程对象 ID 和 Bundle ID |
| `pickpickApp/` | `apps/macOS/pickpickApp/` | 保留 `bridge/buildCore.sh` 可执行位、Metal 相对路径和资源成员资格 |
| `pickpickAppChecks/` | `apps/macOS/pickpickAppChecks/` | 保留检查入口与样本加载路径 |
| `windows/{Cargo.toml,Cargo.lock,crates,pack,README.md}` | `apps/windows/` 下同名项 | 逐项移动工作区文件，含未跟踪的 `crates/pickpick-platform/src/protect.rs`，保留六个 crate 的相对依赖，禁止搬入 `target/` 和 `pack/dist/` |
| `native/` | `apps/windows/native/` | 整体保留 `bridge/`、`cuda.cmake`、`raw.cmake`，调整核心和依赖根目录 |
| `similarityCore/` | `core/similarityCore/` | 整体保留公开头、`version.h`、`resources/vladK64V1.bin`、`src/`、工具与检查 |
| `3rdPart/opencv/` | `third_party/macOS/opencv/` | 第一阶段原样移动已跟踪文件，核对 262 个现有 `3rdPart` 文件及二进制哈希，实施时按实际基线复点 |
| `Documents/third_party/` | 不直接迁入仓库 | 只提取可复现的构建配方。保留旧环境用于基线比较，后续按依赖逐项退役 |
| `README.md`、`AGENTS.md`、`docs/` | 根目录保留 | 根 README 改为平台导航，macOS 构建细节归平台 README，更新现行入口和图片链接，旧审查与历史报告保留当时路径及提交号 |

## 3. 实施前准备与分支关系

### 3.1 本轮实际基线

`git ls-files` 共 532 项。`win` 和 `master` 分别与本地缓存的远端跟踪引用一致，共同祖先为 `8805c13`。共享核心差异限于 `CMakeLists.txt` 和 `src/candidatePlanner.cpp`，增加 8 行、删除 2 行。保留 Windows 兼容性修订。合并前再获取远端最新引用。

| 输入 | 文件数 | 核对方法 |
|---|---:|---|
| Windows 工作区与原生桥接 | 58 + 1 + 14 | 58 个跟踪项中 14 项已有 P0 变更，另含新模块 `protect.rs` 和 14 个 `native/` 文件 |
| Mac 工程、应用、检查 | 3 + 88 + 12 | 保留两个 scheme 和 `buildCore.sh` 的 Git 模式 `100755` |
| 共享核心、Mac OpenCV | 55 + 262 | 核对公开头、特征资源和归档的 SHA-256 |
| 根文件与文档 | 3 + 37 + 4 | 增补审查报告、两份计划、P0 验收报告，历史报告内容保持原样 |

### 3.2 隔离与交接

1. 从 `win` 创建 `refactor/project-layout` 工作树。逐文件复制 `git diff HEAD` 中的 14 个 Windows 文件，再明确复制 `protect.rs` 和上述 4 份文档。按路径和 SHA-256 对照主工作树全部 537 项。主工作树原有修改、索引和其他工作树保持原状。直接检出 `win` 会遗漏 P0。
2. 独立验收工具仅复制 `.tmp/p0Acceptance` 下两个 Cargo 文件、`src/main.rs`、`src/bin/interruptCheck.rs` 和两个 JPEG 样本。禁止递归复制 `.tmp/`，其中已有目录联接、回收索引及历史操作副本。工作树中单独修正临时入口的依赖和 `#[path]`，不改原入口。
3. 记录 Windows 离线构建与 [P0 验收基线](../report/windowsP0Acceptance.md)。macOS 在本机只做路径、脚本、文件和资源检查，Apple Silicon 构建、签名及运行结果在合并前补录。Windows 已知未测项按原报告持续追踪。
4. 迁移期间仅操作独立工作树，按批次记录移动映射和内容差异。保留未提交状态，使用文件清单检查新增项，避免仅看 `git diff` 遗漏目标文件。审查通过后再安排版本归档。

## 4. 分阶段实施

| 批次 | 工作项 | 完成条件 | 回退边界 |
|---|---|---|---|
| M0 基线 | 核对 537 项文件和 P0 结果，记录可用的平台构建方法 | 工作区摘要和已知差异清单，Mac 实机检查单独记录 | 原分支、原依赖保持可用 |
| M1 构建入口 | 在旧结构引入脚本和显式根目录变量，统一日志及输出目录。先通过参数复用现有库 | 在旧结构可以从任意当前工作目录构建，旧入口仍可用 | 回退脚本及配置提交 |
| M2 核心与依赖 | 移动 `similarityCore` 和 Mac `3rdPart`，同步改双方引用；路径移动与修正放同一可构建提交 | 两端通过核心检查，二进制与资源清单一致 | 成组回退 M2 |
| M3 Windows | 移动 Rust 工作区、`native` 和打包脚本，修正 CMake、Cargo、DLL 复制和安装包依赖 | 全新输出目录离线构建成功，实际分析及回收副本检查通过 | 回退 M3，复用 M2 的核心位置 |
| M4 macOS | 迁移工程、App 和 Checks，重设 `SRCROOT` 派生变量及静态库路径 | Xcode 两个 scheme 均可构建，检查程序和 Metal 运行通过 | 回退 M4 |
| M5 依赖复现 | 按版本、校验值和编译选项生成 Windows 依赖，迁移脚本中的个人绝对路径，分别验证冷构建与离线重建 | 新路径不依赖原 `Documents/third_party`，Mac 归档可正常重定位 | 通过显式参数暂时指向已验证旧库 |
| M6 开发与发布 | 更新忽略规则、文档、稀疏检出和平台构建任务，复验安装与版本 | 两套稀疏检出、完整检出和发布物均通过，提交迁移验收报告 | 版本发布保持上一个有效标签，按相反次序撤回迁移提交 |

M2 至 M4 每批先执行精确路径移动，再做最少量路径修正，按第 3 节核对迁移前后映射，待后续获准暂存时再用 `git diff --cached --find-renames --summary` 确认重命名与文件模式。不要在移动时格式化全库或更新算法依赖。每批单独可审查、可重建。任何失败均在该批解决，避免把失效入口带到后续阶段。

## 5. 构建链逐文件调整

### 5.1 统一路径

从脚本位置计算仓库根目录 `repoRoot`，平台目录为 `apps/macOS`、`apps/windows`。核心路径为 `<repoRoot>/core/similarityCore`。`scripts/<平台>` 向上两级得到仓库根，`apps/windows/native` 向上三级，`apps/macOS/pickpickApp/bridge` 向上四级。优先由入口脚本传入经过检查的绝对路径，避免多处独立拼接。

建议输出布局如下。工具链、架构和配置不同的缓存分目录，目录移动后新建缓存。

```text
.build/
├── macOS/arm64/{Debug,Release}/
├── windows/x64/native/{Debug,Release}/
├── windows/x64/cargo/{debug,release}/
├── windows/x64/stage/<版本>/
└── logs/<平台>/<提交>/
```

在 `.gitignore` 增加 `/.build/`、`/.tmp/`、`/apps/windows/target/`、`/apps/windows/pack/dist/`、Xcode 用户态缓存和 `CMakeUserPresets.json`。过渡期间保留旧忽略项，防止遗留 `windows/target/` 被跟踪。`.gitattributes` 固定 shell 脚本为 LF、二进制资源不转码，避免同批全库换行变更。

### 5.2 macOS

| 文件 | 修改点与检查 |
|---|---|
| `pickpick.xcodeproj/project.pbxproj` | `SRCROOT` 变成 `apps/macOS`。定义仓库根为 `$(SRCROOT)/../..`，同时修改 Debug/Release 的核心头文件、OpenCV 头文件、`PICKPICK_LINK_DIR`、链接响应文件及脚本输入输出。保留 `$SRCROOT/pickpickApp/bridge/buildCore.sh` 与相邻 Metal 目录。检查现有两处 prepare 阶段和两套搜索路径。 |
| `pickpickApp/bridge/buildCore.sh` | 区分应用根和仓库根。修正第 14、25、30–31 行附近的默认目录。保留 `PICKPICK_CORE_ROOT`、`PICKPICK_OPENCV_DIR`、`PICKPICK_LINK_DIR` 覆盖能力。脚本本身会追加配置名，调用方只传到 `arm64` 层。检查锁、CMake File API、`similarity.rsp`、真实链接归档顺序及空格路径。 |
| `pickpickApp/bridge/CMakeLists.txt` | 移除 `${coreRoot}/../3rdPart/opencv` 假设。传入 `coreRoot` 与目标平台 `OpenCV_DIR`，验证配置文件、arm64、macOS 14.0、`similarityLinkCheck` 和 `neighborSearch.metallib` 查找及后备编译。 |
| `core/similarityCore/CMakeLists.txt` | 去掉默认指向 Mac 库的 `../3rdPart/opencv`。由两端包装工程注入 `OpenCV_DIR`，独立构建也要输出实际命中的库路径与版本。Apple 专属评估工具保留平台条件。 |
| `core/similarityCore/checks/pipelineCheck.mm` | 将 `/Users/wilbur/project/lumix261220` 默认路径改成明确输入参数或受控样本路径。复核 `similarityEval` 及 Checks 的样本相对路径。 |

Mac 验收需在 Apple Silicon 上执行。分别构建 `pickpick`、`appFlowCheck` 共享 scheme，运行检查可执行文件，核对链接与资源。Windows 上仅能进行路径和引用审查。

### 5.3 Windows

| 文件 | 修改点与检查 |
|---|---|
| `apps/windows/native/CMakeLists.txt` | 调整第 26、44、50–51 行附近的 OpenCV、核心、JPEG 源码头和生成头位置。共享核心由 `add_subdirectory` 显式引用，保留独立二进制目录。静态目标 `pickpickBridge` 与 DLL 目标 `pickpickBridgeShared` 均编译，检查程序覆盖静态目标，真实应用覆盖 DLL。 |
| `native/cuda.cmake`、`native/raw.cmake` | 统一引用核心公开 include 目录，去掉 `../similarityCore/include` 和 LibRaw 本机路径。保留当前 CUDA 架构选择、运行库及延迟加载选项。现有脚本会要求 CUDA Toolkit，无 CUDA 编译环境支持需单独验证后才能写入支持矩阵。 |
| `crates/pickpick-ffi/build.rs` | 从构建入口注入 `PICKPICK_BRIDGE_DIR`、`PICKPICK_LIBJPEG_LIB`、`PICKPICK_LIBJPEG_INCLUDE`、`PICKPICK_LIBJPEG_SRC`，监控库和头文件变化。处理 `CARGO_TARGET_DIR`、PROFILE 与显式目标三元组的层级差异。生产构建缺 DLL、导入库、JPEG 或复制失败时终止。 |
| `crates/pickpick-platform/build.rs` | 通过 `PICKPICK_EXIV2_ROOT` 引入 exiv2，保留 `/MD`、编译参数和系统链接依赖，验证头文件与静态库来自同一版本。 |
| `Cargo.toml`、`Cargo.lock`、六个 crate | 工作区整体迁移，保留 crate 名与相对依赖。运行 `cargo metadata --locked --offline --no-deps` 核对成员、产物与 manifest。目录变化不应触发依赖升级。 |
| `pack/stage-package.ps1` | 当前向上两层得到仓库根的假设失效。通过入口传入平台目录、明确 Release EXE 和对应 DLL。按版本创建空 staging，禁止默认复用旧 dist 或 Debug。核验 `pickpick_bridge.dll`、`CONCRT140.dll`、MSVC 运行库及延迟加载的 CUDA 依赖。 |
| `native/bridge/abi_check.cpp`、`crates/pickpick-platform/src/bin/trash_drill.rs` | 将 `abi-check-work` 与 `trash-drill` 改为独立临时验证根目录。同步修改硬编码的边界检查，要求随机子目录、目录身份和全新副本，不能仅替换一个字符串或移除安全约束。 |

`CARGO_TARGET_DIR` 统一使用绝对路径。若执行 `--target x86_64-pc-windows-msvc`，必须从 Cargo 构建消息中读取实际产物，不能继续假设 EXE 固定落在 `target/release`。同一组 DLL 和 EXE 由同一流水线生成，发布时记录哈希。

### 5.4 P0 恢复兼容性

- 保持 `protect.rs`、`shell_trash.rs`、`trash.rs` 和规则、UI 的 P0 行为。保留 `%LOCALAPPDATA%\pickpick\protect-index\<token>.journal`、`<卷根>\pickpick-protect\<token>\work` 与 `restore`，不得随源码重定位。验收程序和它启动的子进程均显式提供独立 `PICKPICK_PROTECT_INDEX`。普通应用与打包入口不设置此变量。
- `trash_drill.rs` 同时核对 `DRILL_ROOT`、规范化后的边界和 `--restore-only`。拒绝缺少本轮独立索引的恢复调用。将有实际 Shell 写入的验证设为显式选项，常规编译和打包不触发回收。禁止操作已有图库、真实恢复记录及回收站存量。
- 用迁移前程序在专用目录生成一份待放回记录，保持其卷、图库根目录、索引和保护目录原位。迁移后程序只对该索引对账，再显式放回，比较身份、内容摘要和未选文件。不得使用真实未决记录。验证不通过时保留原程序及样本，阻止发布。
- 在新构建目录复跑 `trash_drill`、`p0Acceptance`、`interruptCheck`。检查取消和凭据、30 行清单、长中文配对名、缩略图最长边 160、复核失败锁定、目录联接拒绝、日志落后、重启归位、保护目录 ACL 不变。区分主动中断和真实异常，保留未测的系统策略、并发和桌面 GPU 场景。

## 6. 第三方依赖迁移

先确保现有版本可复现，再评估 vcpkg 等管理工具，避免同时切换目录、库版本与编译参数。保留现有可用安装直到新环境完成冷构建和无旧路径重建。

| 依赖 | 现状 | 迁移动作 |
|---|---|---|
| macOS OpenCV | `3rdPart/opencv` 已入 Git | 先原样移动，检查 `OpenCVConfig.cmake` 内部相对路径与静态归档架构。后续若转外部包，先准备离线镜像及版本校验，不改历史提交。 |
| Rust | `rust-stable-msvc` 中的 1.101.0 | 记录 `rustc -Vv`、Cargo 版本与目标，使用可配置安装位置。确认可由 rustup 获取匹配版本后再引入固定工具链文件。 |
| OpenCV / libjpeg-turbo | 4.14.0 MSVC 安装树、源码头、生成头分开 | 从实际 CMakeCache 提取模块、`/MD`、静态链接、SIMD 选项。将 JPEG 的 `jpeglib.h`、`jconfig.h`、库分别作为安装输出，脱离 `opencv-4.14.0-msvc-final-build`。 |
| Exiv2 / LibRaw | 0.28.5、0.21.4 | 固定源包摘要、补丁、许可证、依赖、架构及运行库。保留 RAW 元数据及配对回归样本。 |
| CUDA / MSVC | 本机 Toolkit、VS 2022 Build Tools | 使用受支持的 SDK 检测与显式覆盖。记录 `nvcc`、`cl`、Windows SDK 和运行库版本。区分构建机需要 Toolkit 与目标机运行需要的组件。 |
| 原生分析 DLL | `pickpick-native-build` | 改为本项目构建产物，禁止作为第三方预装库长期依赖。用新的二进制路径重新配置 CMake。 |

依赖清单保存于 `third_party/<平台>/`，至少包含版本、来源、SHA-256、许可证、编译参数、补丁和安装文件列表。下载调研材料遵循项目 `.tmp/` 规定。已验证的可复用缓存以平台、架构、编译器和清单摘要分隔。引导脚本支持用户指定离线缓存根目录，缺项时列明具体文件及预期版本。

验证分两次。首次从干净路径配置并编译，第二次不联网，使用缓存换一个含空格和中文的工作目录重建。检查 `CMakeCache.txt`、链接行、Cargo 构建消息、发布清单均无原个人目录。在两次验收通过前保留原有有效依赖。

## 7. 本地开发视图与分支管理

迁移合入后使用独立的新克隆体验稀疏检出，避免改变正在开发的工作树。下列命令从各自新克隆的根目录执行，二选一。Git cone 模式会保留根层文件。只限制检出内容时，历史对象仍可能下载，若希望减少下载量，在远端支持时使用部分克隆 `--filter=blob:none`。

Windows 视图

```text
git sparse-checkout init --cone
git sparse-checkout set apps/windows core/similarityCore third_party/windows scripts/windows scripts/shared docs
git sparse-checkout list
```

macOS 视图

```text
git sparse-checkout init --cone
git sparse-checkout set apps/macOS core/similarityCore third_party/macOS scripts/macOS scripts/shared docs
git sparse-checkout list
```

需要同时修改两端接口时在干净工作树执行 `git sparse-checkout disable`，恢复完整视图。跨平台变更可在完整检出环境评审。稀疏检出不提供访问控制。

- 日常开发从 `master` 新建 `fix/windows-trash`、`feature/macos-metal` 或 `feature/core-quality` 等短分支。共享核心或接口改动要求两个平台同时验证。
- 发布标签分别采用 `macos-v2.4.0`、`windows-v1.0.0` 等，应用版本和构建号各自维护。发布标签只在对应产物通过验收后创建。
- 迁移完成并核对远端、未合并提交及其他工作树后，停止在旧 `win` 上继续开发。分支清理作为独立操作，不自动删除分支、标签或工作树。

## 8. 验收矩阵

使用现有检查程序、真实构建命令与独立集成入口，不引入测试框架或 Mock。规划的引导和验证脚本在 M1、M5 落地后再执行。所有有写入效果的文件操作只在本次生成的专用副本上进行。

| 编号 | 环境和动作 | 验收标准与证据 |
|---|---|---|
| V01 | Git 快照比对 | 逐项核对重命名、二进制摘要、脚本可执行位、Xcode scheme、锁文件。除批准的路径及配置改动外无业务差异。 |
| V02 | 全量检出与两套稀疏检出 | 各自从空输出目录编译。Windows 不读取 `apps/macOS` 或 Mac OpenCV，Mac 不要求 Windows SDK、Rust、CUDA。 |
| V03 | Mac Debug、Release | 构建两套 scheme，运行 `appFlowCheck`、`similarityLinkCheck`、`clusteringCheck` 与指定样本的 `pipelineCheck`，检查 arm64、macOS 14.0、Metal 和响应文件。 |
| V04 | Windows 原生及 Rust | MSVC x64 配置新 CMake 构建目录，编译原生 DLL 和检查程序，运行 `clusteringCheck`、`abiCheck`、`folderCheck`，再构建 Cargo 工作区 Debug、Release，实际启动已链接应用。 |
| V05 | 图像行为 | 比较相同样本迁移前后的日期、文件配对、解码方向、直方图、失败原因、相似组成员、最低分及配置指纹。按平台对照基线。跨平台用规范化相对文件名集合比较，避免依赖平台 ID。 |
| V06 | P0 文件操作 | 重跑 `docs/plan/windowsP0Repair.md` 的 A–H，覆盖取消、换选、配对、并发变化、回收凭据、未选文件、放回冲突、重启恢复。未实测的情形列明原因。检查迁移前生成的恢复记录仍能定位。 |
| V07 | 发布环境 | Windows 无开发工具、无同名 DLL 的干净环境安装，检查 CPU 与可用 CUDA 后端。Mac 验证包内资源、签名和运行时依赖。两端都完成导入、真实分析及预览。 |
| V08 | 可复现性 | 移除旧依赖环境变量的独立终端，使用新目录完成冷构建和离线重建；源码、打包和日志中无非预期个人路径。 |
| V09 | 运行成本 | 同一机器、同一配置、同一批输入运行三次，记录中位耗时和峰值内存。建议差异超过 10% 时复查依赖、编译选项和 GPU 后端。该阈值供迁移评估使用。 |

### 迁移后命令示例

本机使用 Windows PowerShell 5.1，当前未发现 `pwsh`。M1 脚本须支持 `powershell.exe`，中文脚本按该环境可识别的编码保存。由调用者指定外部依赖根，脚本从自身路径定位仓库。Windows 构建脚本负责初始化 vcvars64、配置原生层和环境变量，再调用 Cargo。Mac 构建脚本负责配置核心、OpenCV、Xcode scheme、输出目录和签名参数。

```text
powershell.exe -NoProfile -File scripts/windows/bootstrap.ps1 -Offline
powershell.exe -NoProfile -File scripts/windows/build.ps1 -Configuration Release
powershell.exe -NoProfile -File scripts/windows/verify.ps1 -Configuration Release
cargo metadata --locked --offline --no-deps --manifest-path apps/windows/Cargo.toml --format-version 1
```

```text
sh scripts/macOS/bootstrap.sh --offline
sh scripts/macOS/build.sh Release
sh scripts/macOS/verify.sh Release
xcodebuild -list -project apps/macOS/pickpick.xcodeproj
```

持续集成按路径触发。`apps/windows/**`、`scripts/windows/**`、`third_party/windows/**` 触发 Windows；macOS 对称设置。`core/**`、`scripts/shared/**`、根部构建配置及依赖解析逻辑触发两端。仅文档变化执行链接和路径校验。正式发布另做干净安装验证，缺少硬件的 GPU 场景单独登记。

## 9. 风险与回退

| 风险 | 检测和处理 |
|---|---|
| CMake 命中旧目录或另一平台的 OpenCV | 构建输出按平台隔离，记录实际 `OpenCV_DIR`、工具链和平台架构。发现旧路径后使用新构建树，保留原缓存供核对。 |
| 工程文件移动引发 Xcode 资源遗漏 | 迁移前后比较 Build Phases、scheme、包内文件清单和实际预览，失败回退 M4。 |
| Cargo 复制了错误 DLL 或发布包装入旧版本 | 以 Cargo JSON 的产物路径和原生构建清单配对，核对 DLL 导出、哈希和运行时加载来源，失败阻止打包。 |
| 新旧路径碰撞、中文、空格和大小写 | 固定使用 `apps/macOS` 和 `apps/windows` 拼写。检查大小写不敏感卷和带空格路径，对响应文件参数做真实链接验证。 |
| 目录合并期间出现紧急修复 | 旧分支保留可用版本，单独合入修复提交并重跑受影响平台检查。禁止覆盖未提交工作或强制改写已发布历史。 |
| 文件恢复契约丢失 | 保护目录、索引和日志独立于仓库路径。出现无法识别的未决记录时暂停发布，保留能读取该记录的旧应用与原始日志。 |

未合并时保留原工作树继续开发，迁移分支按批次修正或回退。已合并时使用新的回退提交逆序撤回受影响批次，按上次成功的依赖清单和标签重新构建。已发布版本按平台回滚应用，先检查恢复记录兼容性。回退不触碰用户图库、外部保护目录和未完成操作日志。

## 10. 最终交付清单

- [ ] 所有受版本控制文件完成路径映射，根目录仅保留公共入口和约定目录。
- [ ] 两个平台各有可复现的依赖清单、引导、构建、验证入口和平台 README。
- [ ] 稀疏检出与完整检出均通过相应构建，两个平台独立打包及版本管理。
- [ ] V01–V09 逐项写入 `docs/report/`，附提交号、构建日志位置、样本摘要、差异和未测场景。
- [ ] `master` 合并前有双平台复核记录，旧版本、恢复索引和依赖仍可回退。
- [ ] 最后单列可退役的旧缓存、外部依赖、工作树和历史分支，核实未被引用后分别确认清理。
