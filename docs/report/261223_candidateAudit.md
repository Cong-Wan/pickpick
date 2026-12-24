<!--
version: 1.0
author: wilbur
decription: 固定独立词典跨图库、长连拍反例、真实 CPU/Metal 后端与连通分量补回复核
-->

# 相似度候选审计与补比复核

日期：2026-12-23。关联文档：[优化方案](../plan/20261223_photoSelection/similarityOptimization.md)、[多场景复核](261223_candidateMultiSceneValidation.md)、[HNSW 实测](261223_hnswProbe.md)。原始证据与探针位于 `.tmp/selectionInstall261223/candidateAudit/`。本次复核未修改生产源码、未提交、未安装、未联网，真实图库 `/Users/wilbur/project/lumix261220` 保持只读。

## 1. 结论摘要

| 数据集 | 构造 | 全量基线 | 主路线初次精比较 | 连通分量内补比后 | 后端核对 |
| --- | --- | --- | --- | --- | --- |
| 真实单日相机图库 | `/Users/wilbur/project/lumix261220` 136 张、272 个文件 | 9,180 对、`similar` 98、组内边 63、27 组 | 711 对（7.75%）、`similar` 97/98、27 组一致 | 补比 4 对，共 715 对（7.79%）、98/98、63/63、27 组一致 | CPU 与 Metal 逐对 CSV 一致，Metal 无回退 |
| 多场景派生图库 | 128 张、4 日、每日 32 张，来自示例图变换 | 1,984 对、`similar` 124、组内边 123、39 组 | 374 对（18.85%）、124/124、123/123、39 组一致 | 无需补比，保持 374 对 | CPU 与 Metal 逐对 CSV 一致，Metal 无回退 |
| 长连拍及对照 | 48 张、1 日；18 张同场景微变连拍加 15 组近重复对 | 1,128 对、`similar` 168、组内边 168、16 组 | 143 对（12.68%）、126/168、仅 15/16 组一致，1 组被拆为 4 组 | 补比 42 对，共 185 对（16.40%）、168/168、16 组一致 | CPU 与 Metal 逐对 CSV 一致，Metal 无回退 |

核心结论：固定使用一份 6 场景独立训练词典时，真实单日与多场景图库的初次候选均能复现分组，但真实单日漏掉 1 条跨组 `similar`；长连拍中初次候选漏掉 42 条组内边并导致 1 个 18 张组拆成 4 组。按已确认 `similar` 边的连通分量补比所有缺失照片对后，三套数据的逐对召回、组内边和分组结果均与全量基线一致。HNSW 在 6 组新词典参数上邻居 `recall@10` 均为 1.0000，但其近似误差无法修复候选本身漏掉的 `similar` 关系。

## 2. 验证方法

### 2.1 候选与真值

- 真实图库真值来自 `docs/report/lumix261220/{pairs.csv,photos.csv,groups.json}`；派生图库真值来自 `.tmp/selectionInstall261223/multiSceneProbe/baseline/`；长连拍图库真值由当前 `similarityCore` 离线全量工具重新计算，位于 `.tmp/selectionInstall261223/candidateAudit/baseline/`。
- 跨图库固定词典来自多场景复核的 6 个留出示例场景，7,164 条 RootSIFT 描述子，K=64 k-means，SHA-256 `9b3f04961728132e16be37c0a92431061fe9637a1fc000b69b9a9ed9120c55b1`；训练场景与测试场景来源不重叠。词典由独立探针重新执行最近中心指派和 VLAD 归一化，未修改现有代码。
- 主路线：VLAD K=64 互近邻 top-10 ∪ 时间 ±6 张且窗口 ≤60 秒；同源照片对另行加入，派生与长连拍数据无同源对。时间排序按核心 `dayPartitioner` 对 `fileModified` 的回退口径复现。
- 连通分量补比：将已经确认 `verdict == similar` 的候选边构成无向图，对每个含至少两张照片的连通分量补比其中所有尚未比较的照片对。补比只扩大精比较集合；判定、分数和完全链接规则不变。

