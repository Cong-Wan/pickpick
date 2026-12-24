<!--
version: 1.0
author: wilbur
decription: 候选路由阶段实现记录：配置、VLAD 签名、候选计划、连通分量补比、进度与验收结果
-->

# 相似度候选路由实现记录

日期：2026-12-24。关联方案：[相似度优化方案](../plan/20261223_photoSelection/similarityOptimization.md)、[候选审计](261223_candidateAudit.md)。本次实现未提交、未联网、未删除既有文件；验证输出使用新的 `.tmp/selectionInstall261223/` 目录。

## 1. 已实现范围

| 模块 | 实现内容 | 位置 |
| --- | --- | --- |
| 配置与指纹 | `retrievalConfig`、`retrievalMode`、字段校验、`retrievalFingerprint`；`kAlgorithmVersion` 升至 `2.0.0` | `similarityCore/include/similarityCore/analysisConfig.h`、`analysisConfig.cpp`、`version.h` |
| 词典资产 | 6 个留出示例场景训练的 RootSIFT VLAD K=64 词典嵌入为 float64 资源，记录 SHA-256；资源文件 `vladK64V1.bin` 与头文件同步 | `similarityCore/resources/vladK64V1.bin`、`src/retrievalCodebook.h` |
| 检索签名 | 标准/弱纹理描述子选择、VLAD 簇内归一化与 L2 归一化、pHash/dHash 计算 | `similarityCore/src/retrievalSignature.*` |
| 候选计划 | 时间 ±6/60 秒、构图阈值与 top-K（可配置，默认关闭）、pHash/dHash（可选，默认关闭）、VLAD 互近邻 top-10 精确扫描、失败照片全对；候选比例与照片数门槛及整日 `full` 回退 | `similarityCore/src/candidatePlanner.*` |
| 精比较与补比 | 首批时间候选提前精比较；初次候选、已确认相似边连通分量补比、确定性审计抽样（1‰、上限 64 对）；审计命中或比例超限整日 `full` | `similarityCore/src/pairScheduler.cpp` |
| 调度与执行 | `parallelFor` 线程创建异常回收修复；特征线程 4、照片对线程 2；首个 `featureWindow=16` 窗口提取后比较时间候选，剩余特征一次并行提取 | `parallelFor.h`、`pickpickApp/bridge/similarityBridge.mm` |
| 记录兼容 | 候选跳过记录使用 `pairVerdict::skipped` 与 `pairReason::candidateSkipped` 占位；完全链接按不可合并边处理，重评分保留跳过状态 | `pairRecord.h`、`pairScheduler.cpp`、`similarityAnalyzer.cpp`、`recordIo.cpp` |
| 进度与诊断 | `analysisProgress` 新增候选精比较/跳过计数；桥接与 Swift 进度模型/分析页增加“候选精比较”“跳过照片对”行；原生 JSON 写入 `retrievalFingerprint` 与每日检索诊断 | `similarityAnalyzer.h`、`similarityBridge.*`、`groupingModels.swift`、`similarityGroupingProvider.swift`、`appStore.swift` |
| 开关与兼容 | 桥接 `coreDefault` 默认 `hybrid`，`PICKPICK_CANDIDATE=full|timeLayout|hybrid` 可切换；`PICKPICK_MATCHER=cpu|metal` 保持；`full` 路径保留 | `similarityBridge.mm` |

## 2. 验收结果

### 2.1 真实单日 136 张（`lumix261220`）

| 项目 | Metal | CPU |
| --- | ---: | ---: |
| 分析总耗时 | 11.4 秒 | 17.9 秒 |
| 首个特征出现 | 0.44 秒 | 0.42 秒 |
| 首个照片对出现 | 1.19 秒 | 1.56 秒 |
| 候选初次对数 | 711 | 711 |
| 连通分量补比新增 | 4 | 4 |
| 审计抽样对数 | 9 | 9 |
| 最终精比较对数 | 724 / 9,180（7.89%） | 724 / 9,180 |
| 判定结果 | `similar` 98、组内边 63、27 组一致、正常成员 71、失败 0 | 同左 |
| 后端状态 | 无回退 | CPU 路径 |

