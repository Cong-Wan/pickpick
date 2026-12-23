<!--
version: 1.0
author: wilbur
decription: pickpick 原生 macOS 照片初筛应用、正式相似度接入、构建验证与交付记录
-->

# pickpick 应用实施报告

## 1. 结论与交付物

应用主体、正式相似度接入、三套离线示例图库、双目标 Xcode 工程、集成检查和 Release 应用包均已完成。真实图库 136 对 JPG/RW2 通过正式相似度提供者得到 27 个相似组、65 张相似组成员、71 张正常组成员、9,180 个照片对和 0 张失败，结果与标定基线一致。固定脚本下的最终统一复验退出码为 0，22 个场景均为 `passed`，共 1,971 项断言通过、0 项失败、13 个子项在命令行中未执行。

| 项目 | 内容 |
| --- | --- |
| 运行应用 | 已安装 `/Applications/pickpick.app`（版本 1.0，2026-12-23 按当前源码重新构建）；交付副本 `.tmp/appFramework/Release/20261223/pickpick.app`，约 19 MiB，本地 ad-hoc 签名 |
| 应用压缩包 | `.tmp/appFramework/Release/20261223/pickpick.app.zip`，约 11 MiB |
| 压缩包 SHA-256 | `cb77587564bfba2d7d3bc9ed3fdd331150fb43ccac404bb8aac65cae1b58528b` |
| 应用可执行文件 SHA-256 | 安装版 `/Applications/pickpick.app/Contents/MacOS/pickpick` 为 `1e38442e2fa6aea23b4b85aa9df7aa7b471b7a092ee0b66efd2e9cf74b53838c`；交付 ZIP 内旧构建为 `ae0d63c10f13531485bee6514509e84e586ffcbe718543a6ac661f59c15acabd` |
| 工程 | `pickpick.xcodeproj`，共享 scheme `pickpick` 与 `appFlowCheck`，Debug 与 Release 两套配置 |
| 应用身份 | Bundle ID `Wilbur.pickpick`，arm64，最低 macOS 14.0，Swift 6 完整严格并发检查，SwiftUI + AppKit，Objective-C++ ARC，C++20 |
| 应用入口 | `open /Applications/pickpick.app` 或 `open .tmp/appFramework/Release/20261223/pickpick.app`；加 `--dateOnly` 显式使用按日提供者 |
| 验证源码摘要 | `.tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/source.sha256`，文件 SHA-256 `05b6b9f6e19a16a15f464e7c10285f32579b5d92b8cc19230ea0277073feae23` |
| 构建与运行主机 | Apple M4（10 核）、16 GiB 内存、macOS 27.0.1（26A434）、Xcode 27.2（27B52）、Swift 6.4.2、CMake 4.5.2、OpenCV 4.14.0 |

应用只读源文件目录 `similarityCore/`、`3rdPart/`、`docs/design/duplicateDetection.md`、`docs/plan/20261222_duplicateDetectionCore.md`、`docs/report/20261222_duplicateDetectionCalibration.md`、`docs/prototype/index.html` 未修改。运行期删除决策只写入应用内可撤回状态，原片未移动、未改写。

## 2. 源码范围与实现结构

源码共 34 个应用 Swift 文件、8 个桥接文件与脚本、9 个检查 Swift 文件，应用内打包 24 张 WebP 示例资源。

| 范围 | 内容 |
| --- | --- |
| `pickpickApp/models/` | 图库清单、文件版本、拍摄时间与稳定 ID；日期、预置场景、相似度共用的请求、进度、摘要和快照模型；审阅状态和显示请求模型 |
| `pickpickApp/review/reviewEngine.swift` | 组内事务、模板、自动保留、连续撤回、喜欢修订、重组后的历史规则、两张组与缓冲页状态 |
| `pickpickApp/services/` | 目录扫描与配对、安全文件读取与版本复核、元数据读取、日期/示例/相似度提供者、统一资源协调器、显示解码与缓存 |
| `pickpickApp/app/` | `appStore` 单一状态入口、路由与页面前提、弹窗与候选生命周期、输入过滤、会话与检查入口 |
| `pickpickApp/views/` | 首页、模式弹窗、分析进度、日期与组卡片、单图/双图、模板弹窗、缓冲页、 shortcuts 与设计系统 |
| `pickpickApp/bridge/` | 正式 Objective-C++ 桥接、原生 DTO 转换、派生校验、预算与取消、平台图像源、`CMakeLists.txt`、`buildCore.sh`、链接检查 |
| `pickpick.xcodeproj/` | `pickpick` 应用目标与 `appFlowCheck` 检查目标、共享 scheme、应用图标、24 张示例 WebP、静态库与响应文件链接 |
| `pickpickAppChecks/` | 独立集成检查程序 `appFlowCheck`，不进入应用包；检查专用钩子只在 `appFlowCheck` 编译条件启用 |
| `docs/plan/20261222_appFramework.md`、`docs/design/similarityIntegration.md` | 应用开发方案、正式接入范围、线程与错误规则、对接接口和验收条目 |

正式应用无参数启动时，真实文件夹默认使用 `similarityGroupingProvider`；传入 `--dateOnly` 使用按日对照提供者。联调编译条件 `similarityIntegration` 只在检查构建中注入，该构建无参数使用按日提供者，传入 `--similarityIntegration` 后真实图库使用相似度提供者，`--dateOnly` 优先。三套示例图库使用预置场景 `sampleGroupingProvider`。核心任务失败时保留当前快照、选片历史和定位，显示具体原因与重试、返回入口，不自动切换提供者。

统一资源协调器约束各阶段并发和字节额度：扫描、元数据、整批复核各 1 个执行位；解码合计 2 个执行位，其中 RAW 全解码最多 1 个；解码等待键上限 32；解码在途 384 MiB；分析账本 1,536 MiB；缩略图缓存 64 MiB、主图缓存 256 MiB、可见图默认 256 MiB。可见图按共享像素缓冲只计费一次，升级前按实际行字节估算并保留当前图像或降档。应用固定 `featureThreads = 2`、`pairThreads = 2`。

## 3. 构建、链接与打包结果

### 3.1 构建命令与结果

最终固定脚本复验位于 `.tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/`。执行时先复制驱动脚本与源码清单到独立目录，再运行副本：

```bash
cd /Users/wilbur/project/pickpick
node .tmp/appFramework/parentChecks/formatSource.mjs
cp .tmp/appFramework/parentChecks/buildAndCheck.sh .tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/buildAndCheck.sh
find pickpickApp pickpickAppChecks pickpick.xcodeproj -type f ! -path '*xcuserdata*' -print0 |
  xargs -0 shasum -a 256 > .tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/source.sha256
/usr/bin/env PICKPICK_FLAT_DEBUG=1 bash .tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/buildAndCheck.sh \
  .tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329 'Debug Release' \
  --changes --resourceErrors --fixtures times,pairedTimes,scan,formats,days,load,lowPair,access,names,orientation,damaged,sameDay
```

驱动脚本使用以下固定参数调用 Xcode：`SWIFT_VERSION=6`、`SWIFT_STRICT_CONCURRENCY=complete`、`SWIFT_TREAT_WARNINGS_AS_ERRORS=YES`、`CODE_SIGN_IDENTITY=-`、`LD_GENERATE_MAP_FILE=YES`，并通过 `PICKPICK_LINK_DIR` 将 CMake、响应文件和链接日志放入独立 `native/` 目录。`PICKPICK_FLAT_DEBUG=1` 增加 `ENABLE_DEBUG_DYLIB=NO`，使 Debug 链接映射直接记录核心对象；此前默认 Debug 调试动态库拆分下链接映射只记录启动 stub 与 `pickpick.debug.dylib`，该场景已另建证据目录验证。

| 配置与目标 | 错误数 | 警告数 | Xcode 结果 |
| --- | ---: | ---: | --- |
| Debug `appFlowCheck` | 0 | 0 | `BUILD SUCCEEDED` |
| Debug `pickpick` | 0 | 1 | `BUILD SUCCEEDED` |
| Release `appFlowCheck` | 0 | 0 | `BUILD SUCCEEDED` |
| Release `pickpick` | 0 | 1 | `BUILD SUCCEEDED` |

应用目标的两条警告均为 `Metadata extraction skipped, no AppIntents.framework dependency found`。驱动外层 `driver.exit` 为 0，源码格式检查为「核验 51 待格式化 0 精简行数 0」，`verification-753F02A6-CB99-4096-8683-CCA43626AD19/check.exit` 为 0，输出「双配置双目标验证通过」。