### 2.2 真实后端核对工具

新增临时探针 `.tmp/selectionInstall261223/candidateAudit/verifyPairs.mm`，链接当前 `libsimilarityCore.a`、OpenCV 与 `metalNeighborMatcher.mm.o`。探针只读取给定的候选对列表，调用现有 `prepareFrame`、`extractFeatures`、`evaluatePair` 与 `decidePair`，分别以 `PICKPICK_MATCHER=cpu` 与 `metal` 运行，并将全部已比较对与基线逐字段核对。三套数据的 CPU 与 Metal 输出 `pairs.csv` 逐字节相同，已比较对的 `verdict`、`score`、`evidenceWeight`、`colorSimilarity`、`gradientSimilarity`、`geometryStatus` 与 `meanSsim` 与基线对应记录一致。Metal 运行 `fallbackReason` 为空、`fallbackRows=0`；CPU 运行 `gpuRows=0`。

### 2.3 新增长连拍图库

长连拍图库位于 `.tmp/selectionInstall261223/candidateAudit/burst/`，由示例图 `valley` 构造 18 张连续微变照片（亮度增益 0.955 至 1.040，间隔 1 秒），另取 15 个非训练场景各生成一张基准和一张亮度 1.13 变体，共 48 张。全部照片日期为 2026-12-08，时间顺序明确；基线全量结果为 16 个相似组、168 条 `similar`（全部为组内边）、无正常成员，其中 18 张 valley 为一组、其余 15 组各 2 张。

## 3. 详细结果

### 3.1 真实单日图库

主路线初次候选 711 对（占 9,180 的 7.75%），覆盖 97/98 `similar` 与 63/63 组内边，27 个相似组完全一致；漏掉的 1 对为 `P1004752`–`P1004759`（基线 `similar`，`score=0.7905`，跨组边，来自同一 7 张组的不同子簇）。该缺失边不影响完全链接分组，但逐对召回未满 98/98。

按连通分量补比后新增 4 对：`P1004722`–`P1004730`、`P1004751`–`P1004758`、`P1004751`–`P1004760`、`P1004752`–`P1004759`。总候选 715 对（7.79%），覆盖 98/98 `similar`、63/63 组内边，27 组一致。补比新增 4 对中只有 1 对为 `similar`；其余 3 对进入精比较后被判为非相似，未产生错误合并。

同一固定词典下，将主路线与构图低阈值 `color ≥ 0.85 且 gradient ≥ 0.75` 取并集，候选为 1,563 对（17.03%），初次精比较即覆盖 98/98、63/63、27 组一致，无需连通分量补比。构图扩展增加约 848 对精比较，说明低对比度豁免与边界带能够降低对补比的依赖，但成本明显高于主路线加补比。

HNSW 使用同一 6 场景词典生成的 136 条新向量复测：`M=16`、`efConstruction=100/200`、`efSearch=16/32/64` 共 6 组参数，邻居 `recall@10`、`recall@1` 均为 1.0000；精确扫描中位总耗时 8.93 ms，构建耗时 195 至 208 ms。HNSW 候选与同词典精确候选一致，初次主路线仍为 711 对、97/98，补比后 715 对、98/98。该结果把 ANN 近似误差与候选语义漏检分开：HNSW recall 为 1.0 时，连通分量补比仍然必要。

### 3.2 多场景派生图库

固定 6 场景词典生成的 main 候选为 374 对（18.85%），覆盖 124/124 `similar`、123/123 组内边、39/39 组一致；连通分量补比新增 0 对。int8 主路线 373 对、39 组一致；IVF `nlist=8/nprobe=2` 325 对、39 组一致；IVF `nprobe=1` 与 `nlist=16/nprobe=2` 产生漏检拆分（详见多场景报告）。弱纹理样本 `D1204_05_horizon_lowcontrast_50` 的标准 RootSIFT 仅 3 行，弱纹理重提取 101 行；两张合成 flat 照片为 0 行描述子，仅由时间邻域入选，说明生产路径必须显式处理弱纹理描述子与零描述子豁免或回退。

