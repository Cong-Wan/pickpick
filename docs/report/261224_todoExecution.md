<!--
version: 1.0
author: wilbur
decription: 稀疏记录、HNSW 索引、性能目标与后续清单执行记录
-->

# 后续清单执行记录

日期：2026-12-24。关联清单：[选片后续 TODO](../plan/20261224_photoSelectionTodo.md)。本轮未执行删除清单外的文件清理；压力测试按用户要求在部分观察后取消。

## T1 稀疏结果记录与内存估算（完成）

- `dayResult.pairs` 改为只保存已完整比较照片对的稀疏记录，新增与记录同长、严格递增的 `pairSlots`；跳过对不再分配 `candidateSkipped` 占位。
- `analyzeDayPairsCandidate` 仅在候选/补比/审计集合产生记录，最终按 `pairSlot` 排序写入稀疏结果；整日回退 `full` 时写入全部已比较记录。
- `completeLinkage.cpp` 新增 `clusterByCompleteLinkageSparse`，未出现的照片对按不可合并边处理；`groupAssembler.cpp` 新增 `assembleDaySparse`，相似组内缺失记录抛出错误；`rescore` 按稀疏记录重建，忽略跳过占位。
- 桥接校验改为核对 `day.pairs`/`pairSlots`、已比较/跳过计数、记录排序与照片对下标一致性，拒绝稀疏记录中的跳过占位；原生 JSON 的 `pairSummary` 增加可选 `comparedPairs`/`skippedPairs`，Swift 模型与分组校验同步。
- 候选路径使用容量为分析预算一半的特征 LRU 缓存；首窗 `featureWindow/2` 张提取后立即比较时间候选，后续按 `featureWindow` 窗口提取；超过阈值的特征淘汰后按需重取。
- `estimatePeak` 按 `maxCandidateRatio` 估算稀疏记录与槽位，计入特征签名、首窗临时特征与半额特征缓存，避免沿用全量照片对存储模型。
- 回归结果：真实 136 张 `compared=724 / 9180`（候选 711、补比 4、审计 9），`similar` 98、63 条组内边、27 组与基线一致；`similarityEval --rescore` 27 组一致；`clusteringCheck` 与 `pipelineCheck` 全部通过；S01–S10 与 E12 全部通过。派生 128 张保持 39 组、长连拍 48 张保持 16 组。

## T2 压力验收（按用户要求取消）

用户明确要求不再压测。此前仅进行过 408 张单日 CLI 观察，未作为验收结论；1,000 张单日未完成压测。当前只保留估算模型与稀疏记录实现，不声明 408/1,000 张实测通过。

## T3 高级检索索引接入（完成）

- 新增 `similarityCore/src/vladIndex.h/.cpp`：`indexExactPhotos` 以内使用 Accelerate `cblas_sgemm` 精确余弦扫描，超过阈值使用确定性 HNSW（M=16、efConstruction=200、efSearch 按规模取 16/256/512），无第三方 ANN 依赖。
- `retrievalDiagnostics`、原生 JSON 与 `similarityEval` 输出新增 `indexMode`、`indexVersion`；`retrievalFingerprint` 纳入索引版本，当前真实 136 张指纹为 `2e9cc87514694bd8`。
- 独立探针（`.tmp/selectionInstall261223/vladIndexProbe/`）结果：136 张 `recall@10=1.0000`、1,000 张 `0.9991`、5,000 张（efSearch=256）`0.97906`，两次运行邻居完全一致；5,000 张构建加查询约 21.7 秒，精确扫描约 0.20 秒。136 张与多场景/长连拍仍走精确路径，候选计数不变。

## T4 首批与总耗时目标（完成）

- 桥接默认线程调整为特征 8、照片对 6；首个特征窗口取 `featureWindow/2`（默认 8 张），其余按 16 张窗口提取。
- 真实 136 张 Release 单独运行结果：
  - Metal：总耗时 8.14 秒、首个特征 0.385 秒、首个照片对 0.675 秒、`compared=724`、27 组一致。
  - CPU（`PICKPICK_MATCHER=cpu`）：总耗时 10.92 秒、首个特征 0.417 秒、首个照片对 0.720 秒、27 组一致。
- 达成方案目标：Metal ≤10 秒、首批 ≤1 秒、CPU ≤25 秒；硬门槛 Metal ≤15 秒、CPU ≤30 秒、候选 ≤918 对均满足。

## T5 构图通道重新标定（完成评估，保持关闭）

- 在真实 136 张上以 `layoutTopK=8`、`layoutMinColor=0.85`、`layoutMinGradient=0.75` 运行当前实现：`compared=1749 / 9180`（19.05%，候选 1740、审计 9、构图新增候选 1123），超过 A3 的 10% 门槛，分组虽仍为 27 组一致。
- 默认配置继续保持 `layoutTopK=0`、`layoutMinColor=1.0`、`layoutMinGradient=1.0`；待独立真实多日图库标定后再评估启用。

## 未完成项

- **T6 真实废纸篓移动验收**：需要用户授权隔离副本。
- **T7 第二套真实相机多日图库验证**：缺少真实多日相机图库。
- **T8 临时验证目录清理**：已清理用户确认的三组压力测试目录；其余临时目录等待确认清单。

## 构建与安装

- Release 应用与 `appFlowCheck` 均以严格 Swift 6 配置构建通过；`/Applications/pickpick.app` 已更新为版本 `2.0 (2)`，可执行文件 SHA-256 `ddf54ba59711c3feb51fa8cbba151bd6930ff7e452965e28473fdfcfe2707cec`，严格签名校验通过。
- 安装版单独运行 S03：总耗时 8.18 秒、首个特征 0.405 秒、首个照片对 0.636 秒，27 组一致，`retrievalFingerprint=2e9cc87514694bd8`。

## 验证入口

- 136 张 Metal 流程：`.tmp/selectionInstall261223/flowMeasureMetal-1798084767/`
- 136 张 CPU 流程：`.tmp/selectionInstall261223/flowMeasureCpu-1798084787/`
- 安装版 S03：`.tmp/selectionInstall261223/flowInstalledFinal-1798084893/`
- S01–S10 全量流程：`.tmp/selectionInstall261223/flowFinal-1798084650/`
- 构图通道评估：`.tmp/selectionInstall261223/evalLayoutCheck-1798084525/`
- 多场景与长连拍回归输出：`.tmp/selectionInstall261223/evalFinalderived-1798084718/`、`evalFinalburst-1798084728/`