### 3.2 产品核验

`verifyProduct.sh` 对同一份源码生成的 Debug/Release 和两个目标执行以下检查，全部通过：

- 源码摘要逐文件复核，`plutil -lint pickpick.xcodeproj/project.pbxproj` 通过，`xcodebuild -list` 列出 `pickpick`、`appFlowCheck` 两个目标与两个共享 scheme。
- 两套配置的 `pickpick.app` 与 `appFlowCheck` 均通过 `codesign --verify --strict --verbose=2`；Bundle ID 为 `Wilbur.pickpick`；应用包内含 24 张 WebP。
- 每套配置的 CMake 链接清单含 18 个静态归档、815 个成员、架构不兼容成员 0；响应文件归档清单与运行时链接清单经 `cmp` 相等。
- 四个二进制的 `lipo -archs` 均为 `arm64`，`vtool` 最低系统版本为 `macos 14.0`，动态依赖全部位于 `/System/Library/` 与 `/usr/lib/`。
- 链接映射中选择的归档数分别为 Debug 应用 12、Debug 检查程序 12、Release 应用 12、Release 检查程序 11；两个目标均实际链接 `libsimilarityCore.a(similarityAnalyzer.cpp.o)` 与 `libopencv_core.a`。
- 正式应用链接映射中不含 `appFlowCheck.o`、`Scenarios.o`、`registerCheckRequest`、`beforeFailureDelivery`、`reanalyzeForCheck` 等检查符号；检查程序链接映射含 `appFlowCheck.o`。

链接来源中，CMake 包装工程解析到仓库内 OpenCV 4.14.0，核心静态库由 `PICKPICK_CORE_ROOT=similarityCore` 构建。Debug 配置下仅为 `similarityCore` 静态目标添加 `NDEBUG` 编译定义，桥接与应用保留调试断言，原因与验证见 §7.1。

### 3.3 打包与启动

从上述 Release 构建产物复制生成 `.tmp/appFramework/Release/20261223/pickpick.app`，再压缩为 `pickpick.app.zip`。打包后执行了以下检查：

- `codesign --verify --strict --verbose=2` 对复制后的应用与解压出的应用均通过。
- `unzip -tq pickpick.app.zip` 无错误；`diff -qr` 确认原始构建产物、复制产物与解压产物逐文件一致。
- `launchCheck` 对复制产物和解压产物分别通过 Launch Services 启动：`isFinishedLaunching = true`、可见普通窗口 1 个、随后正常退出。采样时 `isActive` 为 `false`，窗口存在且启动完成，详见 §9。
- 同一 `launchCheck` 也验证了验收目录中 Debug、Release 与解压应用各产生 1 个可见窗口并正常退出；其中 Debug 与解压应用采样时处于激活状态。

较早生成的 `.tmp/appFramework/Release/pickpick.app` 与 `pickpick.app.zip`（ZIP SHA-256 `66f86a3972f276318acfb75198f175ffa37143f716f88d76473ac68269076a37`）保留未动。最终交付以 `Release/20261223/` 为准，其源码比早期版本多两处追踪与检查记录修复。

## 4. 正式相似度接入结果

### 4.1 正式配置与映射

| 项目 | 实测值 |
| --- | --- |
| 算法版本 / 特征版本 | `1.0.0` / `rootsift-pyramid-v1` |
| 指纹 | `feature=c156268f2bd0f2be`、`evidence=ae1a412120842a95`、`config=f8c2e924c5d30b21` |
| 分析配置 | `detailLongEdge = 1280`，`minSourceLongEdge = 1600`，`sourceOrder = [jpeg, rawPreview, rawDecode]`，`featureThreads = 2`，`pairThreads = 2`，`memoryBudgetBytes = 1610612736`，`tilePhotos = 512` |
| 真实图库清单 | 136 张逻辑照片（136 JPG + 136 RW2 配对），单日 `2026-12-20`，拍摄时间来源全部为 `rawCapture` |
| 原生结果 | 9,180 个照片对、27 个相似组、65 张相似组成员、71 张正常组成员、0 张失败、0 次时间回退、`computeFailedCount = 0`、`sourceUnavailableCount = 0` |
| 实际分析来源 | 136 张均使用 `.jpeg`，有效尺寸 `4000×6000`（方向 8 校正后） |
| 峰值估算 | 394,539,916 字节，低于 1,536 MiB 分析账本预算 |

正式提供者由 Swift 组装请求 DTO，经 Objective-C++ 桥接校验后调用 `pickpick::similarity::analyze`。桥接在进入核心前、核心返回后分别通过平台图像源复核整批输入，并在单张 `fetch` 前后复核该张全部源与根身份。19 项派生结果与异常输入验证包含单 ULP 上界处理、摘要顺序、组内最低分及最低照片对、证据指纹、回退数、诊断关联、失败优先顺序与不可用对归属；非法结果返回 code 6，资源不足返回 code 4，输入变化返回 code 3，取消返回 code 1，配置或清单校验失败返回 code 2。

`decisionPolicy.cpp` 对重复照片的加权和返回 `1.0000000000000002`，即 `std::nextafter(1.0, 2.0)`。桥接仅额外接受该值，输出 DTO 时归一为 `1.0`，原生原始 JSON 与最低照片对校验保留原值；更大越界、负值、NaN 与正无穷继续拒绝。该规则已记录在 `docs/design/similarityIntegration.md`，并由 S03 与专项检查从原始值独立推导预期。

### 4.2 真实图库运行记录

| 测量口径 | 证据目录 | 结果 |
| --- | --- | --- |
| 独立正式提供者全量分析 | `.tmp/appFramework/parentChecks/combined/full.log`、`full.time`、`full.exit` | 136 张分析 121.6 秒、进度 146 次、9,180 对、27 组、0 失败；完整程序（含取消、未知日与预算分支）265.14 秒，退出码 0 |
| 实际 `appStore` 发布与同次原生逐项对照 | `.tmp/appFramework/parentChecks/publication-4C46D9C0-4064-42E3-B1A7-C840A73DED9A/` | 128.41 秒，发布 27 个相似组、71 张正常照片、9,180 对、0 失败；1,918 个字段与数组元素全部一致，资源余额归零 |
| 独立 S03 复测 | `.tmp/appFramework/parentChecks/fullPublish-2F384907-993A-4B0A-8314-09FBE000B6A2/` | 808 项同次原生与发布比较全部一致，进程退出码 0 |
| 固定脚本统一复验 S03 | `.tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/` | 请求 `040F4688-BB87-4AEE-8D14-4032BBC855C4`，revision `C745FB5B-5EB7-41BD-B7C1-DB11FCB9963D`，分析 126.4 秒，835 项对照一致；保存同次 `request-040F4688-BB87-4AEE-8D14-4032BBC855C4.json` 与 `native/040F4688-BB87-4AEE-8D14-4032BBC855C4.json` |
| 独立正式 `appStore` 会话 | `.tmp/appFramework/parentChecks/continuous-8F395968-D6AF-43E5-B822-63D632989042/` | 在独立副本核心运行到 136/136 张、0/9,180 对时移走 `P1004658.RW2`，返回 code 3，失效范围精确为 `P1004658.RW2` 的版本；保留原快照、选片历史和定位，健康 JPEG 仍可读取，原组可实际撤回，资源归零 |
| Release 联调 GUI 全图库 | `.tmp/appFramework/parentChecks/gui/run-38E9D445-96E3-4490-B711-D075E7EB2447/` | 新 GUI 构建从真实目录进入 136 张、无警告；默认提供者 `similarity`，请求 `3B7A448F-DD4E-4036-99F8-CBEC21EBA235`，1 天、27 个相似组、9,180 对；进入相似组对比、留右并撤回，原组两人恢复，返回首页完成 |

标定报告记录的召回限制保持原样：人工标注 327 个期望相似照片对中命中 97 对（29.7%），漏分 230 对，28 个应分开照片对均未合并。本轮应用接入复现了 27 组、65 张相似成员与 71 张正常成员，未调整算法参数。

## 5. 统一集成检查结果

最终统一运行使用了 Release 配置的 `appFlowCheck` 与同目录 `pickpick.app`，输入为只读 `/Users/wilbur/project/lumix261220`，参数包含 `--changes`、`--resourceErrors` 与 12 个样本组；`environment.json` 显示样本组实际合并为 13 组（包含 `changes`）。输出位于 `acceptance-3920E846-0582-446A-B758-9B287DF62329/scenarios/`。

