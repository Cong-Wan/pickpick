<!--
version: 1.1
author: wilbur
decription: 相似度分析候选检索、分阶段精比较与完全链接兼容的优化方案
-->

# 照片相似度流程候选检索与分阶段比较优化方案

[调查记录](../../codeReview/261223_photoSelectionDiagnosis.md) · [审核结论](../../codeReview/261223_photoSelectionSolutions.md) · [Metal 加速方案](similarityMetal.md) · [算法设计](../../design/duplicateDetection.md) · [桥接设计](../../design/similarityIntegration.md)

## 1. 现状与瓶颈

### 1.1 当前执行路径

当前核心在单个拍摄日内按 `n(n − 1) / 2` 构造全部照片对，再对每一对执行完整的特征匹配、几何验证与结构比较。主要调用链和职责如下。

| 阶段 | 代码位置 | 当前行为 |
| --- | --- | --- |
| 日期分区与总对数 | [analyze](../../../similarityCore/src/similarityAnalyzer.cpp#L49)、[pairCount](../../../similarityCore/src/similarityAnalyzer.cpp#L43) | 按拍摄日分批；`progress.pairsTotal` 直接累加各日 `n(n − 1) / 2` |
| 照片对分配与分块 | [analyzeDayPairs](../../../similarityCore/src/pairScheduler.cpp#L213)、[tileSize](../../../similarityCore/src/pairScheduler.cpp#L173) | 一次性分配当日全部 `pairRecord`；按内存预算和 `tilePhotos = 512` 划分块 |
| 特征提取 | [extractOne](../../../similarityCore/src/pairScheduler.cpp#L34)、[extractFeatures](../../../similarityCore/src/featureExtractor.cpp#L280) | 读取分析图并生成 Lab/HOG 金字塔、质量指标和最多 1200 个 RootSIFT 描述子；弱纹理时补提一次 |
| 块内比较 | [fillPairRecord](../../../similarityCore/src/pairScheduler.cpp#L151)、[evaluatePair](../../../similarityCore/src/pairEvaluator.cpp#L735) | 对块内全部照片对调用 `evaluatePair`，包括构图比较、匹配、几何和结构验证 |
| 构图比较 | [compareLayout](../../../similarityCore/src/featureExtractor.cpp#L311) | 比较三层颜色与 HOG 金字塔，得到 `colorSimilarity`、`gradientSimilarity` 和可靠性所需质量量 |
| 局部匹配 | [matchKeypoints](../../../similarityCore/src/pairEvaluator.cpp#L373)、[verifyDirection](../../../similarityCore/src/pairEvaluator.cpp#L217) | 双向 `BFMatcher` 或 Metal 前 9 候选加 CPU 误差界复核，保留距离比 `0.78` 的互近邻并做 2 像素网格去重 |
| 几何与结构 | [estimateGeometry](../../../similarityCore/src/pairEvaluator.cpp#L532)、[evaluateLocal](../../../similarityCore/src/pairEvaluator.cpp#L652) | RANSAC 仿射模型、内点/网格/覆盖率门槛、对齐后双向 SSIM 与结构冲突统计 |
| 判定 | [decidePair](../../../similarityCore/src/decisionPolicy.cpp#L89) | 按颜色 0.15、梯度 0.20、局部 0.25、对齐结构 0.40 自适应融合，`score ≥ 0.75` 时判为 `similar` |
| 聚类与组装 | [clusterByCompleteLinkage](../../../similarityCore/src/completeLinkage.cpp#L30)、[assembleDay](../../../similarityCore/src/groupAssembler.cpp#L74) | 对全部照片对做完全链接层次聚类；组内最低分及照片对从全部记录中读取 |
| 桥接校验与发布 | [validateAndConvertDay](../../../pickpickApp/bridge/similarityBridge.mm#L1210)、[estimatePeak](../../../pickpickApp/bridge/similarityBridge.mm#L978) | 核对 `pairs.size() == n(n − 1) / 2`、逐对证据与判定、组内最低分；执行前按全量照片对估算内存 |
| 进度与界面 | [analysisProgress](../../../similarityCore/include/similarityCore/similarityAnalyzer.h#L24)、[analysisView](../../../pickpickApp/views/analysisView.swift#L49)、[appStore 进度组装](../../../pickpickApp/app/appStore.swift#L880) | 使用照片累计数、照片对累计数和日期完成数三行展示 |

### 1.2 实测基线与数据结构

基线为 2026-12-20 单日 136 张真实照片，详见[选片问题修复实施记录](../../report/261223_selectionFixes.md)及[历史结果](../../report/lumix261220/groups.json)。

| 指标 | 数值 |
| --- | ---: |
| 照片数 / 照片对数 | 136 / 9,180 |
| 相似组 / 相似成员 / 正常成员 | 27 / 65 / 71 |
| 组内边数（相似组内照片对） | 63 |
| `similar` 判定照片对（含跨组相似对） | 98 |
| `uncertain` / `different` | 8,617 / 465 |
| `uncertain` 中 `insufficientMatches` | 8,299 |
| Metal 核心耗时 / CPU 核心耗时 | 43.80 秒 / 119.79 秒 |
| 描述子处理行数 | 22,021,335 |
| 首批照片对出现时间 | 约 12.5 秒 |
| Metal 回退行数 | 0 |
| 408 张同日压力（83,028 对） | 314.81 秒，峰值分析内存 791,631,202 字节 |
| 1,000 张同日（499,500 对） | 进入核心前因估算 1,946,454,034 字节超过 1,536 MiB 被拒绝 |

27 个相似组的规模分布为 23 组两张、1 组三张、1 组四张、1 组五张、1 组七张。组内边共 `23×1 + 3 + 6 + 10 + 21 = 63` 对；另外 35 对虽然判定为 `similar`，但因跨组完全链接的其余照片对未全部合格，没有合并成同一组。完全链接语义要求保留组内全部 63 对合格证据，并要求跨组阻断对保持不合格，才能复现原有分组。

### 1.3 主要瓶颈

1. **照片对数量按全天平方增长，且绝大多数照片对没有局部对应。** 9,180 对中仅 98 对为 `similar`（1.07%），63 对为组内边（0.69%）；8,617 对为 `uncertain`，其中 8,299 对在双向匹配后以 `insufficientMatches` 结束。当前流程仍为这些照片对执行完整的双向 RootSIFT 描述子匹配、双向互近邻筛选与网格去重，部分照片对继续进入 RANSAC。全量两两精比较承担了与输出分组数量不相称的计算量。
2. **现有全局构图通道在本图库上的区分度有限。** 对[历史照片对数据](../../report/lumix261220/pairs.csv)做只读回算，颜色与梯度相似度普遍偏高：严格按融合公式构造的分数上界在 `0.75` 门槛下只能排除 0 对，在 `0.80` 下仅排除 18 对；而 `colorSimilarity ≥ 0.90` 且 `gradientSimilarity ≥ 0.85` 的照片对有 719 对（7.8%），仍覆盖全部 98 条 `similar`。说明单纯依赖全局构图做数学剪枝收益很小，需要把全局通道作为高召回候选通道之一，并配合时间邻域、局部检索索引和边界回退。
3. **特征提取与比较串行阻塞首批结果。** `analyzeDayPairs` 以 `tilePhotos = 512` 分块，136 张全部落在同一个块内；块内先通过 `parallelFor` 完成全部照片特征提取，才构造 `pairs` 并调用第二次 `parallelFor` 进行比较。因此首批照片对要等约 12 秒才出现。Metal 下比较阶段约 31 秒，特征阶段约 12 秒；一旦候选检索把精比较降到 10% 左右，特征提取将成为新的主要耗时。
4. **线程与 Metal 执行粒度受限。** [makeConfig](../../../pickpickApp/bridge/similarityBridge.mm#L610) 固定特征和比较各 2 线程、OpenCV 内部 1 线程；[parallelFor](../../../similarityCore/src/parallelFor.h#L54) 在创建多个线程中途失败时，已创建线程可能未经 `join` 就被销毁，必须先修复才能提高线程数。[metalNeighborMatcher::searchPair](../../../pickpickApp/bridge/metalNeighborMatcher.mm#L332) 每对分配独立缓冲和命令缓冲，同步等待完成，尚未跨照片对批量提交，也未把 GPU 匹配与 CPU 几何/结构验证重叠。
5. **全量记录存储与校验契约限制规模。** `dayResult.pairs` 固定保存全部 `n(n−1)/2` 条记录，[桥接校验](../../../pickpickApp/bridge/similarityBridge.mm#L1233)也要求记录数严格等于该值；当日组装还会复制整份记录。[estimatePeak](../../../pickpickApp/bridge/similarityBridge.mm#L978)按相同规模估算，1,000 张同日会在进入核心前被拒绝。仅优化匹配算子无法解除这一限制。
6. **进度与诊断不能表达候选流程。** 现有界面只展示“比较照片对 `pairsDone / pairsTotal`”，没有候选生成、跳过数量、边界复核、索引命中和回退模式的计数。新流程需要保留旧字段兼容性，同时增加候选阶段和跳过原因的诊断。

### 1.4 约束边界

- **主画布原图要求不变。** 本次优化仅进入相似度分析的读图、特征、候选和比较流程。主画布的原图解码、RAW 全尺寸显影、缓存与交付逻辑保持原样；分析仍按现有来源顺序、`minSourceLongEdge = 1600` 与 `detailLongEdge = 1280` 处理，不使用缩略图替代分析图，不以降低分析分辨率换取速度。验收需复核预览、单图、双图原图检查不受影响。
- **结果确定、可取消、可诊断。** 相同输入、配置和版本生成相同的候选集合、比较记录和分组；取消在候选生成、索引构建、精比较、边界复核与审计各阶段可响应；状态只通过已有请求/清单版本/进度通道交付，不发布部分结果。
- **指纹与历史兼容。** 现有 `featureFingerprint` 与 `evidenceFingerprint` 的输入和算法保持原语义；算法流程和结果契约变化必须提升算法版本，新增检索配置使用独立版本化指纹；旧分析结果、旧快照和历史选片状态按旧版本继续可读可用。
- **验收方式。** 真实图库 `/Users/wilbur/project/lumix261220` 只读验证；与现有 9,180 对全量基线逐对比较和逐组比较；补充合成边界样本；使用现有独立检查程序思路，不引入测试框架，不联网，不修改源码外文件。

## 2. 候选检索路线对比

| 路线 | 新增计算与资产 | 召回特征 | 本图库估算或量化依据 | 实现复杂度 | 主要风险 | 结论 |
| --- | --- | --- | --- | --- | --- | --- |
| 0. 仅优化 Metal、线程与批处理 | 无新特征与资产 | 与全量完全一致 | 精比较从 9,180 对不变；总耗时受约 12 秒特征阶段限制 | 中 | 未消除全量两两精比较，1,000 张规模问题仍在 | 作为基础执行优化保留，单独不足以满足要求 |
| 1. 全局颜色/HOG 金字塔粗筛 | 无新特征；已有 `global.layers`，每张约 2,856 个 `float`（约 11.4 KiB） | 对颜色和构图变化敏感；本图库区分度低 | `0.90/0.85` 通过 719 对（7.8%）且覆盖 98/98 `similar`；严格上界在 `0.75` 排除 0 对 | 低 | 阈值依赖图库和光线；暗部、偏色、弱纹理时全局可靠性下降；单独使用通用性不足 | 作为候选通道和高召回包络，单独不设默认路线 |
| 2. 时间/连拍邻域 | 使用现有 `captureTime` 与日内排序，无新特征 | 对连拍序列召回高；对跨时段重复场景无效 | 按文件名序号近似拍摄序，±6 张邻域 795 对（8.7%）覆盖 63/63 组内边，但仅覆盖 93/98 `similar`；±4 张加构图 top-8 为 934 对，63/63 组内边、95/98 `similar` | 低 | 文件修改时间回退、重名时刻、跨时段补拍会削弱时间信号 | 作为并行通道，与检索索引和全局通道取并集 |
| 3. 感知哈希（pHash/dHash/颜色哈希） | 64 位左右紧凑签名，可从已有 `registerGray` 或彩色视图降采样生成，无需重新解码 | 对缩放、压缩、亮度变化较稳定；对旋转、裁剪和大幅编辑较弱 | 未单独回算；候选数量可调，适合补充检索通道 | 低 | 单独召回不足；阈值需按内容校准 | 作为轻量补充通道，不作为主索引 |
| 4. 视觉词袋（BoW） | 基于现有 RootSIFT 的固定词典直方图，词典与 tf-idf 权重版本化 | 对同场景、同主体区分优于全局颜色/HOG；对构图变化中等 | 词典大小 512 至 4096 时签名 2 至 16 KiB/张；倒排表适合大规模日 | 中 | 词典需离线训练与版本管理；空间信息丢失，易受大量相似视觉词影响 | 可作为大规模检索备选；默认优先 VLAD |
| 5. VLAD / Fisher 向量 | 基于现有 RootSIFT 的局部聚合签名；固定词典、PCA/白化与量化参数版本化 | 在非学习检索中区分度较高；保留局部残差信息，对同场景与姿态变化较稳 | 词典 32 至 64 个中心、PCA 64 维时签名约 8 至 16 KiB/张，量化后约 2 至 4 KiB/张；离线资产小于 100 KiB | 中高 | 每张需一次描述子到中心的指派，增加单图计算；词典与特征版本绑定；需多样化样本标定 | 推荐作为默认混合路线的主索引通道 |
| 6. 学习型嵌入（Apple Vision / Core ML） | 平台 Vision 特征打印或随应用打包的视觉模型；依赖 ANE/Metal 推理 | 语义检索强，细粒度近重复需校准 | 需要系统版本绑定或模型体积/许可/回退路径 | 高 | 不采用学习模型 | 已按用户决定 pass，不进入任何阶段与默认配置 |
| 7. 分阶段局部预筛（描述子子采样或粗量化后再全量） | 复用 RootSIFT，增加每对粗匹配 | 依赖预筛阈值；对弱纹理、少关键点敏感 | 可降低单对成本，但当前主要浪费来自照片对数量；Metal 下全量搜索已较快 | 中 | 阈值难保证不漏检；与 Metal 误检复核机制叠加后复杂度高 | 作为备选，不列入首期 |
| 8. 代表图/锚点预聚类 | 先取代表照片比较再扩展 | 依赖代表选取；与完全链接语义耦合复杂 | 仍需证明所有跨簇照片对合格；容易出现漏边或过度合并 | 高 | 组内最低分、并列规则、历史组 ID 难以与现有完全链接保持一致 | 不推荐 |

### 2.1 按基线回算的候选规模

以下回算仅使用[历史照片对数据](../../report/lumix261220/pairs.csv)和[历史分组](../../report/lumix261220/groups.json)，用于验证候选思路的可压缩空间，不能直接作为生产默认阈值。时间列按文件名数字序近似日内拍摄顺序，生产以 `captureTime` 排序。

| 候选策略 | 候选对数 | 占 9,180 | 覆盖全部 `similar`（98） | 覆盖组内边（63） | 说明 |
| --- | ---: | ---: | ---: | ---: | --- |
| 全量比较 | 9,180 | 100% | 98 / 98 | 63 / 63 | 当前基线 |
| 构图阈值 `color ≥ 0.90 且 gradient ≥ 0.85` | 719 | 7.8% | 98 / 98 | 63 / 63 | 仅本图库；阈值需通用标定 |
| 构图阈值 `color ≥ 0.85 且 gradient ≥ 0.75` | 1,379 | 15.0% | 98 / 98 | 63 / 63 | 更保守的初始包络 |
| 日内顺序 ±4 邻域 | 534 | 5.8% | 81 / 98 | 60 / 63 | 时间通道单独会漏组内边 |
| 顺序 ±6 邻域 | 795 | 8.7% | 93 / 98 | 63 / 63 | 覆盖全部组内边 |
| 顺序 ±4 邻域 ∪ 构图 top-8 | 934 | 10.2% | 95 / 98 | 63 / 63 | 漏掉的 3 对为跨组 `similar` |
| 顺序 ±4 邻域 ∪ 构图 top-8 ∪ 构图阈值 `.90/.85` | 1,167 | 12.7% | 98 / 98 | 63 / 63 | 阶段 1 候选规模示例 |
| 顺序 ±4 邻域 ∪ 构图 top-8 ∪ 构图阈值 `.85/.75` | 1,690 | 18.4% | 98 / 98 | 63 / 63 | 更保守的阶段 1 示例 |
| 仅严格分数上界 `< 0.75` 排除 | 9,180 | 100% | 98 / 98 | 63 / 63 | 数学安全但收益接近零 |

上述结果支持以下判断：时间邻域与构图 top-K 的组合能够以约 10% 的照片对覆盖全部组内边；加入构图阈值带后可以覆盖全部 98 条 `similar`；单一全局阈值在本图库看似有效，同一拍摄日内大量照片对的全局构图接近，该阈值在其他图库的稳定性需另行标定。默认路线需要同时具备低成本的全局与时间通道、区分度更高的 RootSIFT 检索索引，以及在不满足条件时回到全量比较的回退路径。

表内时间列按文件名数字序近似拍摄顺序；生产时间通道增加 `timeWindowSeconds` 上限并改用真实 `captureTime`。设置生产默认参数前，必须按真实拍摄时间和完整时间窗重算各通道候选数与覆盖率，表中序号邻域结果只用于判断时间通道的可行性。

### 2.2 单日基线准确率回放（2026-12-23）

使用当前 136 张真实图库的全量两两结果（[pairs.csv](../../report/lumix261220/pairs.csv)、[groups.json](../../report/lumix261220/groups.json)）作为真值：9,180 对中 `similar` 98 对、组内边 63 对、相似组 27 个。使用当前特征实现提取 136 张的真实 RootSIFT 描述子（合计 163,121 行，与基线 22,021,335 匹配行口径一致）；VLAD 词典使用应用内置 24 张示例图（27,584 条描述子，与验收图库独立）按固定随机种子 k-means 训练 64 个中心，未使用任何学习模型。候选集合通过基线记录执行完整的完全链接聚类核对。

| 候选策略 | 候选对数 | 占 9,180 | 基线 `similar` 覆盖 | 组内边覆盖 | 27 组一致 |
| --- | ---: | ---: | ---: | ---: | --- |
| 全量两两基线 | 9,180 | 100% | 98 / 98 | 63 / 63 | 是 |
| 时间 ±6 邻域且窗口 ≤60 秒 | 570 | 6.21% | 93 / 98 | 63 / 63 | 是 |
| 构图阈值 `color ≥ 0.90 且 gradient ≥ 0.85` | 719 | 7.83% | 98 / 98 | 63 / 63 | 是 |
| VLAD K=64 直接 top-10 | 930 | 10.13% | 98 / 98 | 63 / 63 | 是 |
| **VLAD K=64 互近邻 top-10 ∪ 时间 ±6/60 秒** | **696** | **7.58%** | **98 / 98** | **63 / 63** | **是** |
| 上一种策略的 int8 量化签名 | 695 | 7.57% | 98 / 98 | 63 / 63 | 是 |
| 上一种策略的 IVF（nlist=8，nprobe=2，精确重排） | 700 | 7.63% | 98 / 98 | 63 / 63 | 是 |
| 上一种策略的 IVF（nlist=8，nprobe=1） | 752 | 8.19% | 98 / 98 | 63 / 63 | 是 |
| VLAD K=64 直接 top-8 | 750 | 8.17% | 97 / 98 | 63 / 63 | 是 |
| pHash + dHash top-8 | 708 | 7.71% | 84 / 98 | 60 / 63 | 否 |

回放表明：仅时间或仅 pHash 通道会漏掉部分相似照片；构图阈值在单日上覆盖完整但通用性需另测；RootSIFT VLAD 直接 top-10 已达到 98/98 与 27 组完全一致，加入时间邻域并采用互近邻交集后进一步降到 696 对，未使用学习模型。相位哈希在本连拍库上补充收益有限，定为可选弱通道。固定独立词典、多场景、长连拍及 HNSW 实测见 2.3 节与补充报告。

### 2.3 固定词典、多场景与长连拍补充审计（2026-12-23）

补充审计见[候选审计报告](../../report/261223_candidateAudit.md)、[多场景复核](../../report/261223_candidateMultiSceneValidation.md)和[HNSW 实测报告](../../report/261223_hnswProbe.md)。固定词典由 6 个留出示例场景、7,164 条 RootSIFT 描述子、K=64 训练，与测试图库独立；真实 CPU/Metal 双后端通过当前核心 `evaluatePair` 与 `decidePair` 逐对核对，三套数据两后端 `pairs.csv` 逐字节一致，Metal 无回退，已比较对的判定、分数与证据字段与基线一致。

| 数据集 | 全量基线 | 主路线初次精比较 | 连通分量补比后 |
| --- | --- | --- | --- |
| 真实单日 136 张 | 9,180 对、`similar` 98、组内边 63、27 组 | 711 对（7.75%）、97/98、63/63、27 组一致 | 补比 4 对，共 715 对（7.79%）、98/98、63/63、27 组一致 |
| 多场景派生 128 张（4 日×32） | 1,984 对、`similar` 124、组内边 123、39 组 | 374 对（18.85%）、124/124、123/123、39 组一致 | 新增 0 对，保持 374 对 |
| 长连拍 48 张（18 张同场景微变连拍） | 1,128 对、`similar` 168、组内边 168、16 组 | 143 对（12.68%）、126/168、仅 15/16 组一致，1 组被拆为 4 组 | 补比 42 对，共 185 对（16.40%）、168/168、16 组一致 |

审计结论：

- 固定词典下真实单日初次候选漏 1 条跨组 `similar`，分组仍一致；长连拍初次候选漏 42 条组内边并拆分大组。初次精比较后按已确认 `similar` 边的无向连通分量补比缺失照片对，三套数据的逐对召回和分组均与全量基线一致；补比必须作为候选规划的固定步骤。
- 真实单日主路线与构图低阈值 `0.85/0.75` 取并集为 1,563 对（17.03%），初次即覆盖 98/98、27 组一致；构图扩展可减少漏检但精比较开销明显高于主路线加补比。
- 时间单通道在真实单日覆盖 93/98 且分组一致，在多场景漏 13 条组内边并拆分 6 组；构图阈值 `0.90/0.85` 与 `0.85/0.75` 在多场景分别漏 8 条与 4 条低对比度/弱纹理 `similar`；pHash/dHash Hamming ≤8/≤12 仅覆盖 75/124 与 103/124 且拆分分组，默认不并入。
- 多场景发现无 EXIF 的 `fileModified` 时间与无偏移 EXIF 混合时存在约 8 小时偏移，时间通道漏掉 peak 组 3 条组内边；VLAD 互近邻双向覆盖该组。弱纹理低对比样本标准只需 3 行描述子而弱纹理重提取 101 行；零描述子样本需显式豁免或回退。
- HNSW 在真实单日两份独立词典向量上 `recall@10=1.0000`，新 6 场景词典 6 组参数邻居与精确扫描一致，但候选仍为 711 对、97/98，说明 ANN 近似误差与候选漏检独立；精确扫描在 136 张（8.79 ms）与 1,000 张（480.2 ms）单次批处理成本低于 HNSW 构建加查询（176 ms + 6.53 ms 与 2.28 s + 118.5 ms）；5,000 合成集 M=16、efC=200、efS=128/256 的 recall@10 为 0.9782/0.9853，构建 15.18 s，索引 156.95 MiB。固定尺度 127 的 int8 在归一化 VLAD 上仅产生 -4 至 4 有效值，与 f32 精确 top-10 重合率从 136 张 96.40% 降至 5,000 张 64.46%，生产启用量化前需改为按向量最大值缩放并重新标定。

## 3. 推荐架构与默认路线

### 3.1 默认路线结论

最终默认路线定义为 **混合候选检索路由（`hybrid`）**：以时间/连拍邻域、现有全局颜色/HOG 构图通道和基于 RootSIFT 的无学习 VLAD 检索向量与 HNSW/IVF-PQ 索引生成候选照片对，对候选执行现有完整精比较，并对已确认 `similar` 边的连通分量补比全部缺失照片对；对阈值边界、低可靠性、弱纹理、抽样审计和异常情况执行边界回退或整日全量回退；聚类继续使用完全链接语义，未比较照片对作为不可合并边处理。学习型模型路线已排除，不使用 ANE 运行学习模型。

分阶段的默认切换顺序如下：

1. **兼容基线模式 `full`**：保留现有全量照片对与完整比较路径，作为开发、对照和故障回退模式。
2. **阶段 1 候选模式 `timeLayout`**：时间邻域、全局构图通道与感知哈希，先以影子模式记录候选计划和召回，再允许启用候选精比较。
3. **阶段 2 默认模式 `hybrid`**：在 `timeLayout` 基础上加入版本化 RootSIFT VLAD 向量与 HNSW/IVF-PQ 索引、已确认相似边连通分量补比，完成流式重叠、稀疏记录和线程修复后，满足第 8 节硬性门槛才切换为应用默认；Metal 多对批量与更深层特征优化在阶段 3 继续推进目标耗时。
4. **执行加速**：GPU/Metal 继续用于现有 RootSIFT 邻居搜索、候选复核和可选的向量距离批处理；ANE 不参与本方案。

若阶段 2 的多样性样本标定未通过，则默认回退到 `timeLayout`，不启用 `hybrid`；若 `timeLayout` 也未通过，则默认保持 `full`。

阶段 2 开工前必须先固定一份可离线分发的版本化 VLAD 词典、PCA 与量化资产，记录训练数据来源、许可和 SHA-256；词典训练样本与验收图库隔离，或按拍摄日留一交叉验证。资产未就绪时先完成并验证 `timeLayout` 候选模式，不以未落盘资产作为候选路由交付的前置依赖。

### 3.2 多通道候选生成

候选规划按拍摄日进行，所有通道只读取已生成的单图签名和已有元数据，不改变单图特征语义，也不触发额外图像解码。

1. **时间/连拍通道。** 按 `dayBatch` 中的拍摄顺序（与现有日期分区和日内排序一致）取每张照片向前、向后各 `timeNeighborsPerSide` 张，且限制在 `timeWindowSeconds` 内；照片时间来源为 `fileModified` 时扩大时间窗或降低时间通道权重，并记录 `timeFallbackCount`。相同拍摄时刻按现有稳定排序键判定，不依赖并发完成顺序。
2. **全局构图通道。** 为每张照片保留/引用已有三层 Lab/HOG 金字塔向量。日内照片数不超过 `layoutExactPhotos` 时对所有照片对计算现有 `compareLayout` 的轻量标量结果，时间开销相对精比较可忽略；超过时先用紧凑投影或候选索引取短名单，再对短名单计算完整构图向量。输出：
   - 每张照片构图相似度 top-K 的对称并集；
   - 构图阈值包络内的高相似照片对；
   - 与阈值边界带相交的照片对。
3. **RootSIFT 检索索引通道。** 从每张照片已提取的 RootSIFT 描述子（标准关键点少于 64 时使用弱纹理描述子，零描述子照片单独标记）生成版本化 VLAD 签名：固定词典聚类、PCA/白化、幂次与 L2 归一化、按向量最大值缩放或经标定的量化；不训练或加载视觉模型。使用 HNSW 或 IVF-PQ 索引做近似向量检索，日内照片数不超过 `indexExactPhotos` 时用精确余弦扫描，超过时按 HNSW 或 IVF 近似检索；每张照片取 top-K 后支持互近邻交集模式（`vladMutualOnly`），与时间邻域取并集，重复照片对去重。词典、PCA、归一化、量化参数与索引版本写入 `retrievalFingerprint`。
4. **感知哈希通道。** 从已有分析灰度/彩色视图生成 64 位 pHash/dHash 与颜色布局摘要，按 Hamming 距离或 top-K 取邻居，作为轻量补充。该通道只增加候选，不参与判定。
5. **相同源与失败照片。** 对 `contentDigest` 非空且相同的照片对先放入候选集合（对应 `hasIdenticalSource` 的 `similar` 提前返回路径）。对任一照片首次特征提取失败或来源不可用的照片，候选规划必须为该照片涉及的全部照片对生成不可用记录，保持现有 `sourceUnavailableCount` 校验关系，不因候选过滤少记失败对。
6. **并集与上限。** 合并所有通道，按 `(firstIndex, secondIndex)` 去重并排序为规范候选列表。候选比例超过 `maxCandidateRatio`（例如 0.35）或边界带/弱纹理豁免数量超过预算时，当日自动切换 `full` 全量比较，并记录 `fallbackReason`；不截断候选列表。
7. **已确认相似边连通分量补比。** 初次候选精比较完成后，将已确认 `verdict == similar` 的候选边构成无向图，对每个含至少两张照片的连通分量补比其中所有尚未比较的照片对。补比集合追加到精比较计划，并计入总候选比例与预算；超过 `componentCompletionMaxPairs` 或累计 `maxCandidateRatio` 时当日切换 `full`，不截断。补比只覆盖已确认相似边连通分量内部的缺失对；独立分量之间没有确认路径的边由边界扩展、审计抽样、影子验收和整日回退覆盖。

### 3.3 定向精比较与边界回退

候选照片对继续调用现有 [evaluatePair](../../../similarityCore/src/pairEvaluator.cpp#L735) 和 [decidePair](../../../similarityCore/src/decisionPolicy.cpp#L89)，匹配阈值、RANSAC、对齐 SSIM、融合权重和判定门槛不变。Metal 后端继续使用前 9 候选加 CPU 误差界复核，CPU 后端保持全量路径。

回退规则分为四层：

1. **候选边界带回退。** 构图阈值、检索 top-K 截断、Hashing 距离阈值附近设置 `boundaryMargin`：包括阈值附近区间、与第 K 名分数相差不超过 `cutoffEpsilon` 的并列/近似并列邻居，以及 top-K 末位候选的扩展环。边界带照片对直接进入精比较。
2. **低可靠与特殊内容豁免。** 构图布局权重低于 `layoutMinWeight`、曝光/清晰度低、弱纹理照片（关键点少于 `weakTextureKeypoints`）、存在来源回退或时间回退的照片，不直接按经验阈值排除；将其时间邻域、构图/索引候选和弱纹理照片对纳入候选。豁免照片对数量超过预算时切换整日 `full`。
3. **分数边界复核。** 精比较结果中综合分处于 `mergeThreshold` 附近区间（如 `0.72` 至 `0.78`）、或因几何/结构门槛处于临界状态的照片对记录为边界对；若其中任一端照片存在未生成的下一环候选，则按确定顺序扩展至多 `maxExpansionRounds` 轮（如 1 轮）并比较新增照片对。扩展预算耗尽时切换整日 `full`。
4. **确定性审计与整日回退。** 从被跳过的照片对中按 `pairKey` 的稳定哈希抽取固定预算样本（如最多 64 对或 1‰），执行完整精比较。若抽样中出现 `similar` 判定，当日立即切换 `full` 重新比较全部照片对并记录 `auditHit`。索引不可用、词典缺失或版本不匹配、配置无效、签名异常、候选/边界超过上限、日照片数低于 `minPhotosForCandidates` 时也切换到 `full`；`full` 的结果与现有流程逐对一致。

候选门控只决定是否执行精比较，不直接产生 `similar`、`different` 或 `uncertain` 判定。被跳过的照片对不写入证据判定；其含义为“未比较、不可合并”。

候选精比较完成后、分数边界扩展与确定性审计前，执行一次已确认相似边连通分量补比：补比新增对使用相同 `evaluatePair`/`decidePair` 完整精比较并写入稀疏记录，进度中计入 `componentCompletionPairs`；补比结果可能使完全链接合并更多照片，但不会引入未比较边。补比后的总精比较集合才作为 `pairsDone` 与 `maxCandidateRatio` 的最终口径。

### 3.4 完全链接兼容

[completeLinkage](../../../similarityCore/src/completeLinkage.cpp#L30) 的合并条件为“跨簇所有照片对均为 `similar`”。稀疏记录下：

- 只有完整记录且 `verdict == similar` 的照片对可作为可合并边；被跳过的照片对按不可合并边处理，等价于原有不可链接标记。
- 合并选边顺序、最高分选择、并列时保留活动簇顺序中的先出现项、合并后 `min(score)` 与 `linkable = 左侧 && 右侧` 规则保持不变。
- 被跳过的照片对作为不可合并边，不会自行参与合并。删除可合并边会改变最高分选边顺序；若漏掉真实的可合并边，剩余边可能组合出与全量不同的组。基线保真依赖全部 98 条基线 `similar` 边（含 63 条组内边）均被完整比较且判定一致，阶段验收逐对核对。
- 组内最低分 [makeGroup](../../../similarityCore/src/groupAssembler.cpp#L45) 需要组内全部 `m(m − 1) / 2` 条完整记录；桥接校验同时要求相似组内不存在被跳过或缺失记录，正常组和跨组照片对允许为跳过状态。
- 跨组 `similar` 照片对不参与合并，但纳入逐对保真统计：阶段 2 目标为 98/98 全部被候选覆盖并在影子对照中与基线一致。

### 3.5 模型路线排除与向量索引边界

学习型图像嵌入（Apple Vision、Core ML、ANE 模型推理）已按用户决定 pass，不进入任何阶段、配置或默认路线。本方案所指的“向量嵌入”限于非学习聚合向量：RootSIFT VLAD/Fisher/BoW、颜色/HOG 金字塔、pHash/dHash。

- 向量签名依赖固定词典、PCA/量化参数和版本哈希；离线资产来源、训练样本与验收图库隔离或按拍摄日留一交叉验证、许可和文件哈希必须在阶段 2 前确定。
- 索引实现采用 HNSW 或 IVF-PQ 非学习近似索引；136 张小规模日以精确扫描提供召回上界，正式启用前必须在真实向量集合上测量索引 `recall@K`、候选召回、确定性和查询耗时。HNSW 实测：136 张两份独立词典向量 `recall@10=1.0000`；1,000 张合成集 M=16、efC=200、efS=16 为 0.9991；5,000 张合成集为 0.9782 至 0.9853（M=16、efC=200、efS=128/256）。136 与 1,000 张单次批处理中精确扫描总成本低于 HNSW 构建加查询，`indexExactPhotos=1024` 保留精确路径；近似索引未能达到 A1/A2 门槛时，回退到精确向量扫描或整日 `full`。
- 量化和向量维度须与索引一起版本化。按 127 固定尺度量化的 int8 仅产生 -4 至 4 有效值，5,000 合成规模下与 f32 精确 top-10 重合率降至 64.46%；生产启用 int8 前须使用按向量最大值缩放并保存尺度，未标定前默认保持 f32。
- GPU/Metal 继续承担现有 RootSIFT 近邻搜索、CPU 误差界复核与可选批量距离计算；ANE 不参与向量生成或索引查询。
- 近似索引的漏检风险由边界带、弱点豁免、审计抽样、连通分量补比和候选超限整日回退覆盖；单日与派生多场景已确认独立样本训练的 VLAD 覆盖完整，生产图库阈值仍需独立标定。

## 4. 数据流、数据结构、阈值与预算

### 4.1 目标数据流

```mermaid
flowchart TD
    A[请求与按日分区] --> B[分窗口提取现有特征]
    B --> C[生成/更新单图检索签名]
    C --> D[多通道候选规划]
    D --> E[去重排序与边界标记]
    E --> F[候选照片对精比较]
    F --> K[已确认相似边连通分量补比]
    K --> G[边界复核与确定性审计]
    G --> H[稀疏记录与完全链接聚类]
    H --> I[分组组装、版本校验与发布]
    C -. 签名就绪 .-> J[流式提前生成时间/索引候选]
    J --> E
    F -. GPU 匹配与 CPU 验证重叠 .-> F
```

1. 按现有 `partitionByDay` 分区和日内排序处理；未知日期日保持当前逻辑（仅摘要、不比较）。
2. 将特征提取按窗口调度：每完成一个照片窗口即产生全局特征、RootSIFT 描述子、质量量、可选弱纹理描述子和检索签名；窗口按日内顺序推进，允许特征提取与候选择优比较重叠，窗口大小为可配置的 `featureWindow`，并受现有特征缓存预算约束。
3. 候选规划器对已知日期生成规范候选计划；时间候选可在相邻窗口特征就绪后提前进入精比较。索引通道与最终候选集合在所有签名就绪后收敛，同一照片对仅比较一次；最终集合与照片完成顺序无关。候选计划闭合前，不把任何照片对标记为跳过或计入旧 `pairsDone`；闭合后再把已比较对和明确跳过对映射到进度字段，避免计划扩展造成重复计数。
4. 精比较只对候选集合执行；Metal 设备可用时按批提交匹配，CPU 线程复核误差界；随后在线程内完成 RANSAC、对齐 SSIM 和判定，结果写入按 `pairIndex` 排序的稀疏记录。
5. 分数边界扩展与确定性抽样审计在候选精比较后、聚类前执行；触发整日回退时丢弃当日已比较的候选中间记录并走 `full` 路径，或在 `full` 路径覆盖所有照片对后统一组装，保证最终结果完整一致。
6. 使用完全链接对稀疏可合并边聚类；组装组、最低分、摘要和 `pairSummary`；执行 v2 桥接校验并发布。

### 4.2 建议数据结构

以下为实施阶段的建议契约名称，不改变现有对外文件的当前内容。

| 结构 | 字段 | 说明与预算要点 |
| --- | --- | --- |
| `retrievalConfig` | `mode`（`full`/`timeLayout`/`hybrid`）、`timeNeighborsPerSide`、`timeWindowSeconds`、`layoutTopK`、`layoutMinColor`、`layoutMinGradient`、`layoutBoundaryMargin`、`layoutMinWeight`、`layoutExactPhotos`、`vladTopK`、`vladMutualOnly`、`indexExactPhotos`、`pHashTopK`、`pHashMaxDistance`、`componentCompletion`、`componentCompletionMaxPairs`、`maxCandidateRatio`、`auditSampleMax`、`auditPermille`、`maxExpansionRounds`、`scoreBoundaryMargin`、`minPhotosForCandidates`、`featureWindow`、`codebookVersion` | 纳入 `analysisConfig` 并实现 `validate()`；阈值与版本进入 `retrievalFingerprint`；模式为 `full` 时保持旧路径行为 |
| `photoRetrievalSignature` | `photoId`、布局向量（引用或共享副本）、`pHash64`、VLAD 量化向量、`weakTexture` 标志、时间来源 | 布局向量约 11.4 KiB/张；VLAD 量化约 2 至 4 KiB/张；136 张约 2 至 3 MiB，1,000 张约 15 至 20 MiB；签名版本随 `retrievalFingerprint` |
| `candidateEdge` | `firstIndex`、`secondIndex`、`channels` 位图、`coarseScore`、`rank`、`disposition`（候选/边界/审计/数学安全跳过/经验跳过） | 排序键为 `pairIndex`；去重使用规范排序或有序集合；不依赖哈希表遍历顺序 |
| `dayCandidatePlan` | `totalPairs`、各通道原始对数、并集对数、边界对数、审计对数、弱纹理豁免对数、跳过对数、`fallbackReason`、`mode`、`retrievalFingerprint` | 用于诊断、进度分母和验收；候选比例超限时完整切到 `full` |
| 稀疏 `evaluatedPairs` | 按 `pairIndex` 严格递增的 `pairRecord` 向量；每对保留现有全部 `pairEvidence` 与 `pairDecision` | 只保存实际完整比较记录；被跳过对不保存证据；失败照片涉及的对仍写入不可用记录；内存 O(候选数) 而非 O(n²) |
| `pairSummary`（v2 扩展） | 保留 `totalPairs`、`sourceUnavailableCount`、`computeFailedCount`；新增 `comparedPairs`、`skippedPairs`、`candidatePairs`、`boundaryExpandedPairs`、`auditPairs`、`fallbackReason`、`mode` | Swift 模型字段做成可选以兼容旧快照；旧字段语义不变 |
| `retrievalDiagnostics` | `mode`、`requestedMode`、`fallbackReason`、索引类型/版本、词典版本、`retrievalFingerprint`、各通道生成数/并集数/跳过数、边界扩展数、审计抽样数/命中数、`candidateRatio`、各阶段耗时、Metal 批次数与回退数 | 独立于选片结果与算法判定；写入原生诊断 JSON 和检查输出；不作为用户可见结果 |
| `analysisProgress`（扩展） | 保留 6 个旧字段；新增 `comparedPairsTotal`、`comparedPairsDone`、`skippedPairs`、`boundaryPairs`、`candidateStage` | `pairsTotal` 继续为全量 `n(n−1)/2`；`pairsDone` 计已定论（完整比较或明确跳过）对数，旧界面和旧检查保持单调且最终等于 `pairsTotal`；新增字段用于候选进度行 |

### 4.3 初始阈值与标定

现有算法阈值保持不变：`feature.maxKeypoints = 1200`、`match.ratioThreshold = 0.78`、`geometry.minInliers = 24`、`geometry.minOverlap = 0.64`、`fusion.mergeThreshold = 0.75`、`fusion.minEvidenceWeight = 0.50` 等，均位于 [analysisConfig.h](../../../similarityCore/include/similarityCore/analysisConfig.h#L109)。下表为候选配置的实现起点，阶段 1 影子模式和多样化样本标定后更新，不直接当作通用固定经验值。

| 参数 | 阶段 1 初始值 | 阶段 2 目标/标定说明 |
| --- | --- | --- |
| `timeNeighborsPerSide` / `timeWindowSeconds` | 6 / 60 秒 | 按真实 `captureTime` 和连拍长度标定；`fileModified` 回退照片扩大窗口或转索引 |
| `layoutExactPhotos` / `layoutTopK` | 1,024 / 0（默认关闭，配置可开启） | 136 张全量构图标量计算成本低；真实单日开启后候选 1,563 对（17.03%）超过 A3 10% 门槛，须在独立图库重新标定后启用 |
| `layoutMinColor` / `layoutMinGradient` | 1.0 / 1.0（默认关闭） | 不能作为硬过滤；多场景低对比度边 color 0.648–0.793、gradient 0.627–0.659，阈值漏 4 至 8 条 `similar`；保留高阈值上界、top-K 与低可靠性豁免 |
| `layoutBoundaryMargin` / `layoutMinWeight` | 0.05 / 0.20 | 低于 `layoutMinWeight` 时构图可靠性不足，进入豁免或回退 |
| `vladTopK` / `vladMutualOnly` / `codebookVersion` | 10 / 开启 / 固定版本 | 词典、PCA、量化参数按独立训练样本离线生成并版本化；24 张示例词典单日初次 696 对、98/98；6 场景固定词典单日初次 711 对、97/98，补比后 715 对、98/98；含 9 对审计抽样的当前实现为 724 对、7.89%；多场景 374 对、124/124；不满足目标时调 K 或改用 BoW/Fisher 对比 |
| `componentCompletion` / `componentCompletionMaxPairs` | 开启 / 512 对 | 初次精比较后对已确认 `similar` 边连通分量补比缺失对；单日新增 4 对，长连拍新增 42 对，多场景新增 0 对；计入总候选比例与预算，超限整日回退 `full` |
| `indexExactPhotos` / HNSW 参数 | 1,024；超过后 M=16、efConstruction=200，efSearch 16（≤2,000 张）、256（≤6,000 张）或 512 | 已接入 `vladIndex.h/.cpp`：阈值内 BLAS 精确扫描，超过后确定性 HNSW；136/1,000/5,000 向量探针 recall@10 为 1.0000/0.9991/0.97906；索引模式与版本写入诊断与 `retrievalFingerprint` |
| `pHashTopK` / `pHashMaxDistance` | 4 / 16 | 默认不并入；单日 top-8 为 84/98，多场景 Hamming ≤8/≤12 仅覆盖 75/124 与 103/124 且拆分分组；仅在独立图库验证后作为可选弱通道 |
| `maxCandidateRatio` / `auditPermille` / `auditSampleMax` | 0.35 / 1‰ / 64 | 按包含连通分量补比后的总精比较集合统计；超限整日回退 `full`；审计抽样由稳定哈希决定 |
| `scoreBoundaryMargin` / `maxExpansionRounds` | 0.03 / 1 | 覆盖 `mergeThreshold` 附近分数；扩展环数量受限，超限回退 |
| `minPhotosForCandidates` | 24 | 照片数较少的日期直接 `full`，降低固定开销与边界误差 |
| `featureWindow` | 16 | 首个窗口取 `featureWindow/2`（默认 8 张）完成特征提取后提前精比较时间候选，后续按 16 张窗口提取；控制首批延迟与线程调度开销 |

阈值标定需记录：基线图库与多场景真实图库上的候选集、每通道命中、被跳过对中的影子完整判定、组内边覆盖率和 98 条 `similar` 覆盖率。任何阈值修改都应更新 `codebookVersion`/`retrievalConfig` 并生成新的 `retrievalFingerprint`。VLAD 词典、PCA 和量化参数必须使用独立训练样本，或按拍摄日留一交叉验证，避免在 136 张基线同时训练和验收造成过拟合。

### 4.4 内存与预算更新

[estimatePeak](../../../pickpickApp/bridge/similarityBridge.mm#L978) 和执行前预算检查必须同步修改，不能沿用只按全量照片对估算的模型。

- **记录存储。** 仅按 `comparedPairs` 估算 `pairRecord`；另计稀疏索引、排序后的 pairIndex 表、候选计划与边界/审计集合。失败照片产生的不可用记录按实际数量计入。移除当日结果对 `n(n−1)/2` 全部记录的复制要求，或保留按需临时组装上限。
- **签名与索引。** 计入布局向量、VLAD 量化向量、pHash、词典/PCA 常量、索引桶与临时指派缓冲；每张约 14 至 16 KiB 量级，1,000 张约 16 MiB；若引用 `photoFeatures` 已有全局向量，共享存储只计一次。
- **流式与缓存。** 计入窗口内 `pinned` 特征、等待配对但在缓存中淘汰后重取的副本、候选队列、边界扩展队列、审计队列。窗口大小与现有 `featureStore` 预算和 1,536 MiB 分析预算联动；超过预算时缩小窗口或切换到 `full` 并记录原因。
- **Metal 批量。** 批内输入描述子缓冲、输出候选缓冲、线程组临时区、CPU 复核缓冲与在途命令缓冲都计入；沿用单对约 600 KiB 输入和 9 槽候选的估算，按 `batchSize` 乘以缓冲槽数并加分配器余量。当前 `metalPairBytes`（[similarityBridge.mm](../../../pickpickApp/bridge/similarityBridge.mm#L963)）扩展为批量版本。
- **压力目标。** 408 张同日与 1,000 张同日仍需在执行前按实际候选上限和照片数估算；实际峰值不得超过 `estimatePeak` 的估算值与 1,536 MiB 预算。1,000 张同日是否解除拒绝，以阶段 3 实测为准，不以取消预算检查换取通过。

### 4.5 执行优化

1. **流式特征与比较重叠。** 当前 [pairScheduler.cpp](../../../similarityCore/src/pairScheduler.cpp#L216) 先完成整块特征再比较；改为按 `featureWindow` 分窗口，每个窗口完成特征与签名后立即生成该窗口可见候选并启动精比较，同时下一窗口继续提取特征。比较所需特征按现有 `featureStore` 保留/重取；线程写入固定 `pairIndex` 槽位，结果与完成顺序无关。首批时间候选可在两个相邻窗口就绪后开始，减少首批照片对等待。
2. **线程修复与配置。** 先修复 [parallelFor](../../../similarityCore/src/parallelFor.h#L54) 部分线程创建失败时的回收与异常传播（并入现有 Metal 方案的前置项），再按硬件并发和内存预算提高特征/比较线程数。阶段验收对比 2、4、6 线程的结果确定性与收益；OpenCV 内部仍保持单线程。
3. **Metal 批量与流水线。** 扩展 `neighborMatcher` 支持多对批量搜索或流水线提交：多个候选照片对共享一次命令缓冲提交，输入缓冲按去重后的照片描述子复用，输出按对写回；GPU 执行下一批匹配时 CPU 线程复核上一批候选并完成几何/SSIM。每对的着色器计算、前 9 候选、CPU 误差界复核与原逻辑一致；取消时不再派发新批，已提交批完成后按原规则处理未确认照片对；设备/命令失败时停用本请求 GPU 路径并由 CPU 重做未确认对。
4. **诊断分段计时。** 在核心和桥接记录解码/预处理、特征提取、签名生成、候选规划、Metal 匹配、CPU 复核、几何、结构、边界复核、审计、聚类、组装的分段耗时与计数，用于验证瓶颈转移；仅诊断，不进入判定和指纹。

## 5. 正确性、召回与完全链接保证

### 5.1 确定性

- 所有遍历按日内照片顺序、`pairIndex` 升序和稳定 ID/索引排序；候选通道并集、去重、边界扩展和审计抽样均使用确定性排序键与固定哈希函数。
- 流式完成顺序只影响入队时刻，不影响最终候选集合、每对精比较结果或分组；最终候选计划在聚类前闭合，同一对只比较一次。
- 精比较内部随机数沿用现有以两个 `photoId` 派生的 [RANSAC 种子](../../../similarityCore/src/pairEvaluator.cpp#L540)；Metal 批处理保持每对相同的分块与归约次序；CPU 复核沿用原误差界，任何无法排除遗漏的行按原路径重算。
- 诊断中时间与资源计数可变，分组、分数、判定、候选集合和指纹在相同输入/配置/版本下必须完全一致。

### 5.2 取消、错误与终态

- 候选规划（通道扫描、top-K、排序去重）、签名生成、索引构建、精比较、边界扩展、审计每批前后检查 `cancelToken`；取消时停止派发新工作，等待已提交 Metal 命令结束，丢弃迟到结果并抛出 `analysisCancelled`，不发布部分结果。
- 索引缺失/损坏、词典版本不匹配、签名计算异常按 `fallbackReason` 切换整日 `full`，索引异常不阻塞分析；GPU 设备/命令失败沿用现有停用本请求 GPU 路径并按 CPU 重做未确认对的规则；输入变化、资源错误和唯一终态沿用[桥接设计](../../design/similarityIntegration.md)的既有错误映射。
- 进度只在完整比较写入一对、明确跳过一个对或完成一天的组合后增加；GPU 回退重算、候选去重、批量重试不重复计数；`pairsDone`、`comparedPairsDone` 和日期计数保持单调，旧字段满足 `0...total`。

### 5.3 召回保证层次

1. **数学安全剪枝。** 仅用于 `identicalSource` 之外的照片对：设现有构图通道 `ramp` 与可靠性为 `r_c`、`r_g`（见 [decisionPolicy.cpp](../../../similarityCore/src/decisionPolicy.cpp#L33)），`L = 0.15·r_c·ramp_c + 0.20·r_g·ramp_g`，`W_L = 0.15·r_c + 0.20·r_g`。局部 0.25 与对齐结构 0.40 在相似度、可靠性均取最大 1 时最多贡献 0.65，因此 `S_max = (L + 0.65) / (W_L + 0.65)`。若 `S_max < mergeThreshold` 且不满足 `identicalSource`，该对不可能被判为 `similar`，可安全跳过。该式依赖当前固定权重与门槛；若未来权重、通道数或判定逻辑变化，需要同步重算版本和上界。基线中该规则在 `0.75` 下未排除照片对，在 `0.80` 下排除 18 对且无 `similar`，收益接近零，仅作附加数学安全校验。
2. **经验候选包络。** 时间、全局构图、VLAD 索引、感知哈希通道和阈值带共同构成高召回候选集合；阈值和词表版本化，并在基线、多场景真实样本和合成边界样本上以影子模式核对召回。影子模式在不改变全量结果的情况下计算候选计划与全量 `similar` 集合的交集，用于上线前标定。
3. **边界与审计回退。** 候选边界带、低可靠性/弱纹理豁免、分数边界邻区扩展和确定性跳过抽样共同防护阈值漂移；审计命中或预算超限触发整日 `full` 回退。审计抽样用于补充发现漏检，生产召回主要由候选覆盖门槛、影子标定和多场景验收承担。
4. **完全链接完整性。** 阶段验收要求 63/63 组内边完整比较且为 `similar`；被跳过对作为不可合并边不参与合并。漏掉任一条真实可合并边都可能改变后续选边顺序并产生不同分组，基线验收同时检查全部 98 条基线 `similar` 边均被命中且完整比较，才能复现原有 27 个相似组。

### 5.4 召回与判定验收集

| 类别 | 样本/构造 | 通过条件 |
| --- | --- | --- |
| 真实基线逐对 | 136 张、9,180 对；基线全量 Metal/CPU 与候选模式影子完整比较 | 所有 63 条组内边被比较且 `similar`；所有 98 条基线 `similar` 被候选覆盖且判定一致；影子完整比较确认被跳过对中 0 个 `similar`；已比较对证据、分数、原因与基线逐字段一致 |
| 真实基线逐组 | 27 个相似组、65 个相似成员、71 个正常成员 | 组数、组 ID、成员顺序、正常组、`minPairScore`、`minPairFirst`、`minPairSecond`、失败列表与基线一致 |
| 阈值边界 | 构造综合分位于 `0.74/0.75/0.76`、`mergeThreshold ± scoreBoundaryMargin`、构图阈值上下沿、top-K 第 K 与 K+1 名并列 | 边界带进入候选或扩展环；审计命中触发整日 `full`；最终判定与全量基线一致 |
| 低可靠性/偏色/暗部 | 同场景不同曝光、白平衡偏移、低曝光/低对比度照片 | 布局权重低的照片不因经验阈值被跳过；弱纹理重试与全量结果一致 |
| 弱纹理/少描述子 | 关键点少于 64、少于 8 行、空描述子、重复描述子 | 候选规划覆盖或回退；CPU 误差界/全量路径行为与基线一致，不遗漏 `weakTextureUsed` 结果 |
| 几何/结构临界 | 缩放 `0.8/1.25`、旋转 `12°`、覆盖率 `0.64`、结构冲突面积接近阈值 | 全量精比较与候选模式结果一致；临界照片对的下一环候选被复核或整日回退 |
| 时间与日期边界 | 同一拍摄时刻、`fileModified` 回退时间、未知日期、单张/两张日、0 对日 | 时间邻域排序确定；未知日和单张日不比较；回退时间不导致漏检或越界 |
| 失败与资源 | 单侧/双侧源不可用、首次特征失败、重取失败、内存估算超限、取消、Metal 设备或命令失败、索引/词典缺失或损坏 | 失败对记录数量符合原校验公式；取消唯一终态；索引不可用切换 `full`；GPU 回退重算后结果与 CPU 一致；预算超限在进入核心前拒绝 |
| 规模与确定性 | 408 张同日/分日、1,000 张同日；不同线程数、模拟完成顺序扰动、重复 3 次 | 候选计划与分组一致；峰值不超过估算与 1,536 MiB；取消与进度单调；重复运行输出一致 |

## 6. 接口、版本与迁移

### 6.1 版本与指纹

- `kFeatureVersion` 保持 `rootsift-pyramid-v1`（[version.h](../../../similarityCore/include/similarityCore/version.h)）；单图特征与质量量语义不变。
- `featureFingerprint` 与 `evidenceFingerprint` 的计算函数和输入保持原样：前者继续表示预处理与特征配置，后者继续表示匹配、几何与结构配置。精比较逐对证据不因候选路由改变。
- 新流程将 `kAlgorithmVersion` 从 `1.0.0` 提升为 `2.0.0`，以标明聚类输入照片对集合和结果契约变化；`configFingerprint` 公式保持不变，因包含算法版本字符串而产生新的值，旧快照保留其已记录的旧值。
- 新增 `retrievalFingerprint`：对 `retrievalConfig` 有效参数、模式、VLAD/BoW 版本、词典/PCA/量化哈希、索引版本和边界策略计算；在 `analysisResult`、原生诊断 JSON 和桥接校验中与其余三个指纹一起核对。若后续更换词表或特征版本，必须更新 `retrievalFingerprint` 并重跑完整验收。
- 旧 v1 结果与快照不改写：`algorithmVersion = 1.0.0` 的结果按旧密集记录规则读取、校验和展示；新构建输出 v2 结果，旧快照的选片历史、撤回、分组卡片和移入废纸篓投影继续可用。
- 桥接 `validateAndConvertResult` 按结果携带的版本或 schema 分支校验：v1 使用固定 `1.0.0` 与密集记录规则，v2 使用 `2.0.0` 与稀疏规则及新指纹核对，避免新构建读取旧结果时只与当前全局 `kAlgorithmVersion` 比较而误拒。

### 6.2 接口变更清单

| 位置 | 拟变更 | 兼容要求 |
| --- | --- | --- |
| [analysisConfig.h](../../../similarityCore/include/similarityCore/analysisConfig.h) | 新增 `retrievalConfig` 及 `validate()`；`analysisConfig` 持有该配置 | 默认模式与旧配置校验保持可用；非法阈值/版本抛出 `std::invalid_argument` |
| [analysisConfig.cpp](../../../similarityCore/src/analysisConfig.cpp) | 保持 `featureFingerprint`/`evidenceFingerprint` 函数不变；新增 `retrievalFingerprint` | 旧指纹语义不被重定义；新指纹独立版本化 |
| [similarityAnalyzer.h](../../../similarityCore/include/similarityCore/similarityAnalyzer.h) | `analysisProgress` 新增候选/跳过/边界计数；`analysisResult` 新增 `retrievalFingerprint` 与 `retrievalDiagnostics` | 旧 6 字段继续有效；新增字段为可选诊断 |
| [pairRecord.h](../../../similarityCore/include/similarityCore/pairRecord.h)、[dayResult.h](../../../similarityCore/include/similarityCore/dayResult.h) | v2 的 `dayResult.pairs` 为按 `pairIndex` 排序的稀疏完整记录；`pairSummary` 扩展计数；必要时增加 `pairSchemaVersion` 或由算法版本区分 | v1 密集记录读取路径保留；组内记录和最低分校验不放松 |
| `similarityCore/src/candidatePlanner.*`、`retrievalIndex.*`、`retrievalSignature.*`（新增） | 候选规划、确定性索引与签名生成；可选固定词典数据随核心编译或作为版本化资源 | 不引入测试框架和网络依赖；词典资源加载失败进入 `full` 回退 |
| [featureExtractor.cpp](../../../similarityCore/src/featureExtractor.cpp) | 在现有特征结果旁生成检索签名；不改变 RootSIFT、金字塔和质量量定义 | 使用现有分析图与描述子，不新增解码来源、不使用缩略图 |
| [pairScheduler.cpp](../../../similarityCore/src/pairScheduler.cpp) | 拆分窗口特征/比较调度，接入候选计划、边界扩展、审计和稀疏写入 | 取消、进度、失败记录、相同源处理保持原语义 |
| [pairEvaluator.cpp](../../../similarityCore/src/pairEvaluator.cpp)、[metalNeighborMatcher.mm](../../../pickpickApp/bridge/metalNeighborMatcher.mm) | 保留单对接口；新增批量/流水线匹配接口，沿用前 9 候选和 CPU 复核 | `PICKPICK_MATCHER=cpu` 与设备失败回退保持；每对结果与单对调用一致 |
| [completeLinkage.cpp](../../../similarityCore/src/completeLinkage.cpp)、[groupAssembler.cpp](../../../similarityCore/src/groupAssembler.cpp) | 稀疏边查询与 v2 组最低分、校验；保持选边顺序与并列规则 | 相同可合并边集合下与旧聚类逐项一致；旧密集输入由适配层转换 |
| [similarityBridge.mm](../../../pickpickApp/bridge/similarityBridge.mm)、`similarityBridge.h` | 新配置标识/模式开关；v2 校验分支；新增 DTO 字段；更新 `estimatePeak`、进度映射、诊断 JSON 和 `startRequest` | v1 请求/结果校验保持；新字段可选；预算拒绝仍在进入核心前完成 |
| [similarityGroupingProvider.swift](../../../pickpickApp/services/similarityGroupingProvider.swift)、[groupingModels.swift](../../../pickpickApp/models/groupingModels.swift)、[groupingValidator.swift](../../../pickpickApp/services/groupingValidator.swift) | 映射可选 `pairSummary`/检索摘要/进度字段，增加 v2 校验分支 | 旧快照缺少新字段时按 v1 规则通过；`trashSelectionBuilder` 原样保留旧快照字段并复制可选字段 |
| [appStore.swift](../../../pickpickApp/app/appStore.swift)、[analysisView.swift](../../../pickpickApp/views/analysisView.swift) | 分析页增加候选生成/精比较/跳过/边界行；首对计时改用精比较计数 | 旧进度字段仍满足原有单调检查；主画布和原图显示代码不修改 |
| [similarityScenarios.swift](../../../pickpickAppChecks/similarityScenarios.swift)、独立检查程序 | 更新 S03/S05/S06/S08/S10 预期，新增候选模式核对输出 | 不引入测试框架；真实图库只读，临时产物写入 `.tmp/` |

### 6.3 开关、默认值与回滚

- 配置字段 `retrieval.mode` 支持 `full`、`timeLayout`、`hybrid`。检查构建可通过环境变量（如 `PICKPICK_CANDIDATE`）覆盖，沿用 `PICKPICK_MATCHER` 的环境读取与非法值回退诊断方式；正式应用由构建配置决定默认值。
- 阶段 1 默认仍为 `full`，仅在检查构建启用 `timeLayout` 做影子/对照；阶段 2 通过第 8 节全部门槛后，正式应用默认切换为 `hybrid`，`timeLayout` 和 `full` 保留为可选回退。
- 自动回退优先于人工开关：索引缺失/损坏、边界或候选超限、审计命中、低可靠/特殊内容豁免超预算、照片数较少的日期直接走 `full`；回退只影响当日分析结果生成路径，不改写源文件、旧快照、选片历史或主画布。
- 回滚策略：出现任一召回差异、分组差异、确定性失败、取消/终态错误或预算超限时，将默认模式切回 `full`（必要时通过环境变量或配置强制），保留新代码与诊断字段；`full` 模式继续使用原全量比较算法和 Metal/CPU 后端。回滚不删除旧结果，旧 v1 快照仍可读取；重新分析沿用同一清单 revision 生成新快照，按原规则保留稳定 `photoId` 的选片状态和历史。

## 7. 性能目标

### 7.1 收益来源与限制

- 仅候选路由与连通分量补比的收益：136 张真实单日以 6 场景固定词典初次候选 711 对（7.75%），补比后 715 对（7.79%），加 9 对审计抽样为 724 对（7.89%）；默认线程 8/6、首窗 8 张时实测 Metal 8.14 秒、CPU 10.92 秒，首批 0.675 秒（Metal）与 0.720 秒（CPU），详见[清单执行记录](../../report/261224_todoExecution.md)。候选阶段目标 700 至 720 对；当前实测已达到 Metal 10 秒与首批 1 秒目标。
- 要进一步降低总耗时，需要流式特征/比较重叠、修复 `parallelFor` 后提高线程数以及 Metal 批量/流水线；这些改造的收益需以实测为准。若特征提取仍维持约 12 秒，10 秒目标无法只靠候选路由达成，此时先以核心耗时下降和首批延迟作为阶段 2 门槛，再根据分段计时决定是否投入特征提取优化。
- CPU 回退后端同样受益于候选缩减和线程修复；`PICKPICK_MATCHER=cpu` 继续可用。

### 7.2 量化目标

以下以同一 Apple M4、Release 构建、`/Users/wilbur/project/lumix261220` 136 张、至少三轮交替运行取中位数为准；基线与候选使用同一构建的 `full`/`hybrid` 对照。

| 指标 | 当前基线 | 阶段 1 门槛（`timeLayout`） | 阶段 2/默认门槛（`hybrid`） | 目标值 |
| --- | ---: | ---: | ---: | ---: |
| 候选照片对数 / 比例 | 9,180 / 100% | ≤ 1,836 / ≤ 20% | ≤ 918 / ≤ 10% | ≤ 800 / ≤ 8.7% |
| 描述子处理行数 | 22,021,335 | ≤ 4,500,000 | ≤ 2,500,000 | ≤ 2,200,000 |
| Metal 核心总耗时 | 43.80 秒 | 记录影子与候选对照耗时，不设速度门槛 | ≤ 15.0 秒 | ≤ 10.0 秒 |
| 首批照片对出现时间 | 约 12.5 秒 | 记录，不设速度门槛 | ≤ 2.0 秒 | ≤ 1.0 秒 |
| CPU 回退核心总耗时 | 119.79 秒 | 记录，不设速度门槛 | ≤ 30.0 秒 | ≤ 25.0 秒 |
| Metal 运行 GPU 回退行数 | 0 | 0 | 0 | 0 |
| 408 张同日 | 314.81 秒 | 记录基线变化 | ≤ 150 秒 | ≤ 90 秒 |
| 1,000 张同日 | 进入核心前被拒绝 | 记录估算 | 估算与实测均不超过 1,536 MiB，不再仅因全量照片对存储被拒绝 | 同左并记录峰值 |
| 峰值分析内存 | 136 张与 408 张按估算核对 | 不超过 `estimatePeak` | 不超过估算与 1,536 MiB | 同左 |

阶段 1 只实施影子候选统计，不要求候选精比较速度与首批时间；阶段 2 接入流式窗口、线程修复、连通分量补比和候选精比较后才执行总耗时与首批时间门槛。候选对数门槛按包含补比与审计后的最终精比较集合统计；当前单日实测 724 对（7.89%）已满足阶段 2 的 ≤918 对（≤10%）。当前实现已默认 `hybrid` 并通过单日硬门槛与目标（Metal 8.14 秒、CPU 10.92 秒、首批 0.675 秒；候选 724 对）；408/1,000 张压力测试按用户决定取消。阶段 2 门槛的 15 秒值与目标 10 秒值分开记录：前者作为可交付的硬性回归门槛，后者作为特征阶段优化和流式执行的期望目标。任何一项硬性门槛未通过时，不切换正式默认模式。VLAD 签名生成耗时单独记录，当前未实测；若 1200 个描述子到 32 至 64 个中心的赋值耗时超过特征阶段增量预算，先减少中心数、量化维度或移到批量/GPU 路径，再决定默认模式。

## 8. 验收方案与门槛

### 8.1 验收方法

1. **冻结并重建基线。** 在同一 Release 构建和同一 M4 上，对 `/Users/wilbur/project/lumix261220` 只读运行 `full` 模式，记录配置、模式、四个指纹（含新 `retrievalFingerprint`）、原生结果 JSON、照片对记录、分组、分段耗时、峰值内存和实际 Metal/CPU 状态。逐文件记录 272 个源文件的 SHA-256 与修改时间，验收结束后核对未变化；不修改图库内容，不联网，临时输出只写入 `.tmp/`。
2. **影子候选回算。** 在尚未启用候选精比较的构建中，对同一次全量结果运行候选规划器，记录每通道候选、并集、边界、审计样本、连通分量补比计划与跳过对，并用全量记录核对候选覆盖率与跳过对中的 `similar` 数量。阶段 1 以影子结果标定阈值；任何 `similar` 被跳过即停止对应模式启用。
3. **候选模式逐对与逐组对照。** 运行 `hybrid`（及 `timeLayout`）Metal 与 CPU 各三轮。逐对比较已比较记录的 `pairEvidence`、`pairDecision`、`evidenceFingerprint` 与基线；检查组内全部 63 条边和全部 98 条基线 `similar` 是否被覆盖；逐组核对 27 个相似组、65 个相似成员、71 个正常成员、组 ID、成员顺序、最低分及照片对、失败列表和 `pairSummary`。
4. **合成边界与故障样本。** 按第 5.4 节构造独立副本与派生输入，覆盖阈值边界、低可靠性、弱纹理、几何/结构临界、相同时间/日期回退、失败源、索引/词典异常、GPU 故障、取消与预算超限；对照同输入 `full` 的结果，检查回退诊断。
5. **规模与兼容检查。** 沿用现有 S03/S05/S06/S08/S10 场景方式复核取消、错误映射、资源额度、进度与终态；补充 408 张和 1,000 张压力；检查旧 v1 快照、旧选片历史和移入废纸篓投影可读；复核原图显示检查（预览、单图、双图、JPG/RAW 原图）未受影响。所有检查使用独立命令行程序，不引入测试框架。

### 8.2 硬性验收门槛

| 编号 | 检查项 | 通过条件 |
| --- | --- | --- |
| A1 | 逐对召回 | 136 张基线中 63/63 组内边被完整比较且判定 `similar`；98/98 基线 `similar` 被最终候选集合（含连通分量补比）覆盖并与全量判定一致；初始候选召回与补比新增对数单独记录；影子完整比较显示被跳过对中 `similar` 数量为 0；已比较对的证据、分数、判定、原因和 `evidenceFingerprint` 逐字段一致 |
| A2 | 逐组一致性 | 27 个相似组、65 个相似成员、71 个正常成员的数量、组 ID、成员顺序、`minPairScore`、`minPairFirst`、`minPairSecond`、正常组与失败列表与 `full` 基线完全一致；相似组内无缺失或被跳过记录；连通分量补比后长连拍与多场景的相似组员和正常组一致 |
| A3 | 候选规模 | 阶段 2 `hybrid` 在 136 张基线上包含连通分量补比与审计抽样后的最终精比较集合比例 ≤ 10%（≤ 918 对），当前实测 724 对（7.89%）；阶段 1 `timeLayout` ≤ 20%；候选/补比/边界/审计/跳过计数与诊断一致 |
| A4 | 性能 | 阶段 1 核对候选/行数/影子召回并记录耗时；阶段 2 达到第 7.2 节 Metal 与 CPU 核心耗时、首批时间、行数门槛；同一 M4、Release、三轮交替取中位数；Metal 运行 GPU 回退行数为 0，CPU 后端全程使用 CPU 路径；408 张同日达到阶段 2 门槛 |
| A5 | 确定性 | Metal 与 CPU 各连续三次运行，候选集合、所有照片对记录、分组、分数和指纹一致；线程数与完成顺序扰动下结果一致；时间与诊断计数不参与一致性比较 |
| A6 | 回退与故障 | 索引/词典缺失或损坏、候选/边界/审计超限、审计命中、照片数较少的日期、弱纹理/低可靠豁免超预算均进入 `full` 并记录原因；Metal 运行发生 GPU 命令/设备失败后 CPU 重做未确认对，结果与 CPU 路径一致；CPU 全量模式与 CPU 原子逐对结果一致；取消在各阶段只产生一次终态且不发布部分结果 |
| A7 | 进度与界面 | 旧 6 个字段仍单调且不越界，`pairsTotal` 保持 9,180；新候选/跳过/边界字段单调；分析页显示真实阶段；首个进度事件仍满足现有检查条件 |
| A8 | 兼容与边界 | 旧 v1 快照、选片历史、撤回和移入废纸篓投影可读可用；v2 校验拒绝组内跳过、错误最低分、错误指纹和越界计数；真实图库 272 个源文件前后 SHA-256 与修改时间一致；原图显示检查通过；无网络访问、无测试框架 |
| A9 | 多场景与长连拍 | 派生多场景 128 张主路线及补比后 124/124、123/123、39 组一致；长连拍 48 张连通分量补比后 168/168、16 组一致；真实单日与多场景 CPU/Metal 已比较对逐字段一致且 Metal 无回退；候选比例受 `maxCandidateRatio` 约束，超限整日 `full` |

### 8.3 验收记录要求

每轮记录：构建来源与哈希、配置标识和 `retrievalConfig`、模式、四个指纹、图库路径与文件身份校验结果、基线/候选原始结果 JSON 与差异清单、候选各通道计数、跳过对审计结果、分段耗时、Metal 命令/批次数/回退行数、CPU 重算占比、内存估算与实测峰值、进度序列、取消/故障注入位置、旧快照兼容结果、未执行项与原因。没有完整记录或存在未解释差异的项目不进入默认启用。

## 9. 分阶段实施清单

| 阶段 | 主要工作 | 涉及文件/函数 | 默认模式与出口 |
| --- | --- | --- | --- |
| 阶段 0：基线与诊断固化 | 增加分段耗时与候选/比较诊断字段；冻结 136 张基线结果与文件校验；确认现有 Metal/CPU 结果一致 | `similarityAnalyzer.cpp`、`pairScheduler.cpp`、`similarityBridge.mm`、`analysisView.swift`、检查程序 | 默认 `full`；基线可重复，诊断字段不改变结果 |
| 阶段 1：候选契约与影子标定 | 引入 v2 稀疏记录、`pairSummary` 扩展、版本/指纹、`retrievalConfig`、进度字段；实现候选规划骨架、时间/全局/感知哈希通道与影子统计；实现边界/审计回退与 `full` 切换 | 新增 `candidatePlanner.*`、`retrievalSignature.*`；修改 `analysisConfig.*`、`pairRecord.h`、`dayResult.h`、`similarityAnalyzer.*`、`completeLinkage.cpp`、`groupAssembler.cpp`、桥接与 Swift 校验/进度/模型 | 默认 `full`，检查构建运行 `timeLayout` 影子；输出 136 张候选规模、召回与边界统计；校验 v1 旧快照仍可读 |
| 阶段 2：混合检索与默认候选路由 | 实现固定词典 VLAD 索引（必要时对比 BoW）、精确/分桶检索、边界扩展、连通分量补比和审计；实装 `timeLayout`/`hybrid` 候选精比较与稀疏写入；修复 `parallelFor` 并接入流式窗口与可配置线程；更新 `estimatePeak` | `retrievalIndex.*`、`featureExtractor.cpp`、`pairScheduler.cpp`、`parallelFor.h`、`similarityBridge.mm`、`similarityGroupingProvider.swift`、`groupingValidator.swift`、检查场景 | 通过 A1 至 A9（含性能阶段 2 门槛）后默认切换 `hybrid`；未通过则保持 `full` 或 `timeLayout` |
| 阶段 3：执行与规模优化 | Metal 多对批量/流水线，GPU 匹配与 CPU 复核重叠；按分段计时优化特征阶段（线程配置、窗口、可选 Metal 预处理）；验证 408/1,000 张预算与稀疏存储；更新压力检查 | `metalNeighborMatcher.mm`、`pairScheduler.cpp`、`pairEvaluator.cpp`、`similarityBridge.mm`（预算与批量缓冲）、检查程序 | 默认 `hybrid`；达到第 7.2 节目标；1,000 张同日达到预算与完成目标 |
| 阶段 4：多场景标定与放大部署 | 在独立多场景真实图库和 408/1,000 张压力集锁定词典、阈值与 HNSW/IVF-PQ 参数；验证 ANN `recall@K`、确定性、内存峰值与回退比例 | `retrievalIndex.*`、`candidatePlanner.*`、`featureExtractor.cpp`、检查程序 | 默认 `hybrid`；未通过则保持 `timeLayout` 或 `full` |

建议实施顺序：阶段 0 与阶段 1 的契约/影子标定先行，确保不改默认结果即可得到真实召回和候选分布；阶段 2 先以 `timeLayout` 验证端到端候选路由和回退链，再加入 VLAD 并设默认；阶段 3 的线程与 Metal 批量在候选路由收益稳定后独立验证，避免同时改变候选策略和执行后端导致差异无法归因。

当前实现进度：稀疏记录与 `pairSlots`、候选规划、VLAD 签名、时间/连通分量补比/审计、索引接入（精确 ≤1,024 张、HNSW 超过阈值）、进度字段、桥接校验与线程/首窗优化已落地并默认 `hybrid`；136 张实测 Metal 8.14 秒、CPU 10.92 秒、首批 0.675 秒，分组与候选计数保持基线一致。构图通道经评估仍保持默认关闭；408/1,000 张压力测试按用户要求取消；真实废纸篓移动与第二套真实相机图库待授权或数据，记录见[清单执行记录](../../report/261224_todoExecution.md)。

## 10. 风险与待确认项

1. **阈值与词典的通用性。** 当前量化回算覆盖真实单日连拍库、128 张派生多场景与 48 张长连拍；派生数据来自示例图和合成图，真实多日相机图库仍缺失。默认启用前必须在多场景、不同光线、不同拍摄节奏、含 RAW/JPG 混合的真实图库上完成影子标定；阈值与词典未稳定的日期保持 `full` 或仅对已标定模式启用。
2. **VLAD 词典与离线资产。** 需要确定离线训练数据来源、聚类参数、词典/PCA 文件格式、哈希和许可；词典与 RootSIFT 特征版本绑定，特征版本升级时必须重新生成并全量验收。阶段 2 若 VLAD 候选规模或召回不达标，应比较 BoW，仍不达标则保持 `timeLayout` 或 `full`。
3. **低可靠与弱纹理照片。** 暗部、低对比度、偏色或弱纹理照片的构图相似度可能低于经验阈值；多场景已验证构图阈值会漏 4 至 8 条低对比度/弱纹理 `similar`。豁免规则会增加候选数，极端情况下触发整日回退。标准关键点少于 64 时使用弱纹理描述子，零描述子照片记录状态并走豁免或回退；继续用合成曝光/白平衡偏移与真实弱纹理样本核对豁免预算。
4. **时间信息可信度。** 多场景发现无 EXIF 的 `fileModified` 时间与无偏移 EXIF 混合时存在约 8 小时偏移，时间通道漏掉 peak 组 3 条组内边，VLAD 互近邻覆盖该组。生产时间通道需统一时区口径，或对 `fileModified` 回退照片扩大窗口并依赖索引通道；同一秒多张与跨时段重复继续纳入边界样本验收。
5. **稀疏契约与旧调用方。** `rescore`、离线工具、旧检查程序和 Swift 模型可能依赖密集 `dayResult.pairs` 或精确对数。v2 分支、适配和旧快照测试必须覆盖，任何依赖全量记录的下游调用都要显式选择版本化契约。
6. **Metal 批量与内存估算。** 批量提交和流水线可能增加在途缓冲、命令失败影响范围与取消等待时间。需验证批量结果与单对逐字段一致、单批失败后的 CPU 重做不重复计数、取消不泄漏额度，并同步更新 `estimatePeak` 与 `metalPairBytes`。
7. **1,000 张同日的实际预算。** 稀疏记录解除照片对矩阵估算限制后，特征缓存、解码和 Metal 批量缓冲仍可能接近 1,536 MiB；必须以实测峰值和 `estimatePeak` 为准，达不到时继续拒绝并给出原因，不以放宽预算绕过。
8. **近似索引的召回与资源风险。** HNSW 在真实单日两份独立词典向量 `recall@10=1.0000`，1,000 张合成集可达 0.9991，5,000 张合成集 0.9782 至 0.9853 且仅单次观测；精确扫描在 136 与 1,000 张单次批处理成本更低。IVF 在 136 张小数据集 nlist=8/nprobe=2 为 700 对，多场景 nprobe=1 或 nlist=16/nprobe=2 出现漏检拆分。参数不达标时回退精确扫描或 `full`。
9. **性能目标与 Amdahl 限制。** 若阶段 2 实测特征阶段仍占主导，15 秒硬门槛可通过候选路由与流式重叠评估，10 秒目标可能需要阶段 3 的特征阶段优化；阶段 3 若引入延迟 SIFT 或 Metal 预处理，涉及 `photoSummary` 语义和主画布无关的版本升级，需要另行评审。
10. **长连拍与连通分量补比范围。** 48 张长连拍中固定 top-10 初次漏 42 条组内边并拆分 18 张组，补比后恢复 16 组一致；补比覆盖已确认相似边连通分量内的缺失对，独立分量之间未确认的相似边由边界扩展、审计抽样与影子验收覆盖，补比超出预算时整日回退 `full`。
11. **int8 量化分辨率。** 固定尺度 127 对归一化 VLAD 只产生 -4 至 4 有效值，5,000 合成集与 f32 精确 top-10 重合率降至 64.46%；生产启用前需按向量最大值缩放并保存尺度，未标定前保持 f32，索引与量化参数变更须更新 `retrievalFingerprint`。