S03 同一输入的逐字段对照、原片不变 E12 通过。相比改造前约 43.8 秒（Metal）和 119.8 秒（CPU），核心耗时分别下降约 74% 和 85%。阶段 2 硬门槛（Metal ≤15 秒、CPU ≤30 秒、首批 ≤2 秒、候选 ≤918 对）通过；目标值中候选 724≤800 达成，Metal 10 秒与首批 1 秒目标尚未达成（实测 11.4 秒、1.19 秒）。

### 2.2 多场景与长连拍（CLI 当前实现）

| 数据集 | 初次候选 | 补比 | 审计 | 最终精比较 | 分组结果 |
| --- | ---: | ---: | ---: | ---: | --- |
| 多场景 128 张、4 日 | 95 / 100 / 95 / 84（每日） | 0 | 1 / 日 | 96 / 101 / 96 / 85 | 39 组与基线一致 |
| 长连拍 48 张 | 143 | 42 | 1 | 186 / 1,128（16.49%） | 16 组与基线一致 |

CLI 使用 `retrieval.mode=hybrid`、`execution.featureThreads=4`；分组与基线逐组一致。

### 2.3 其余检查

当前构建通过 `appFlowCheck` 的 S03 与 S01、S02、S04 至 S10（另有 E12 原片不变核对）。`similarityCore` 与 `appFlowCheck` 使用 Release 严格 Swift 6 配置构建成功。最新 Release 应用已安装到 `/Applications/pickpick.app`，版本 `2.0 (2)`，可执行文件 SHA-256 `f96bce2a29dfc5df7f2cb1e33042b9bd36eb1aacbe0ce624371e00847d8de07a`，严格签名校验通过。

## 3. 与方案的差异与未完成项

1. **记录存储仍为密集兼容形态。** 当前 `day.pairs` 仍分配 `n(n−1)/2` 条记录，跳过对写入 `candidateSkipped` 占位；尚未切换为方案 4.2 的 v2 稀疏记录。136 张下内存可接受，1,000 张同日的稀疏存储与 `estimatePeak` 更新未完成。
2. **构图通道默认关闭。** 构图阈值与 top-K 已实现并可通过配置开启；真实单日开启后候选升至 1,563 对（17.03%），超过 A3 的 10% 门槛，因此默认配置设置 `layoutTopK=0`、`layoutMinColor=1.0`、`layoutMinGradient=1.0`，待独立图库重新标定后启用。
3. **索引仍为 VLAD 精确扫描。** HNSW/IVF-PQ 实测结论已落档，但生产路径尚未接入；`indexExactPhotos` 字段存在，当前统一执行精确余弦扫描。
4. **首批比较只提前时间候选。** 首个 `featureWindow=16` 窗口提取后先比较窗口内时间候选以降低首批延迟；VLAD 与其余候选在全量签名完成后再比较，流式特征与比较仍有进一步重叠空间。
5. **持续目标差距。** Metal 总耗时 11.4 秒、首批 1.19 秒接近但未达到 10 秒与 1 秒目标；可按阶段 3 继续优化特征提取与流式比较。
6. **其他未测项。** 未运行 408/1,000 张 `--heavy` 压力、真实第二套多日相机图库、`FileManager.trashItem` 真实移动；逐项风险与后续步骤见方案。

## 4. 复现入口

```bash
CONFIGURATION=Release PICKPICK_LINK_DIR=/Users/wilbur/project/pickpick/.tmp/selectionInstall261223/native \
  pickpickApp/bridge/buildCore.sh
.tmp/selectionInstall261223/derived/Build/Products/Release/appFlowCheck \
  --app .tmp/selectionInstall261223/derived/Build/Products/Release/pickpick.app \
  --input /Users/wilbur/project/lumix261220 \
  --output .tmp/selectionInstall261223/flowS03-final-1798078290 --only S03
```

环境变量 `PICKPICK_CANDIDATE=full|timeLayout|hybrid` 与 `PICKPICK_MATCHER=metal|cpu` 控制候选模式和近邻后端。最新验证输出位于 `.tmp/selectionInstall261223/flowS03-final-1798078290/`、`flowS03-cpu/`；原始字节诊断 JSON 的 `retrievalFingerprint` 与每日 `retrieval` 字段记录候选/补比/审计/回退计数。