| 场景 | 标题 | 通过 | 失败 | 未执行 | 场景 | 标题 | 通过 | 失败 | 未执行 |
| --- | --- | ---: | ---: | ---: | --- | --- | ---: | ---: | ---: |
| E01 | 界面尺寸与截图 | 6 | 0 | 1 | S01 | 请求数据映射 | 45 | 0 | 0 |
| E02 | 导入、变化与资源错误 | 260 | 0 | 1 | S02 | 元数据、日期与未知日 | 38 | 0 | 0 |
| E03 | 预览定位与图像 | 34 | 0 | 1 | S03 | 同一输入的原生与发布对照 | 847 | 0 | 1 |
| E04 | 时间、顺序与清单快照拒绝 | 99 | 0 | 0 | S04 | 来源、摘要与配置标识 | 325 | 0 | 1 |
| E05 | 正常组决策与进度 | 13 | 0 | 1 | S05 | 取消、排队与预算 | 29 | 0 | 0 |
| E06 | 相似组模板与自动保留 | 18 | 0 | 0 | S06 | 结果拒绝与输入变化 | 93 | 0 | 0 |
| E07 | 撤回与两张组 | 27 | 0 | 0 | S07 | 同一清单重新分析 | 16 | 0 | 0 |
| E08 | 喜欢修订与撤回 | 10 | 0 | 0 | S08 | 对数与超限 | 6 | 0 | 3 |
| E09 | 输入去重与手势阈值 | 18 | 0 | 1 | S09 | 显示操作不影响分组 | 5 | 0 | 0 |
| E10 | 弹窗、取消与窗口生命周期 | 34 | 0 | 1 | S10 | 构建、链接与运行时 | 10 | 0 | 2 |
| E11 | 负载、峰值与队列 | 15 | 0 | 0 | E12 | 原片不变与示例图库 | 23 | 0 | 0 |

汇总文件 `scenarios/summary.txt` 总耗时 273.9 秒，`scenarios/results.json` 中 22 条场景记录状态均为 `passed`，子项统计为 1,971 项通过、0 项失败、13 项未执行。驱动外层退出码 `driver.exit` 为 0；`run.log` 完整保留 226,523 字节，`run.time` 为 274.44 real、420.19 user、24.89 sys、最大常驻内存 2,734,424,064 字节、峰值内存占用 6,299,244,784 字节（其中包含统一程序内所有场景，不能作为单次核心分析内存）。

追踪与资源文件状态：

- `scenarios/logs/production-trace.log` 共 1,305 行：`swiftVerification` 456 行、`analysis` 752 行、`nativeVerification` 97 行；每行前缀与字段完整，无拼接或截断记录。修复前出现的 `swiftVerifanalysis` 形式拼接行未再出现。
- S05 通过 29 项、失败 0、未执行 0。各请求追踪要求 `completions == 1`、`entered == exited`、`entered <= 1`；输出异常请求列表为 `[]`。核心前被预算或配置拒绝的 3 个请求记录为进入 0 次、退出 0 次、完成 1 次，符合预期。
- S03 请求在 `production-trace.log` 中核心进入 `181449863963541`、退出 `181573241403583`、完成 `181573246714791`；原生整批复核 2 次、544 个源、7,327,833 ns；单张读取前 136 次、272 个源、12,177,622 ns；读取后 136 次、272 个源、11,423,457 ns；Swift 整批复核 2 次、每次 272 个源、3,958,834 ns 与 3,924,750 ns。
- `scenarios/inputBefore.json` 与 `scenarios/inputAfter.json` 经 `cmp` 无差异；S03 保存 1 份请求清单与 `scenarios/native/` 下 79 份原生 JSON。

### 5.1 命令行未执行的 13 个子项与对应证据

| 场景 | 未执行子项 | 独立证据与结论 |
| --- | --- | --- |
| E01 | 窗口尺寸、截图、滚动与可达性需要真实窗口和屏幕 | Debug 窗口运行 `gui/run-DD215B97-BC80-4ABE-B6EC-7B6935D2DD0E/` 完成 62 张截图，覆盖 1360×860、960×860、1360×640、960×640 与 1600×860，以及首页、帮助、模式、预览、空喜欢筛选、日期、单图、双图、模板、缓冲页、三套示例、长名称与中文名称、真实四张组和真实 136 对图库；Release 补充运行 `gui/run-06EB0DFB-96B3-4E35-A90A-FADE9C7E1ADE/` 保存 5 张截图并核对日期返回与窄窗口布局 |
| E02 | 多项拖放与 `NSOpenPanel` 选择器需要真实窗口事件 | Debug 窗口 `gui/run-7FB885D0-1DC0-4DE6-9E32-B3E7EE4BB278/` 通过 30 次进程内键鼠事件、0 次路由回退完成拖放区三处点击、`⌘O` 真实 `NSOpenPanel` 约束与取消、拒绝单文件拖入、真实目录提供者导入、文件变化失败页、重新导入选择器、关窗重开与健康 RAW 回退；Release 检查 `run-427BAB7A-DD53-45EC-A1F8-60343A7076BC` 通过 `homeView.verifyDrop` 与真实 `NSItemProvider` 验证两个目录同时传入时提示「请一次拖入一个照片文件夹」，并验证已有示例弹窗时新目录请求被忽略且原候选保持 `tokyoStreet` 11 张 |
| E03 | 画布平移与窗口事件另由窗口检查执行 | Debug 窗口 `gui/run-BB842BE2-3756-463F-BEFE-6590FE4B07DD/` 记录 `buttons=0 keys=79 router=0 images=9`，通过 `NSApp.postEvent` 投递窗口自身键鼠事件完成遮罩关闭、双击/三击去重、拖动、旋转、缩放、日期导航、单侧删除、模板确认、连续撤回、缓冲页点击、组合键和关窗重开；E03 集成检查另覆盖真实 RAW 预览 `1920×1280` 方向 8 校正为 `1280×1920`、开放全解码额度后升级到长边 2560、RAW 主图校正为 `4000×6000`、无缩略图 JPG 主图路径与 `f.HEIC` 主图索引 1 |
| E05 | 日期滚入视区、心形与手势提示需要真实界面 | Release 补充运行 `gui/run-06EB0DFB-96B3-4E35-A90A-FADE9C7E1ADE/` 验证 24 天图库选择最早日期与返回，保存 `shots/daysFirst-960x640.png`、`shots/daysReturn-960x640.png` 等截图；命令行的 E05 断言覆盖 `days/` 最早日期选择、离开返回与组内进度 |
| E09 | 键盘重复、组合键、输入法与鼠标多击序列需要真实按键窗口与事件监视器 | `windowMouse.swift` 与 `windowSupplement.swift` 在应用自身窗口中投递长按、重复键、组合键、三击/双击、`⌘O`、`⇧⌘Z`、小写 `⇧⌘z`、标记文本输入法组字、`smartMagnify(with:)` 回调；Release 补充运行记录 `buttons=0 keys=54 router=7 images=5`，7 次路由调用为失焦回退。实体触控板与自然滚动方向未实测 |
| E10 | `⌘O` 目录选择器与真实窗口关闭事件需要界面 | 上述 Debug 面板运行 `run-7FB885D0...` 实际打开并取消真实 `NSOpenPanel`、替换独立副本文件后重试、重新导入取消、关窗重开保留原失败页与喜欢状态、返回预览并显示健康 RAW；E10 集成检查另覆盖确认进度 `1/408` 时取消和关窗重开、三次首次分析取消后预览/挑选/关闭恢复、移走 JPG 的两次失败与重试新请求、候选弹窗期间根目录替换及同名新根拒绝 |
| S03 | 联调 App 的真实组内左右对比需要界面 | Release 联调构建 `gui/release-9AF02398-8C55-4950-8567-ED46C20895EE/similarity.log` 对应 `run-0B152974-B07C-4EC8-84A2-DF47F513306B/`：`buttons=0 keys=8 router=3 images=4`，四张真实样本、1 天、1 组、6 对，完成对比与截图；新 Release 构建 `gui/F230599D-AD11-43A0-9BF3-33CBB45E34E2/` 的 `run-38E9D445-96E3-4490-B711-D075E7EB2447/` 全量 136 张、27 组、9,180 对，完成组内左右对比、留右并撤回，日志记录 4 次失焦路由回退，其余路由调用来自辅助功能遍历未返回应用按钮（`buttons=0`）的控件回退 |
| S04 | 真实图库的 RAW 内嵌预览仅有 1920×1280，缺少其他分辨率实物 | 136 个真实 RAW 的内嵌预览均为 `1920×1280`，无长边低于 1600 的真实 RAW。`lowPair/small.JPG` 以 `1200×800` 存储、方向 8，默认最小值 1600 下 JPEG 被跳过并实际回退到健康 RAW 预览，随后升级到 2560；`rawHighMinimum`、`rawDecodeOnly`、`jpegOnly`、`rawPreviewOnly`、`coreDefault` 与 `emptySourceOrder` 均在 S04 通过。真实低分辨率 RAW 内嵌预览属于缺少实物条件 |
| S08 | `loadThousand` 负载需要 `--heavy` 或对应样本组 | 正式 Release 压力运行 `stress-A9BAE541-3068-4C7F-AC93-A1BE896E76E4/` 使用 `--heavy`，退出码 0；1,000 张同日、499,500 对、估算 1,942,282,894 字节超过 1,536 MiB，0.517 秒在进入核心前按 code 4 拒绝，原快照与选片历史保留并可实际撤回 |
| S08 | `loadSameDay` 负载需要 `--heavy` 或对应样本组 | 同一 `stress-A9...` 运行：408 张单日、83,028 对，耗时 1,050.823 秒，估算 785,390,278 字节，分析账本峰值 787,384,558 字节、解码峰值 213,522,626 字节，原生与发布逐日对数一致，峰值均在预算内 |
| S08 | `loadThreeDays` 负载需要 `--heavy` 或对应样本组 | 同一 `stress-A9...` 运行：408 张三日各 136 张、27,540 对，耗时 404.849 秒，估算 417,230,806 字节，分析账本峰值 419,225,902 字节、解码峰值 213,840,437 字节，原生与发布逐日对数一致，峰值均在预算内 |
| S10 | 带与不带联调参数启动 App、链接映射与静态归档逐成员核对由集成阶段的构建检查执行 | `verifyProduct.sh` 在 `verification-753F02A6...` 完成源码摘要、双配置双目标签名、24 张资源、18 归档 815 成员、架构、最低系统、动态依赖、实际链接对象和无检查符号核验，`check.exit = 0`；启动检查在 `bundle-B14DCA0B.../launch.log` 覆盖验收 Debug、Release 与解压应用各 1 个可见窗口并正常退出；联调/非联调提供者由 `run-820F5F08-6AEC-4D89-8CDD-FBB8E0F49551`（无参数 `dateOnly`）、`run-7EBBBE69-F8A2-4584-A24C-44E55B035ADC`（`--similarityIntegration` 真实四张 1 组 6 对）、`run-427BAB7A...`（新 Release 无参数 `dateOnly`）、`run-38E9D445...`（新 Release 带参数 `similarity` 136 张 27 组）分别核对 |
| S10 | 线程部分创建失败的回收与异常传播记录由核心任务提供，本检查不修改核心 | 未取得核心任务失败路径记录。`similarityCore/src/parallelFor.h` 在多工作线程创建失败时缺少已启动线程回收，应用保持每个阶段由调用线程与至多 1 个新工作线程执行（`featureThreads = 2`、`pairThreads = 2`）以规避该路径 |

