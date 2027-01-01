<!--
version: 1.0
author: wilbur
decription: 分析历史的跨平台调研、存储边界、接入位置与验收场景
-->
# 照片分析历史方案

## 范围

本次先在 Windows 实现。每个真实文件夹保留最近一次有效的相似度分析及对应的挑选进度。用户可以从首页的分析历史重新打开文件夹，也可以照常拖入或选择原目录。每次打开都要扫描并复核原片，符合复用条件时跳过特征提取、候选检索、照片对比较和聚类。原有的模式选择保留。

## 平台调研

以 `master` 的 `feb10b2` 为基线。两端共享 [similarityCore](../../core/similarityCore/include/similarityCore/similarityAnalyzer.h)，由平台提供图像读取和近邻匹配。共享核心返回按日分析结果和算法指纹。图库身份、扫描、结果发布、选片状态、窗口生命周期均由平台应用管理。

| 环节 | Windows | macOS |
| --- | --- | --- |
| 目录与配对 | [scan.rs](../../apps/windows/crates/pickpick-platform/src/scan.rs) 取得卷与 128 位文件标识，按 ASCII 小写配对，扫描时读取拍摄时间 | [folderScanner.swift](../../apps/macOS/pickpickApp/services/folderScanner.swift) 按设备与 inode 复核，配对区分大小写，分析前补齐元数据 |
| 标识 | [ids.rs](../../apps/windows/crates/pickpick-core/src/ids.rs) 使用卷路径、小端长度前缀，修订号为 `SessionId` | [photoModels.swift](../../apps/macOS/pickpickApp/models/photoModels.swift) 使用目录路径、大端长度前缀，修订号为 `UUID` |
| 会话 | [session.rs](../../apps/windows/crates/pickpick-ui/src/session.rs) 的 `accept_candidate` 接受新图库时清空 `snapshot` 与 `reviews`，`enter_pick` 发起分析 | [appStore.swift](../../apps/macOS/pickpickApp/app/appStore.swift) 的 `accept` 建立新会话并清空 `snapshot`、`analysisSnapshot` 和 `reviews`，`runAnalysis` 调用分析服务 |
| 结果校验 | [grouping_validate.rs](../../apps/windows/crates/pickpick-core/src/grouping_validate.rs) 复核请求、日期、组成员、照片摘要及照片对统计 | [groupingValidator.swift](../../apps/macOS/pickpickApp/services/groupingValidator.swift) 绑定当前图库、请求、修订及分组来源 |

单独抽取 C++ 存储库可以共用读写格式。两端仍要分别转换目录身份、分组、选片事务和请求标识，增加 Windows C ABI 与 macOS Objective-C++ 两套接口。当前使用场景是同一台机器上继续挑选。采用两套平台存储实现，共用下述恢复条件和验收场景。保留既有 ID 与配对语义，无需在两端间转换历史文件。

## 数据与恢复条件

1. 按图库标识定位记录。历史列表中的路径只用于重新发起导入，原片访问一律使用本次扫描结果。相同末级目录名、同名照片和新建的同路径目录仍须分别核验。
2. 复用条件包括根目录身份、照片集合及配对、源文件身份和版本、拍摄时间、分析配置和存储格式。文件版本沿用现有扫描信息，包括字节数、修改和变更时间。用户增加、移走、替换照片或更改配对后，下次挑选重新分析整个图库。
3. 使用本次导入生成的请求标识与清单修订号，复核历史中的日期、照片覆盖范围、分组和摘要。读取异常、版本过期或校验失败时，回到常规分析。新分析通过发布校验后才替换上次结果。取消、全部失败、示例图库和文件操作后的临时分组不作为新分析保存。
4. 在同一根目录中按照片 ID 和全部源文件的内容版本恢复保留、喜欢和待删除标记。保留仍有效的选中日期。清单完全一致时，还原预览位置和“只看喜欢”筛选，按组标识、类型及有序成员复核模板和撤回记录。预览修改延续到挑选模式。历史中不保存像素、文件句柄、回收授权或放回凭据。重新进入待删除清单时重新选择并确认目标。
5. 数据保存在本机用户目录，与原片、构建产物、文件保护目录和恢复索引分开。写入失败时保留本次内存中的分组并提示用户。最近列表仅展示摘要，打开一项时再读取该项的分组。

## Windows 实现