时间回退样本暴露时区口径问题：无 EXIF 的两张照片使用带本地 UTC+8 偏移的文件修改时间，与其他无偏移 EXIF 照片比较时产生约 8 小时偏移，导致时间 ±6/60 通道漏掉 `D1207_09_peak_base`–`D1207_16_peak_crop` 等 3 条 peak 组内边；VLAD 互近邻以双向第 2 名覆盖该组，主路线最终保持 39 组一致。生产时间通道需统一时间基准，或对 `fileModified` 来源照片扩大窗口并依赖 VLAD 通道。

### 3.3 长连拍及对照

长连拍 48 张的完整基线为 1,128 对、`similar` 168（18 张 valley 组 153 条 + 15 组两张各 1 条）、16 个相似组。主路线初次候选 143 对（12.68%），覆盖 126/168 条 `similar`，漏掉 42 条 valley 组内边；完全链接输出 19 组，其中 15 组与基线一致，1 个大组被拆成 4 个真子集组，无跨基线组的错误合并。时间通道单独候选 102 对，同样漏掉 valley 长连拍中超过 ±6 邻域或 60 秒窗口的边；VLAD 互近邻 top-10 单独候选 101 对，覆盖 84/168。

按已确认相似边的连通分量补比新增 42 对，总候选 185 对（16.40%），覆盖 168/168 条 `similar`、16/16 组一致。最终候选集合包含 18 张 valley 组的全部 153 条边，补比后的完全链接输出与全量基线 16 组一致。本反例表明：固定 top-10 对超过 10 张的连续相似簇无法覆盖全部组内边；在实现中必须加入连通分量补比，或扩大 top-K 并承担更高的候选比例。

### 3.4 各通道汇总

| 数据集 | 策略 | 候选对数 | 占比 | `similar` | 组内边 | 分组一致 |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| 真实单日 136 | 全量基线 | 9,180 | 100% | 98/98 | 63/63 | 27 组 |
| 真实单日 136 | time ±6/60 单通道 | 570 | 6.21% | 93/98 | 63/63 | 是 |
| 真实单日 136 | 主路线初次 | 711 | 7.75% | 97/98 | 63/63 | 是 |
| 真实单日 136 | 主路线 + 连通分量补比 | 715 | 7.79% | 98/98 | 63/63 | 是 |
| 真实单日 136 | 主路线 + 构图低阈值并集 | 1,563 | 17.03% | 98/98 | 63/63 | 是 |
| 派生多场景 128 | 全量基线 | 1,984 | 100% | 124/124 | 123/123 | 39 组 |
| 派生多场景 128 | 主路线初次及补比后 | 374 | 18.85% | 124/124 | 123/123 | 是 |
| 长连拍 48 | 全量基线 | 1,128 | 100% | 168/168 | 168/168 | 16 组 |
| 长连拍 48 | 主路线初次 | 143 | 12.68% | 126/168 | 126/168 | 否（19 组） |
| 长连拍 48 | 主路线 + 连通分量补比 | 185 | 16.40% | 168/168 | 168/168 | 是 |

## 4. 实施要求与未决问题