E04 的快照侧变异检查另有一项口径说明：统一检查中「跨日成员」「重复成员」「遗漏成员」「跳过核心的快照带指纹」四个变异均被拒绝且保留原快照，但受变异辅助函数影响，这四项由更早的组 ID 或有序成员一致性分支拒绝，并非全部到达目标分支最深处的断言。为此新增独立定向检查 `combined/validatorCheck.swift`，直接调用生产 `groupingValidator.validate`，对 15 个用例（含上述四种目标分支、错来源、空组 ID、错组型、日期增删、整日倒序、正常组倒序、重复成员、按日覆盖、相似度组覆盖、回退数、正常组换唯一 ID、跳过核心带指纹，以及按日与相似度合法基线）逐一核对错误码与具体错误文本，结果 15 项通过、0 项失败、退出码 0，日志位于 `combined/validator2.log`。

### 5.2 独立专项检查

| 检查 | 证据位置 | 结果 |
| --- | --- | --- |
| 模块联合检查（示例四张组、模板、自动保留、连续撤回、重组） | `parentChecks/moduleCheck.swift`、`moduleRepeated.log` | 通过；示例图库通过生产加载器、分组和校验器验证，山野之行 19 张/3 天/`[9,7,3]`，东京街头 11 张/2 天/`[7,4]`，海岸漫游 11 张/2 天/`[9,2]` |
| 排队、预算、派生与单 ULP 检查 | `combined/queueCheck.swift`、`queue.log`、`boundary-19813D02-481D-4B15-9AA3-26311592438B.{log,exit}` | 通过；连续 5 次排队取消保持首项预留 4096 字节并在释放后晋升；1 字节预算拒绝 109,048 字节初始预留、10 MiB 预算拒绝 234,487,471 字节执行峰值，均按 code 4；接受 `1.0000000000000002` 并独立推导归一为 `1.0`，NaN、正无穷、负值、超过 1 ULP、组内判定错误、最低分/最低照片对/证据指纹/摘要顺序/回退数/照片对统计/不可用对归属错误按 code 6 拒绝，`computeFailed` 优先按 code 5；仅改独立副本 `one.RW2` 修改时间返回 code 3 及精确版本变化；结束时分析、回调、解码字节为 0 |
| 显示解码与缓存检查 | `combined/imagingCheck.swift`、`image-B0B872A1-B235-4091-9C54-A396E88F66CB/run.log`、`combined/cacheCheck.swift`、`cache-B12DA50B-CCE2-4A2C-8565-6E4F7539CDBC/` | 86 项显示检查通过；示例帧 0 逐像素一致，帧 1–3 按浏览器实际 CSS 矩阵与滤镜复测平均偏差 3.72、3.31、4.18（阈值 < 12）；RAW 预览冷启动 `1280×1920` 并提示低分辨率，开放额度升级到 2560；解码执行峰值 1、RAW 全解码峰值 1、等待键峰值 0、在途峰值 254,300,160 字节、可见图 3 份 52,469,760 字节，结束时额度归还、两个原片 SHA-256 一致；缓存检查覆盖命中前复核、JPG 变化精确隔离、RAW 主图与缩略图回退、根替换返回 code 3 `.root`、可见图和在途键归零 |
| 文件异常与变化矩阵 | `combined/fileCheck.swift`、`files-B5A40AA8-8EB2-45DA-AA98-B136D2595A34/`；`pickpickAppChecks/inputChangeScenarios.swift` | 39 项独立文件异常检查通过，覆盖 FIFO、`EMFILE`、取消、移走、替换、符号链接、等长改写、撤销权限与根替换；统一检查 E02 完整执行 8 个阶段 × 7 种变化的 56 组行为并核对阶段命中、拒绝或失效范围、原快照、历史、撤回与健康配对侧 |
| 会话取消与重组矩阵 | `combined/sessionMatrix.swift`、`session-A7EA6589-6CEE-4218-B360-9CFEF422A6FB/` | 全部通过，`result.exit = 0`；预算拒绝、重组后零张和一张待选、相同组保留历史并撤回均通过；真实图库在核心 136/136 张、0/9,180 对时取消 3 轮，取消至核心退出 23.077/21.501/21.481 ms，至资源归还 23.369/21.847/21.831 ms，主线程状态恢复约 32–34 μs；解码峰值 226,916,352、分析峰值 395,350,316、回调峰值 4,696,304 字节，最终执行位、等待项与账本全部归零 |
| 原生边界专项 | `parentChecks/nativeCheck-020230A8-F0AA-4253-9BD5-635C4C9DBF24/` | Debug 构建 37.8 秒；S04 通过 324 项、未执行 1 项，S05 通过 29 项，S06 通过 89 项；覆盖 FIFO 替换、未选用 RAW 失效、RAW 权限变化、核心返回后变化、整批复核与单张读取描述符耗尽（code 4，未误隔离输入，恢复后重试成功）、两线程资源错误与输入变化交错（先 code 4，同时保留 `P1004658.RW2` 版本与根身份变化）、旧 RAW 分析取消后预览排队升级并仅发布新请求 |
| 迟到交付与发布边界 | `pickpickAppChecks/deliveryScenarios.swift`、`delivery-091EBCFB-51AE-4C89-B1F1-2026605027E2/` | E03、E04、S06 与附加 E12 通过，`0 个场景失败，0 个场景未执行`；覆盖同 revision 旧请求发布在 `.beforePublish` 暂停、取消后新快照先发布再释放旧的（旧请求为 `.cancelled`）、已复核图像在移走副本后交付被拒为 `.invalidated`、同 revision 已取消请求的精确变化仍登记、重新导入后旧 revision 迟到通知被忽略 |
| 输入 DTO 检查 | `pickpickAppChecks/requestScenarios.swift`、统一运行 S01/S02 | S01 通过 45 项，核对真实 136 张请求的根路径、设备/inode、照片顺序、拍摄时间与偏移、源版本、尺寸与方向；S02 通过 38 项，核对 g.JPG、secondary.JPG、original.JPG 的 JPEG/RAW 来源、时间、顺序、混合未知日与全部未知日（全部未知时核心调用为零、原生落盘为零） |
| 真实图库发布与原生对照 | `publication-4C46D9C0-4064-42E3-B1A7-C840A73DED9A/`；`fullPublish-2F384907-993A-4B0A-8314-09FBE000B6A2/`；统一 S03 | 分别完成 1,918 项、808 项、835 项同次原生与发布逐字段核对；三个目录口径独立，不合并统计 |
| 全规模负载压力 | `stress-A9BAE541-3068-4C7F-AC93-A1BE896E76E4/` | Release 正式检查，`driver.exit = 0`；`E04` 通过 97 项、未执行 1 项，`E11` 通过 15 项，`S08` 通过 15 项；附加 E12 原片核对通过；具体数据见 §6 |
| 独立单图预算与核心中变化 | `combined/inProgressCheck.swift`、`parentChecks/continuous-8F395968-D6AF-43E5-B822-63D632989042/` | 退出码 0，139.26 real、254.22 user、4.44 sys，最大常驻内存 918,880,256 字节，峰值内存占用 924,468,928 字节；8 位输出旧图 69,959,680 字节、目标 96,000,000 字节、固定缩略图 276,480 字节、可见额度 109,051,904 字节，升级命中「保留旧图」，缩放和切图仍可用；独立副本核心计算期间移走 RAW 返回 code 3，错误消息包含精确文件与 errno 2，原清单/历史/定位保留、健康 JPEG 可读、撤回成功、资源归零 |
| 分组校验定向检查 | `combined/validatorCheck.swift`、`validator2.log`、`validatorCheck` | 15 项通过、0 项失败、退出码 0；命中目标分支：错来源、空组 ID、错组型、日期增删、整日成员与正常组倒序、正常组成员倒序、重复成员、跨日成员、按日遗漏（正常组未覆盖全日）、相似度组遗漏（照片未恰好归属一个分组）、回退数错误、正常组换唯一 ID、跳过核心快照带指纹，另含按日与相似度合法基线 |
| 原片全周期核对 | `parentChecks/originalFilesBefore.txt`、`acceptance-3920.../originalFilesAfter.txt` | 272 个真实源文件逐一计算 SHA-256、大小与纳秒修改时间，读取前后再次核对 inode/mtime/size；前后清单经 `cmp` 完全一致，SHA-256 均为 `1a018946088f20eae57adad2637e37fd5c548ca75c9f1dfadac40fb1cf85d23c` |
| 未变动验收样本核对 | `acceptance-3920.../fixtureCheck.json` | 对样本清单中带记录摘要的 107 个未变动普通文件复核摘要、大小与纳秒修改时间全部一致；407 个无摘要或不可读条目包括 `scan/link.JPG` 符号链接、405 个 `load/` 副本（清单注明未逐个计算摘要）与 `accessDenied/pair.JPG` 权限撤销样本；208 个 `changes/` 文件为有意变化样本，未纳入未变动核对 |