[后台会话](../../apps/windows/crates/pickpick-ui/src/desktop.rs)在启动时读取最近目录的摘要。通过首页入口、拖放或系统文件夹对话框打开目录，都走同一条扫描和复核流程。`Shell.accept_candidate` 载入当前目录的挑选进度。`enter_pick` 调用 [restoreFromHistory](../../apps/windows/crates/pickpick-ui/src/history.rs)，在进入 `pump` 之前复核快照，通过后直接进入日期分组。主动重新分析绕过历史查找。`finish_analysis` 在新快照通过校验后保存分组。取消重算时保留当前分组。

[平台存储](../../apps/windows/crates/pickpick-platform/src/history.rs)使用 `%LOCALAPPDATA%\pickpick\analysis-history`。最近列表按最后一次分析或恢复的顺序排列。列表之外的目录保留快照和进度，按卷 GUID 路径生成的图库 ID 查找。目录移动到其他路径后按新图库处理。

| 文件 | 单文件上限 | 内容与写入时机 |
| --- | --- | --- |
| `index.bin` | 2 MiB | 最近 12 个文件夹的图库标识、显示路径、名称、照片数和分析时间。成功保存或恢复时更新次序 |
| `<图库 ID>.snap` | 128 MiB | 清单及分析配置指纹、保存时间、日期分组、组成员、失败项、照片摘要和照片对统计。仅在有效分析完成后替换 |
| `<图库 ID>.prog` | 64 MiB | 根目录身份、清单指纹、照片版本与标记、组内事务、选中日期和预览位置。首个未保存的改动触发约 2 秒的定时保存，回到首页、切换图库及正常退出时补写 |

[编解码](../../apps/windows/crates/pickpick-core/src/history.rs)使用小端字段、类型标识、格式版本、载荷长度和 SHA-256 校验。写入时在同一目录新建临时文件，同步完成后改名替换。索引损坏时允许手动打开目录并重新登记。进度损坏时提示用户，单纯打开并返回会保留原文件。分组损坏时重新分析。各文件独立校验。普通选片操作只更新进度。

[原生桥](../../apps/windows/native/bridge/c_api.cpp)通过 `pickpickAnalysisFingerprint` 取得 `similarityCore` 当前的 `configFingerprint` 与 `retrievalFingerprint`，包含算法、特征版本和检索参数，并计入 `PICKPICK_MATCHER`、`PICKPICK_RAW` 设置。配置或存储格式变化时重新分析。清单使用平台已有的文件版本信息，扫描时无需逐字节读取整张原片。

## macOS 后续接入

macOS 后续在 Application Support 的应用专属目录保存记录，用 Swift `Codable` 定义版本化数据，串行执行原子替换。在 `appStore.runAnalysis` 的 `metadataReader.enrich`、`verifyAccepted` 和请求校验之后，调用 `provider.analyze` 之前查找历史。命中时重建当前请求的快照并经过 `groupingValidator` 和 `commit`，异步返回时检查 `session.isActive`。保存点放在分析发布、图库切换和应用正常退出。预览进度与分析结果共用图库身份。用 `appFlowCheck` 复核同一组场景，另在 Apple Silicon 上检查 Metal、离线卷与目录访问权限。

## 验收场景

| 场景 | 预期结果 |
| --- | --- |
| 不同路径的同名文件夹 A、B，依次挑选 A、B、A | A 与 B 独立，第三次直接恢复 A 的分组和标记，原生分析未再次启动 |
| 正常退出后启动新进程，通过历史或手动导入重新挑选 | 保留原日期、分组、统计与选片进度，使用新请求和当前修订号 |
| 先预览、改变喜欢状态、再进入挑选 | 新标记保留，匹配的分组复用 |
| 调整相似度配置、增加照片或替换同名文件 | 重新分析，不沿用过期分组或错误标记 |
| 重新分析时取消、首次分析失败、示例图库 | 保留上一份有效记录，不生成无效记录 |
| 记录截断、历史目录不可写、原目录离线 | 损坏时自动分析，保存受阻时仍可挑选，原目录离线时提示并允许其他操作 |
| 13 个不同目录、长中文路径和同名目录 | 最近列表显示 12 项，可滚动查看，手动打开被移出列表的目录仍可恢复 |
| 进度校验失败、索引截断、组成员与清单不一致 | 分别提示进度异常、从手动导入重建索引、重新分析无效分组 |
| 移走文件或增加同名 RAW 形成配对 | 重新分析，配对变化的照片不继承原标记 |
| 有待删除标记时重开 | 清单默认未勾选，没有文件移动，原片和恢复索引不变 |