1. **连通分量补比进入生产候选规划。** 初次候选精比较完成后，按已确认 `similar` 边的无向连通分量收集所有缺失对，作为必比补集加入精比较；补集数量计入总候选比例并受 `maxCandidateRatio` 与补比预算约束，超限触发整日 `full`。补比只覆盖已确认相似边连通分量内部的漏边；不同分量之间若存在未命中的相似关系，需由影子验收、审计抽样或整日回退覆盖。
2. **候选比例门槛按最终已比较集合统计。** 真实单日 136 张的最终集合 715 对（7.79%）满足方案 A3 的 ≤918 对（≤10%）；初次候选 711 对（7.75%）作为通道原始指标单独记录。长连拍 48 张的 16.40% 与派生多场景 32 张/日的 18.85% 受日期照片规模放大，按 `maxCandidateRatio=0.35` 约束，不作为 136 张基线 10% 门槛的违背。
3. **固定词典与量化。** 6 场景词典已完成一次独立跨图库验证；生产词典需要扩大场景数量、记录许可与哈希。int8 在 136 张单日仍保持 27 组一致，但 HNSW 报告显示固定尺度 127 只产生 -4 至 4 有效值，5,000 合成规模 top-10 与 f32 精确邻居重合率降至 64.46%；生产启用量化前需改为按向量最大绝对值缩放并保存尺度，未标定前保持 f32。
4. **索引规模与成本。** 136 张与 1,000 张单次批处理中，精确余弦扫描（8.79 ms 与 480.2 ms）总成本低于 HNSW 构建加查询（176 ms + 6.53 ms 与 2.28 s + 118.5 ms）；方案 `indexExactPhotos=1024` 保留精确扫描路径。HNSW 在 5,000 合成集上 `M=16、efC=200、efS=128/256` 的 recall@10 为 0.9782/0.9853，查询 0.553/0.874 ms，构建 15.18 s，索引 156.95 MiB；该规模仍是单次观测，需在真实大规模图库复测并计入索引内存预算。
5. **弱纹理与时间回退。** 标准关键点少于 64 时使用弱纹理描述子生成 VLAD；零描述子照片记录状态并走时间/构图豁免或整日 `full`；`fileModified` 回退照片需统一时区基准或扩大时间窗并依赖 VLAD 补足。
6. **验收范围。** 真实图库仍只有 136 张单日数据；派生多场景来自 24 张示例图的变换和合成图；长连拍为 18 张合成微变组。多场景真实相机图库、更多 RAW 机型、1,000 张分日或同日完整流程和跨库词典泛化继续列为独立验收项。

## 5. 证据路径

| 路径 | 内容 |
| --- | --- |
| `.tmp/selectionInstall261223/candidateAudit/runAudit.py`、`runAudit.log`、`camera.json`、`derived.json`、`burst.json` | 固定词典候选、连通分量补比、组一致性离线复核 |
| `.tmp/selectionInstall261223/candidateAudit/verifyPairs.mm`、`verifyPairs`、`actual-camera/`、`actual-derived/`、`actual-burst/`、`actual-camera-layout/` | 真实 CPU/Metal 双后端逐对精比较与分组输出 |
| `.tmp/selectionInstall261223/candidateAudit/prepareBurst.py`、`burst/`、`burstManifest.json`、`baseline/` | 长连拍及对照图库与全量基线 |
| `.tmp/selectionInstall261223/candidateAudit/2026-12-20.bin`、`hnsw-newcodebook.json`、`hnsw-newcodebook.log` | 6 场景词典生成的单日 VLAD 向量与 HNSW 复测 |
| `.tmp/selectionInstall261223/multiSceneProbe/` | 多场景图库、全量基线、独立词典与候选结果，详见多场景报告 |
| `.tmp/selectionInstall261223/hnswProbe/` | HNSW 实现、数据集、原始指标与报告，详见 HNSW 报告 |

复现命令：

```bash
cd /Users/wilbur/project/pickpick
uv run --offline --no-project --python "$(command -v python3)" python -B \
  .tmp/selectionInstall261223/candidateAudit/runAudit.py
.tmp/selectionInstall261223/candidateAudit/verifyPairs \
  /Users/wilbur/project/lumix261220 \
  .tmp/selectionInstall261223/candidateAudit/camera-main.txt \
  .tmp/selectionInstall261223/candidateAudit/actual-camera 2
uv run --offline --no-project --python "$(command -v python3)" python -B \
  .tmp/selectionInstall261223/candidateAudit/prepareBurst.py
```