## 6. 性能与资源测量

各目录使用独立进程或不同检查程序，测量口径和峰值含义不同，以下按目录分列。

| 测量口径 | 输入与操作 | 耗时 | 内存与额度 |
| --- | --- | --- | --- |
| 独立正式提供者 `combined/full.*` | 136 张全量分析，另含取消、未知日与预算分支 | 全量分析 121.6 秒；完整程序 265.14 秒 | 最大常驻内存 928,514,048 字节；峰值内存占用 834,094,640 字节；分析账本峰值 395,350,316 字节；解码峰值 224,442,368 字节；结束余额 0 |
| 独立发布 `publication-4C46...` | 136 张实际 `appStore` 发布，同次原生对照 | 128.41 秒 | 1,918 项一致；资源账本余额归零 |
| 独立 S03 `fullPublish-2F...` | 136 张同次原生与发布对照 | 129.20 real（分析 120.7 秒） | 最大常驻内存 2,131,083,264 字节；808 项一致；退出码 0 |
| 统一复验 S03 `acceptance-3920...` | 136 张正式分析，同次 835 项对照 | 126.4 秒 | 估算峰值 394,539,916 字节；原生整批 2 次/544 源/7,327,833 ns；单张前后复核 12,177,622 ns、11,423,457 ns |
| 会话取消矩阵 `session-A7EA...` | 真实图库核心运行至 136/136 张、0/9,180 对时取消 3 次 | 取消至核心退出 23.077/21.501/21.481 ms；至资源归还 23.369/21.847/21.831 ms | 主线程状态恢复约 32–34 μs；解码峰值 226,916,352 字节；分析峰值 395,350,316 字节；回调峰值 4,696,304 字节；余额 0 |
| 显示解码 `image-B0B8...` | RAW 预览冷启动/升级、方向 1–8、示例帧、缓存与迟到交付 | 86 项通过 | 解码执行峰值 1、RAW 全解码峰值 1、等待键峰值 0、在途峰值 254,300,160 字节；可见图 3 份 52,469,760 字节；交付后额度归还 |
| 浏览与双图压力优化前 `browse-202F45A5...` | 每轮 408 张缩略图与 34 张主图，3 轮，每轮取消重进 3 次，另双图升级 | 42.76 秒 | 最大常驻内存 1,478,180,864 字节；解码账本峰值 288,000,000 字节 |
| 浏览与双图压力优化后 `browse-6281E006...` | 相同 3 轮浏览、取消重进与双图升级压力 | 43.70 秒 | 最大常驻内存 680,034,304 字节（约 649 MiB）；解码账本峰值 209,879,040 字节；普通浏览在途峰值 53,299,200 字节、执行峰值 2、等待键峰值 11、在途键峰值 13；缩略图缓存峰值 66,977,280 字节、主图缓存峰值 262,338,560 字节；双图每侧旧图 69,959,680 字节、固定缩略图 276,480 字节、单侧额度 108,003,328 字节，两侧保留旧图，可见图峰值 140,195,840 字节，最终无遗留等待或可见图 |
| 统一复验 E11 `acceptance-3920...` | 408 张图库连续 3 轮，每轮 408 张缩略图、34 张主图、取消重进 3 次 | 每轮约 14.0–14.5 秒 | 进程常驻内存峰值 2,095 MiB；在途峰值 53,299,200 字节；缩略图缓存峰值 66,977,280 字节、主图缓存峰值 262,338,560 字节；双图升级保留现图，队列排空 |
| 独立单图与核心中变化 `continuous-8F...` | 136 对独立副本，单图升级预算压力、核心计算期间移走 RAW | 139.26 real | 最大常驻内存 918,880,256 字节，峰值内存占用 924,468,928 字节 |
| 早期独立负载 `combined/loadOutput/` | 408 张单日 83,028 对；408 张三日本日各 136 张共 27,540 对；1,000 张单日 499,500 对 | 单日 999.26 秒；三日 404.35 real；千张预算拒绝 | 单日最大常驻内存 1,095,024,640 字节、峰值内存 1,043,302,056 字节、分析峰值 787,297,954 字节、解码峰值 215,241,988 字节；三日最大常驻内存 921,600,000 字节、峰值内存 824,018,480 字节、分析峰值 419,139,298 字节、解码峰值 213,840,437 字节；千张估算 1,942,120,786 字节，在核心前拒绝 |
| 正式压力 `stress-A9BA...` 整进程 | `--only E04,E11,S08 --heavy`，含 3 次大负载、浏览与取消 | 1,617.7 秒 | 整进程累计常驻内存峰值 2,973,483,008 字节（属于整次压力程序，不能作为单次核心分析峰值） |

正式压力 `stress-A9BA...` 中 S08 的三个负载明细：

| 负载 | 照片/日期/照片对 | 耗时 | 估算字节 | 分析账本峰值 | 解码峰值 | 结果 |
| --- | --- | --- | --- | --- | --- | --- |
| `loadThousand`（请求 `9FFC1E02-F58B-4DDB-8542-A2EA9330EE10`） | 1,000 张 / 1 天 / 499,500 对 | 0.517 秒 | 1,942,282,894 | 4,746,304（该次请求在进入核心前已拒绝） | 0 | 估算超过 1,610,612,736 预算，进入核心前按 code 4 拒绝，原快照与历史保留并实际撤回 |
| `loadSameDay`（请求 `B8E28118-AF43-4D49-8B80-AF414EE9F702`） | 408 张 / 1 天 / 83,028 对 | 1,050.823 秒（核心进入至退出 1,050.588 秒） | 785,390,278 | 787,384,558 | 213,522,626 | 原生与发布逐日对数一致，峰值在预算内；回调峰值 1,994,280；Swift 整批复核 7,311,625 ns、6,374,458 ns；原生整批 2 次/816 源/14,197,874 ns，读取前后 408 次/33,511,425 ns 与 408 次/32,786,205 ns |
| `loadThreeDays`（请求 `97C2F23A-62A5-4CDA-ABD0-1D14940CB10E`） | 408 张 / 3 天 / 27,540 对 | 404.849 秒（核心进入至退出 404.618 秒） | 417,230,806 | 419,225,902 | 213,840,437 | 原生与发布逐日对数一致，峰值在预算内；回调峰值 1,995,096；Swift 整批复核 7,027,458 ns、19,091,458 ns；原生整批 2 次/816 源/15,498,459 ns，读取前后 408 次/30,889,965 ns 与 408 次/31,120,841 ns |

## 7. 实施问题与修复记录

### 7.1 核心接入与资源问题

1. **Debug 独立分析触发 OpenCV 断言**：错误为 `mat.inl.hpp:688 elemSize() Assertion failed: res != 0`，根因是 `similarityCore/src/featureExtractor.cpp:270` 对空弱纹理描述子调用 `elemSize()`。在主仓库与实施副本的 `pickpickApp/bridge/CMakeLists.txt` 中仅为 `similarityCore` 静态目标添加 `$<$<CONFIG:Debug>:NDEBUG>`，桥接与应用保留调试检查；Debug 重建后 2 张、12 张真实照片分析通过。核心源码保持只读。
2. **单 ULP 上界**：`decisionPolicy.cpp` 加权和为 `1.0000000000000002`，`groupAssembler.cpp` 以严格小于更新最低分、并列保留首次记录。桥接只额外接受 `std::nextafter(1.0, 2.0)`，在输出 DTO 时归一为 `1.0`，保留原始最低分与照片对，并在文档、S03 与专项检查中同时验证接受与拒绝边界。
3. **异步回调状态生命周期**：真实 Swift 联调中分析完成后释放回调状态引发崩溃；`similarityBridge.mm` 的 `forwardProgress`、`drainProgress`、`deliverTerminal` 改为按值持有 `std::shared_ptr<taskState>`，由异步 block 持有任务状态。
4. **整批复核额度自锁**：桥接与平台图像源曾重复申请唯一 `batchVerification` 执行位；改为桥接前后直接调用 `platformImageSource::verifyBatch()`，内部以 `decodeKey = nil`、`bytes = 0` 申请并归还。
5. **分析队列挂起**：`resourceCoordinator.takeReadyAnalysis()` 原先在空队列时也可能等待；改为 `NSCondition`，空队列立即返回 `nil`，仅第二项已接管而首项未交接时挂起，接管、取消、晋升均唤醒等待者。
6. **像素与执行额度所有权**：`platformImageSource.mm` 以 `ownedImage` 管理 `CGImageRef`，用 `std::optional<leaseGuard>` 保护执行额度，`guard.handOver()` 后由共享指针删除器唯一释放像素与额度，消除异常返回泄漏路径。
7. **检查子代理超时**：`checks` 子代理运行超过 9,000,000 ms 后失败，采样确认 `similarityScenarios.swift` 的 `sourceText` 与 `codeText` 无条件递归。父会话读取工作流收据与遗留源码，导入三份检查文件并改为读取 `failure?.code.rawValue ?? -1` 与 `summary?.usedSource?.rawValue ?? "无"`。

### 7.2 显示、文件与状态一致性问题

1. **可见图与预算预检**：`photoImageService.swift` 按共享像素缓冲识别可见图租约，同一缓冲只计费一次，最后持有者释放时归还；双图扣除缩略图固定占用后平分剩余可见额度；`deliver(plan:)` 在实际解码前估算输出字节，不足时先降档或保留现图，跳过解码时仍复核来源。`photoCanvas` 捕获 `.resolutionLimited` 并提示「分辨率受限，已保留当前图像」。
2. **缓存命中与 RAW 升级**：缓存命中前通过 `verifiedFile.open` 与 `handle.revalidate(root:)` 复核源与根目录，变化时按 `invalidate(failure.inputChanges)` 隔离；RAW 预览读取前申请资源，升级期间保持预览字节计费，传递资源与取消错误，只有活动且未结束的解码任务可写缓存；默认缩略图遇到 `.unavailable`、`.invalidated` 尝试健康配对侧。
3. **安全读取与错误归类**：`verifiedFile.swift`、`folderScanner.swift`、`metadataReader.swift` 统一使用 `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` 与立即 `fstat`，核对根目录、文件身份和完整版本；读取大小不超过扫描时大小，锁内保存 `readFailure`，提前 EOF 按 `EIO` 记录，`revalidate(root:)` 先复核完整版本与根目录再抛出读取错误；`taskBoundary.check(changes:)` 确保取消时仍上报已确认变化；元数据修改时间使用整数秒避免纳秒舍入跨秒或跨日；`verifiedFile` 检查配置增加 `.beforeOpen`、`.beforeVerification` 观察点。
4. **应用状态与迟到交付**：`appStore` 捕获 `libraryFailure` 时优先登记 `inputChanges`，交付时按实际 `.jpeg`、`.rawPreview`、`.rawDecode` 复核来源；`librarySession.swift` 中发布前核对活动请求、revision、根身份和失效状态，已取消同 revision 请求的已确认变化仍登记，新 revision 忽略旧版本通知；`beforeImageDelivery`、`beforeFailureDelivery` 供检查程序暂停真实交付路径。`invalidateCandidate` 先清空候选及关联弹窗再取消任务与协调器等待，使用 `panel?.cancel(nil)` 替换 `close()`，避免迟到选择器回调；重新导入目录可用性查询移出 MainActor；`canStartCandidate(reimport:)` 仅对明确重新导入放行 `.failure`。
5. **输入与界面修正**：缓冲页对 `⌘O`、`⇧⌘Z` 与大小写事件不误触撤回或返回，`performMenu(_:)` 检查非重复及严格 `.command` 修饰；组合键忽略 Control/Option 组合，页签、弹窗与忙碌任务下不处理滑动，分析页 Esc 触发取消，方向处理为 `scroll.inverted ? -1 : 1`；预览胶卷高度与短胶卷宽度收紧，模板弹窗高度修正，喜欢按钮文案与间距修正，单张相似组卡片左对齐并限制最大宽度 520，日期侧栏在 960×640 下保持单行并滚入视区；示例帧变换统一由显示解码服务执行，色值按 `0xRRGGBBAA` 解析；应用委托以 `withExtendedLifetime(delegate)` 维持生命周期。
6. **检查基础设施**：文件进度正式构建按约 100 毫秒限频，检查构建保留每次事件，钩子移至状态更新后；检查配置登记仅在 `.beforeProvider` 写一次并在原生侧消费后删除，避免默认配置覆盖专项检查；Swift 复核追踪改为单次 `FileHandle.standardError.write` 写完整行，S05 按请求排序并核对进入/退出/完成；新增 `requestScenarios` 观察实际桥接 DTO 并在同次分析保存原生 JSON；`lowPair/small.JPG` 统一为 `1200×800` 存储并保留方向 8；检查输出目录必须为空且不得位于只读图库或应用包内，输入前后清单以 `.withoutOverwriting` 保存。

### 7.3 验收流程修复与 GUI 验证发现

1. **外层脚本退出异常**：首次统一验收 `final-1AD87230-86C9-421D-9FA8-916D3B1C0DAE/` 的 22 个场景结果文件均为 `passed`，但执行期间父会话修改了正在被 Bash 读取的 `buildAndCheck.sh`，导致外壳继续读取到变更后的字节偏移并报告 `line 29: ... No such file or directory`，`driver.exit = 1`、`run.time` 被覆盖。修复方式为每次将驱动脚本复制到全新输出目录后再执行；`acceptance-3920...` 退出码 0，原失败目录保留。
2. **追踪输出交错**：首次统一运行的 `production-trace.log` 出现 `swiftVerifanalysis` 拼接记录，S05 偶见进入 0 次、退出 1 次。Swift 追踪改为单次标准错误整行写入，S05 增加逐请求完整性与异常列表断言；固定脚本复验后 1,305 行全部合法，S05 29 项通过、异常列表为空。
3. **四张真实样本 GUI 异常**：旧 GUI 联调运行 `run-15DC48DC-E1C0-4EEF-BCC0-73F68D90AE70` 在 `realFour 扫描` 失败，截图显示当时仍停留在「东京街头」示例图库弹窗（11 张）。根因是临时窗口驱动 `runLibrary` 只等待任意 `.mode` 弹窗出现，前序示例检查的弹窗尚未关闭时读到了旧候选；产品逻辑按规则忽略弹窗期间的新目录请求。修正临时驱动为先验证无旧候选、关闭示例弹窗后核对候选根目录、照片数和警告，并新增多目录提供者拒绝与弹窗拦截断言；`run-427BAB7A...` 和 `run-38E9D445...` 均通过，`sameDay/quartet` 四个文件与真实图库 136 张均核对一致。
4. **状态与布局复核**：GUI 辅助功能遍历在本机环境未返回应用按钮（`buttons=0`），因此控件入口使用 `router.perform` 回退并单独计数；鼠标和键盘检查改用 `NSApp.postEvent` 投递窗口自身事件，在 `run-BB842BE2...` 与 `run-7FB885D0...` 中实现 `router=0`。Release 补充检查 `run-06EB0DFB...` 记录 54 次事件与 7 次失焦路由回退。

## 8. 代码审核与模型限制

原实施要求全部子代理统一使用 `magpie/71/MiniMax-M4:max`。应用实施由 15 个独立模块完成，其中 14 个正式返回 `ready`（`decisions`、`sources`、`grouping`、`resources`、`project`、`pixels`、`native`、`gallery`、`viewer`、`fixtures`、`imaging`、`shell`、`provider`、`session`），`checks` 超时后由父会话接管；全部模块已导入主工程并按 §7 修订。

两轮独立只读代码审核均因指定模型服务不可达而失败，未产生审核结论：

- 第一轮工作流 `686063e0-d897-49d8-96aa-e17e29eabd1c`：原生与资源审核子代理 `63ecc801-e614-404e-af21-60b7213a3e7d`、交互与会话审核子代理 `998a4c72-292b-4114-95d7-e7bd0454e930`。
- 第二轮工作流 `18119d89-c028-42a8-9d03-0cb3c3fb5293`：原生与资源审核子代理 `99f3ad61-e3f5-4b53-b969-0d3528c37feb`、交互与会话审核子代理 `1878c8d9-6674-47b6-926f-4165d0a0818d`。
- 四份输出均仅有错误信息：`71: Post "http://10.168.1.71:4090/v1/chat/completions": dial tcp 10.168.1.71:4090: connect: no route to host (502: you can retry your request)`。失败收据与输出已读取，未擅自切换审核模型。
- 当前轮次的缺陷排查、修复及复验由父会话在本机完成，证据见 §5、§6、§7；上述两轮不构成独立审核通过结论。
- `code-reviewer` 技能引用的 `/Users/wilbur/.pi/agent/skills/code-reviewer/references/swift-swiftui.md` 不存在（`ENOENT`），主技能文件可用，未影响本地实施与验证。

## 9. 未执行条件与剩余限制

1. **系统辅助功能、录屏与全局事件权限未授予**：`AXIsProcessTrusted()`、`CGPreflightScreenCaptureAccess()`、`CGPreflightPostEventAccess()` 均返回 `false`。GUI 验收通过 Launch Services 打开独立构建的真实应用窗口，截图使用视图 `cacheDisplay`，键鼠输入使用 `NSApp.postEvent` 投递窗口自身 `NSEvent`，部分控件入口与失焦步骤记录为直接路由调用。实体触控板、自然滚动方向、硬件 `smartMagnify` 手势、外部程序全局拖放与真实系统级输入未实测；`smartMagnify(with:)` 由检查程序直接调用验证回调路径。
2. **启动激活状态**：`launchCheck` 以 Launch Services 启动、等待 1.6 秒后采样；Debug 构建与解压包采样时 `isActive = true`，Release 与分发复制包采样时 `isActive = false`，所有运行均 `isFinishedLaunching = true`、存在 1 个可见普通窗口并正常退出。GUI 流程中部分面板步骤曾因前台焦点丢失改用路由，日志已逐次打印并在表格中记录次数。
3. **缺失真实样本**：授权图库无 CR2 文件；136 个 RAW 内嵌预览均为 `1920×1280`，没有长边低于 1600 的真实 RAW 内嵌预览；本机 ImageIO 不提供 `public.heif` 独立写入目标，`lake.HeIf` 经 `public.heic` 写出后读回容器类型为 `public.heif`，该样本用于有效 HEIF 容器与主图索引 1 的读取验证，非 HEVC 编码 HEIF 实物的生成路径未验证。
4. **核心线程与 Debug 兼容**：`similarityCore/src/parallelFor.h` 在首个工作线程之后创建工作线程失败时缺少已启动线程回收，可能触发 `std::terminate`；核心任务未提供其修复和失败路径证据，应用固定每阶段总线程数 2 以规避该路径。Debug 核心依赖应用 CMake 为 `similarityCore` 目标添加 `NDEBUG` 绕过空描述子断言，核心源码的该断言行为保持原样。核心标定使用 8 个照片对线程耗时 45.7 秒，应用使用 2 个线程后同一真实图库分析耗时约 121–143 秒。
5. **算法召回**：`docs/report/20261222_duplicateDetectionCalibration.md` 记录 327 个期望相似对中命中 97 对（29.7%）、漏分 230 对；应用不修改核心阈值，分组数量变化需由核心任务重新标定。
6. **签名与分发**：应用为本机 ad-hoc 本地签名，未配置 Developer ID 与公证。可在当前机器直接运行，跨机器分发需要重新签名并完成 Gatekeeper 所需公证。
7. **Git 状态**：仍处于 `dev` 分支，`pickpickApp/`、`pickpickAppChecks/`、`pickpick.xcodeproj/`、`similarityCore/`、`3rdPart/`、`docs/design/similarityIntegration.md`、`docs/plan/`、`docs/report/` 为未跟踪文件；`.tmp/` 通过 `.git/info/exclude` 忽略。本轮未执行提交、切换分支或删除操作。
8. **样本摘要核对范围**：真实图库 272 个源文件完成 SHA-256、大小、纳秒修改时间的全周期前后核对；验收样本中 107 个带记录摘要的未变动文件完成摘要核对，405 个负载副本在样本清单中标注未逐个计算摘要，另有符号链接与权限撤销样本及 208 个有意变化样本单独覆盖。

## 10. 证据索引

| 路径（相对 `/Users/wilbur/project/pickpick`） | 内容 |
| --- | --- |
| `.tmp/appFramework/Release/20261223/pickpick.app`、`pickpick.app.zip` | 最终 Release 应用与压缩包 |
| `.tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/` | 最终固定脚本构建、统一场景、追踪、原生 JSON、请求清单、原片核对、产品核验与分发校验 |
| `.../acceptance-3920.../verification-753F02A6-CB99-4096-8683-CCA43626AD19/` | `verifyProduct.sh` 核验日志、`check.exit = 0`、链接与平台记录 |
| `.../acceptance-3920.../distribution-5B078FB6-5447-4351-8BA0-0031E8268F2E/` | 解压校验、`package.sha256`、解压包启动日志 |
| `.tmp/appFramework/parentChecks/originalFilesBefore.txt`、`acceptance-3920.../originalFilesAfter.txt` | 272 个真实原片全周期基线及最终清单 |
| `.tmp/appFramework/parentChecks/product-4C505C8A-7483-4920-A78D-0ADFE4A4F67A/` | 窄窗口修正后完整构建、产品核验、双配置专项、严格语法与 Objective-C++ 检查证据 |
| `.tmp/appFramework/parentChecks/combined/validatorCheck.swift`、`validator2.log` | 分组校验 15 个目标分支定向检查 |
| `.tmp/appFramework/parentChecks/combined/inProgressCheck.swift`、`continuous-8F395968-D6AF-43E5-B822-63D632989042/` | 单图升级预算与核心期间 RAW 移走检查 |
| `.tmp/appFramework/parentChecks/combined/`（`fileCheck`、`sessionMatrix`、`browseCheck`、`imagingCheck`、`cacheCheck`、`queueCheck`、`loadCheck`、`publishCheck`） | 独立专项检查源码、二进制与日志 |
| `.tmp/appFramework/parentChecks/publication-4C46D9C0-4064-42E3-B1A7-C840A73DED9A/`、`fullPublish-2F384907-993A-4B0A-8314-09FBE000B6A2/` | 发布对照与独立 S03 复测 |
| `.tmp/appFramework/parentChecks/stress-A9BAE541-3068-4C7F-AC93-A1BE896E76E4/` | `--heavy` 正式压力运行、逐日负载日志与追踪 |
| `.tmp/appFramework/parentChecks/nativeCheck-020230A8-F0AA-4253-9BD5-635C4C9DBF24/`、`delivery-091EBCFB-51AE-4C89-B1F1-2026605027E2/` | 原生边界与迟到交付专项 |
| `.tmp/appFramework/parentChecks/gui/run-DD215B97-BC80-4ABE-B6EC-7B6935D2DD0E/`、`run-BB842BE2-3756-463F-BEFE-6590FE4B07DD/`、`run-7FB885D0-1DC0-4DE6-9E32-B3E7EE4BB278/`、`run-06EB0DFB-96B3-4E35-A90A-FADE9C7E1ADE/` | Debug 全尺寸截图、键鼠事件、真实面板与 Release 补充窗口检查 |
| `.tmp/appFramework/parentChecks/gui/verification-F0FC844F-34DF-499F-B5B9-11B0E52379D6/`、`gui/release-9AF02398-8C55-4950-8567-ED46C20895EE/` | 联调/日期提供者 GUI 入口与结果索引、旧四张样本异常与复测记录 |
| `.tmp/appFramework/parentChecks/gui/F230599D-AD11-43A0-9BF3-33CBB45E34E2/` 与 `gui/run-427BAB7A-DD53-45EC-A1F8-60343A7076BC/`、`gui/run-38E9D445-96E3-4490-B711-D075E7EB2447/` | 新 Release 联调构建的弹窗/多目录检查、日期模式四张、相似度模式全量 136 张 GUI 验证 |
| `.tmp/appFramework/parentChecks/final-1AD87230-86C9-421D-9FA8-916D3B1C0DAE/` | 首轮统一检查场景结果与驱动异常原始记录 |
| `.tmp/appFramework/parallelDev/` | 15 个模块独立实施目录、共享源码副本及子代理检查记录；主仓库源码已按 §7 修订，禁止反向覆盖 |
| `docs/plan/20261222_appFramework.md`、`docs/design/similarityIntegration.md` | 应用开发方案、正式接入对接与验收规则 |

## 11. 临时文件处置清单（待确认，未删除）

本轮未执行 `rm`、`os.remove` 或自动清理。以下为本阶段新产生或保留的临时验收产物，均在 `.tmp/appFramework/` 下；如需释放磁盘，请确认要清理的目录，确认后仅处理指定项：

| 临时项目 | 说明 |
| --- | --- |
| `.tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/` | 最终构建、场景输出、副本、验收报告主要证据，约 11 GiB |
| `.tmp/appFramework/parentChecks/continuous-8F395968-D6AF-43E5-B822-63D632989042/` | 单图预算与核心期间变化独立副本及检查产物，约 5.2 GiB |
| `.tmp/appFramework/parentChecks/gui/F230599D-AD11-43A0-9BF3-33CBB45E34E2/`、`gui/run-*` | 新 GUI 联调构建、运行产物与截图 |
| `.tmp/appFramework/parentChecks/combined/validatorCheck.swift`、`validatorCheck`、`validator2.log`、`inProgressCheck.swift` | 本阶段新增独立检查源码、二进制与日志 |
| `.tmp/appFramework/parentChecks/verifyFiles.mjs` | 原片与验收样本核对脚本 |
| `.tmp/appFramework/Release/`（含 `20261223/` 与较早版本） | 可运行应用与 ZIP 交付物，建议保留 |
| 既有 `.tmp/appFramework/parentChecks/` 其他子目录（`stress-A9...`、`product-4C...`、`final-1A...` 等）与 `.tmp/appFramework/parallelDev/` | 既有验收证据与并行实施副本，占用较大，是否保留按其证据价值确认 |

本轮工作结束。

## 12. 清理与本机重新安装记录（2026-12-23）

根据用户确认执行以下清理，保留项和只读源码未触及：

- 清理 `.tmp/appFramework/parentChecks/acceptance-3920E846-0582-446A-B758-9B287DF62329/`（约 11 GiB）、`.tmp/appFramework/parentChecks/continuous-8F395968-D6AF-43E5-B822-63D632989042/`（约 5.2 GiB）、`.tmp/appFramework/parentChecks/gui/F230599D-AD11-43A0-9BF3-33CBB45E34E2/`、`gui/run-*` 共 28 个运行目录、`parentChecks/combined/` 下本阶段新增的 `validatorCheck*`、`validator-1.log`、`validator2.log`、`validatorBuild*.log`、`inProgressCheck.swift`，以及 `parentChecks/verifyFiles.mjs`。§5、§6、§10 中对应路径为清理前的历史证据记录；`Release/20261223/`、`parallelDev/` 及其余既有验收目录按原建议保留，未删除。
- 卸载旧 `/Applications/pickpick.app`（版本 1.2.3，Bundle ID `Wilbur.pickpick`），并清理 `~/Library/Containers/Wilbur.pickpick` 与 `~/Library/Preferences/Wilbur.pickpick.plist`（旧偏好中含 `rawViewer.displaySource` 项）。
- 以当前源码和全新 DerivedData、全新 `PICKPICK_LINK_DIR` 重新构建 Release `pickpick` 目标：`xcodebuild -project pickpick.xcodeproj -scheme pickpick -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath <新目录> SWIFT_VERSION=6 SWIFT_STRICT_CONCURRENCY=complete SWIFT_TREAT_WARNINGS_AS_ERRORS=YES CODE_SIGN_IDENTITY=- PICKPICK_LINK_DIR=<新目录> LD_GENERATE_MAP_FILE=YES build`。构建日志位于 `.tmp/installBuild-C9843AD2-5CB4-46DE-AC9A-269ECBD918E5/build.log`，结果 `BUILD SUCCEEDED`，仅有 AppIntents 元数据提取警告 1 条；CMake 重新生成 18 个静态归档、815 个成员、不兼容 0，链接检查通过，链接映射包含 `libsimilarityCore.a(similarityAnalyzer.cpp.o)` 与 `libopencv_core.a`，架构 arm64，最低系统 macOS 14.0，24 张 WebP。
- 安装到 `/Applications/pickpick.app`：版本 1.0（构建号 1），Bundle ID `Wilbur.pickpick`，约 19 MiB，`codesign --verify --strict --verbose=2` 通过，与本次构建产物 `diff -qr` 逐文件一致；可执行文件 SHA-256 为 `1e38442e2fa6aea23b4b85aa9df7aa7b471b7a092ee0b66efd2e9cf74b53838c`。
- 启动核验：通过 Launch Services 启动 `/Applications/pickpick.app`（PID 16185），`isFinishedLaunching = true`、`isActive = true`、可见普通窗口 1 个（1360×892），随后正常退出；退出后用户主目录无 `Wilbur.pickpick` 容器或偏好残留。
- 本次安装构建缓存保留于 `.tmp/installBuild-C9843AD2-5CB4-46DE-AC9A-269ECBD918E5/`（约 164 MiB）与 `.tmp/currentInstallBuildPath.txt`，未删除，待后续确认。
