<!--
version: 1.0
author: wilbur
decription: 多场景、多日期与合成边界测试库上的相似度候选检索基线准确率复核
-->

# 相似度候选检索多场景基线准确率复核

关联方案：[相似度流程候选检索与分阶段比较优化方案](../plan/20261223_photoSelection/similarityOptimization.md)。本文在独立构造的多场景测试图库上，用当前 `similarityCore` 离线评估工具执行完整全量两两比较，得到基线照片对与分组，再评估时间、构图、非学习 RootSIFT VLAD、int8 量化、IVF 近似检索与 pHash/dHash 通道，核对候选覆盖率、`similar` 召回、组内边召回和完全链接分组一致性。

## 1. 结论摘要

| 项目 | 结果 |
| --- | --- |
| 测试图库 | 128 张、4 个日期、4 × 32 张/日，基线照片对 1,984 对 |
| 基线判定 | `similar` 124、`different` 4、`uncertain` 1,856、`unavailable` 0 |
| 基线分组 | 相似组 39 个、组内边 123 条、跨组 `similar` 1 对、相似成员 110 张、正常成员 18 张 |
| 主路线 | VLAD K=64 互近邻 top-10 ∪ 时间 ±6 邻域且窗口 ≤60 秒：候选 374 对（18.85%），`similar` 124/124，组内边 123/123，39 组与基线完全一致 |
| int8 量化 | 主路线 int8 签名：候选 373 对（18.80%），`similar` 124/124，组内边 123/123，39 组完全一致 |
| 时间通道单独 | 候选 121 对（6.10%），`similar` 111/124，组内边 110/123，40 组不一致（缺 6 组、多 7 组） |
| 构图阈值单独 | `color ≥ 0.90 且 gradient ≥ 0.85`：116/124、116/123、38 组不一致；`0.85/0.75`：120/124、119/123、38 组不一致 |
| IVF 近似 | `nlist=8, nprobe=2`（325 对）与 `nlist=16, nprobe=4`（307 对）保持 124/124、123/123、39 组一致；`nprobe=1` 与 `nlist=16, nprobe=2` 出现组内边漏检与分组拆分 |
| pHash/dHash | 阈值通道 Hamming ≤8 仅覆盖 75/124、74/123、35 组；≤12 覆盖 103/124、102/123、36 组；小规模日期上 top-8 并集覆盖 124/124，覆盖比例受日期照片数影响明显 |
| 错误合并 | 所有策略的额外组均为基线相似组的真子集，未出现跨基线相似组的错误合并 |

结论：多场景与多日期数据上，非学习 RootSIFT VLAD K=64 互近邻 top-10 ∪ 时间 ±6/60 秒的主路线保持基线召回与完全链接分组一致，路线成立。时间通道、构图阈值、感知哈希阈值和过激进的 IVF `nprobe` 参数在低对比度、弱纹理、跨时段重复、密集连拍和超过 60 秒窗口的样本上出现组内边漏检，需要按辅助通道与边界回退方式使用。多场景图库每日期 32 张，主路线候选占比 18.85%，高于单日 136 张基线的 7.58%；差异主要来自固定 top-10 在小规模日期上的覆盖比例放大，需在更大规模的逐日照片集上继续核对候选比例。

## 2. 测试图库与基线

### 2.1 测试图库构成

测试图库位于 `.tmp/selectionInstall261223/multiSceneProbe/library/`，共 128 张 JPG（长边 1,600 像素，除压缩变体外 JPEG 质量 92），由 `pickpickApp/resources/samples/*.webp` 中 18 个场景图像派生，并加入 2 张合成低纹理图。全部生成与评估产物位于 `.tmp/selectionInstall261223/multiSceneProbe/`，未修改任何源码；真实图库 `/Users/wilbur/project/lumix261220` 未参与生成与评估，全程保持只读。

| 日期 | 照片数 | 照片对 | `similar` | 相似组 | 正常成员 | 时间回退 | 主要场景与边界样本 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 2026-11-28 | 32 | 496 | 27 | 9 | 6 | 0 | alley、boat、beach、hiker、forest、skyline、street、sunset、valley 多组变体；boat 与 hiker 后段重复；alley 重度裁切 |
| 2026-12-01 | 32 | 496 | 25 | 12 | 2 | 0 | alpineLake、mountain、peak、night、foam、ridge、surfer、pier、skyline、street、horizon、alley 多组变体 |
| 2026-12-04 | 32 | 496 | 28 | 10 | 4 | 0 | horizon 弱纹理与低对比度组；pier、street 低对比度；synthetic flat 低纹理；其余场景近重复组 |
| 2026-12-07 | 32 | 496 | 44 | 8 | 6 | 2 | 8 张 valley 密集连拍（14:00:00–14:00:36）；peak 同日后段重复；2 张无 EXIF 回退时间照片 |
| **合计** | **128** | **1,984** | **124** | **39** | **18** | **2** | 4 个日期，每日 32 张 |

测试场景为 `alley`、`alpineLake`、`beach`、`boat`、`foam`、`forest`、`hiker`、`horizon`、`mountain`、`night`、`peak`、`pier`、`ridge`、`skyline`、`street`、`sunset`、`surfer`、`valley` 共 18 个；合成低纹理样本为 `flat_a`、`flat_b` 两张 1,600×1,000 平滑灰度梯度图。变体定义记录在 `.tmp/selectionInstall261223/multiSceneProbe/tools/generateLibrary.py`：

| 变体 | 构造方式 | 代表性用途 |
| --- | --- | --- |
| `base` | 将示例图长边缩放到 1,600 像素 | 场景基准 |
| `crop` / `crop_mild` / `heavy_crop` | 中心裁切后缩放回原尺寸，保留比例 0.88 / 0.92 / 0.70（缩放约 1.136 / 1.087 / 1.43） | 应对裁切与几何边界；`heavy_crop` 超出 `maxScale=1.25` |
| `rotate` | 仿射变换，旋转 3.5°、缩放 1.06，无黑边 | 小角度旋转与构图偏移 |
| `bright_high` / `bright_low` / `dim` | 全通道亮度增益 1.13 / 0.87 / 0.74 | 曝光变化 |
| `wb_warm` / `wb_warm_mild` / `wb_cool` / `wb_cool_mild` | 色温通道增益，暖偏移 (1.07, 1.00, 0.90) 与 (1.05, 1.00, 0.93)，冷偏移 (0.91, 1.00, 1.09) 与 (0.95, 1.00, 1.07) | 白平衡偏移 |
| `compress` | 以 JPEG 质量 55 重新编码 | 压缩伪影与近似重复 |
| `soft` | 高斯模糊半径 0.8 像素 | 轻微虚焦 |
| `lowcontrast_50` / `lowcontrast_50_bright` | 以 127.5 为中心对比度系数 0.50，后者再乘以 1.10 | 低对比度与弱纹理触发 |
| `flat_a` / `flat_b` | 合成水平梯度 70–120 与 85–135，附加 0–8 纵向偏置 | 零关键点边界样本 |

拍摄时间写入 JPEG EXIF `DateTimeOriginal`；`D1207_16_peak_crop` 与 `D1207_17_ridge_base` 不写入 EXIF，改用文件修改时间回退。图库清单、每张照片的来源样本、变体、时间与源文件 SHA-256 保存在 `library/manifest.json`。

### 2.2 全量基线结果

使用当前核心离线工具对 128 张照片按日期执行完整 `n(n-1)/2` 两两比较，输出 `baseline/pairs.csv`、`baseline/photos.csv` 与 `baseline/groups.json`。运行耗时约 13.3 秒（8 线程，离线 CPU 路径）。

| 指标 | 数值 |
| --- | ---: |
| 照片数 / 日期数 / 照片对数 | 128 / 4 / 1,984 |
| `similar` / `different` / `uncertain` / `unavailable` | 124 / 4 / 1,856 / 0 |
| 判定原因 `fusedScore` / `insufficientMatches` / `transformOutOfRange` | 124 / 1,856 / 4 |
| 相似组数 / 组内边 / 跨组 `similar` 对 | 39 / 123 / 1 |
| 相似成员 / 正常成员 | 110 / 18 |
| 相似组规模分布 | 2 张 × 17 组、3 张 × 16 组、4 张 × 5 组、8 张 × 1 组 |
| 弱纹理回退对（`weakTextureUsed=1`） | 7 对，全部涉及 `D1204_05_horizon_lowcontrast_50` |
| 时间回退照片 | 2 张（`D1207_16_peak_crop`、`D1207_17_ridge_base`） |
| 基线完全链接复算 | 与 `groups.json` 的 39 组完全一致 |

基线边界特征：

- 4 对 `different` 均来自 `D1128_32_alley_heavy_crop` 与 alley 组 4 张照片，原因 `transformOutOfRange`（裁切后缩放约 1.43，超过 `geometry.maxScale=1.25`），综合分 0.974–0.998。该组样本用于检验高布局相似但几何越界的边界情况。
- 唯一跨组 `similar` 对为 `D1204_03_horizon_rotate` 与 `D1204_04_horizon_compress`（score 0.913，color 0.995，gradient 0.818）。`horizon_compress` 与 `horizon_base`、`horizon_bright_high` 为 `uncertain`，完全链接结果为 `horizon_compress` 保持正常成员；该对用于检验漏掉跨组 `similar` 时分组不受影响但逐对召回下降的情况。
- `D1204_05_horizon_lowcontrast_50` 的局部关键点仅 3 个，弱纹理重提取得到 101 个描述子；其与 `horizon_base`、`horizon_bright_high`、`horizon_rotate` 的基线判定为 `similar`，对应 `colorSimilarity` 0.648–0.793、`gradientSimilarity` 0.627–0.659。
- 两张合成 flat 照片关键点与弱纹理描述子均为 0；两者基线为 `uncertain`（`insufficientMatches`，score 0.940，color 0.948，gradient 0）。

### 2.3 独立词典训练与测试签名

VLAD 词典使用示例图中未出现在测试图库的 6 个场景训练，与测试场景完全不重叠；训练库图像转换到相同长边 1,600 像素，保存于 `codebook/trainLib/`，逐文件来源与源 SHA-256 记录在 `codebook/trainManifest.json`。

| 训练场景 | 来源 | 源 SHA-256 前缀 |
| --- | --- | --- |
| birds | `pickpickApp/resources/samples/birds.webp` | `a10ccbc9629e1807` |
| dusk | `pickpickApp/resources/samples/dusk.webp` | `fc8074380a11950d` |
| lantern | `pickpickApp/resources/samples/lantern.webp` | `2adb17b31d3a0131` |
| neon | `pickpickApp/resources/samples/neon.webp` | `d483ade5949a9a2c` |
| station | `pickpickApp/resources/samples/station.webp` | `9a0e4954b9be637b` |
| tower | `pickpickApp/resources/samples/tower.webp` | `f887271a4f2b5d92` |

训练配置与结果：RootSIFT 描述子 7,164 行；k-means++ 初始化，K=64，固定随机种子 11，最多 25 轮，实际 25 轮；聚类惯性 1,380.7959；最小/最大簇占用 50/212；词典文件 `codebook/vladCodebookK64.npy`，SHA-256 `9b3f04961728132e16be37c0a92431061fe9637a1fc000b69b9a9ed9120c55b1`。VLAD 签名维度 8,192，计算方式为每簇残差求和、簇内 L2 归一化、符号平方根、全向量 L2 归一化。测试图库描述子合计标准 143,080 行、弱纹理 101 行；仅 `D1204_05_horizon_lowcontrast_50` 因标准关键点少于 64 且弱纹理描述子更多而选用弱纹理 101 行；两张 flat 照片使用零向量签名。签名最大绝对值为 0.0476。int8 量化采用 `clip(round(sig × 127), -127, 127)` 后重新 L2 归一化。

### 2.4 构建与运行命令

离线探针从仓库现有 `similarityEval` 源码与 `multiSceneProbe/tools/dumpFeaturesProbe.mm` 编译，链接 `.tmp/selectionInstall261223/native/Release/core/libsimilarityCore.a` 与仓库内 OpenCV 静态库，输出全部位于 `.tmp/selectionInstall261223/multiSceneProbe/`，未修改仓库源码。

```bash
cd /Users/wilbur/project/pickpick
.tmp/selectionInstall261223/multiSceneProbe/tools/buildProbes.sh
.tmp/selectionInstall261223/multiSceneProbe/tools/runAll.sh
```

`runAll.sh` 顺序执行：

```bash
python3 .tmp/selectionInstall261223/multiSceneProbe/tools/generateLibrary.py
.tmp/selectionInstall261223/multiSceneProbe/bin/similarityEval \
  .tmp/selectionInstall261223/multiSceneProbe/library \
  --out .tmp/selectionInstall261223/multiSceneProbe/baseline --threads 8
.tmp/selectionInstall261223/multiSceneProbe/bin/dumpFeaturesProbe \
  .tmp/selectionInstall261223/multiSceneProbe/library \
  .tmp/selectionInstall261223/multiSceneProbe/descriptors/testDescriptors.bin
.tmp/selectionInstall261223/multiSceneProbe/bin/dumpFeaturesProbe \
  .tmp/selectionInstall261223/multiSceneProbe/codebook/trainLib \
  .tmp/selectionInstall261223/multiSceneProbe/codebook/trainDescriptors.bin
python3 .tmp/selectionInstall261223/multiSceneProbe/tools/evaluateCandidates.py
python3 .tmp/selectionInstall261223/multiSceneProbe/tools/criticalPairs.py
```

完整 `runAll.sh` 耗时约 27.2 秒。重复运行核对使用以下命令，第二次输出到 `results/baselineRerun/` 时 `pairs.csv`、`photos.csv`、`groups.json` 与 `baseline/` 逐字节一致；

```bash
.tmp/selectionInstall261223/multiSceneProbe/bin/similarityEval \
  .tmp/selectionInstall261223/multiSceneProbe/library \
  --out .tmp/selectionInstall261223/multiSceneProbe/results/baselineRerun --threads 8 --quiet
```

重复运行 `evaluateCandidates.py` 后 `candidateSummary.json`、`candidatePairs.json` 与词典文件 SHA-256 一致。基线结果与词典文件哈希记录在 `results/hashes_final.txt`。

## 3. 候选策略评估

评估输入为基线 1,984 对记录作为真值。所有通道按日期内部生成候选，候选集合均属于基线照片对；完全链接聚类按 `verdict == similar` 且照片对属于候选集合作为可合并边，分数取基线 `score`，选边顺序、并列规则与合并后取最小分规则与核心实现一致。基线全量候选的自检结果与 39 个基线组完全一致。

### 3.1 精确候选与辅助通道结果

| 策略 | 候选对数 | 占 1,984 | `similar` 124 | 组内边 123 | 分组数 | 分组一致 | 主要失败或说明 |
| --- | ---: | ---: | ---: | ---: | ---: | :---: | --- |
| 全量两两基线 | 1,984 | 100% | 124/124 | 123/123 | 39 | 是 | 基线 |
| 时间 ±6 邻域且窗口 ≤60 秒 | 121 | 6.10% | 111/124 | 110/123 | 40 | 否 | 漏 6 组、拆出 7 组 |
| 时间 ±4 邻域且窗口 ≤60 秒（对照） | 116 | 5.85% | 106/124 | 105/123 | 40 | 否 | 漏 6 组、拆出 7 组 |
| 时间 ±8 邻域且窗口 ≤60 秒（对照） | 122 | 6.15% | 112/124 | 111/123 | 39 | 否 | 漏 5 组、拆出 5 组 |
| 构图阈值 `color ≥ 0.90 且 gradient ≥ 0.85` | 122 | 6.15% | 116/124 | 116/123 | 38 | 否 | 漏 3 组、拆出 2 组 |
| 构图阈值 `color ≥ 0.85 且 gradient ≥ 0.75` | 128 | 6.45% | 120/124 | 119/123 | 38 | 否 | 漏 2 组、拆出 1 组 |
| 构图 top-8（对称并集） | 717 | 36.14% | 124/124 | 123/123 | 39 | 是 | 32 张/日下覆盖比例偏高 |
| 构图 top-12（对称并集） | 1,018 | 51.31% | 124/124 | 123/123 | 39 | 是 | 32 张/日下覆盖比例偏高 |
| VLAD K=64 直接 top-10 | 912 | 45.97% | 124/124 | 123/123 | 39 | 是 | 候选比例受小日程放大 |
| VLAD K=64 互近邻 top-10 | 368 | 18.55% | 124/124 | 123/123 | 39 | 是 | 相对直接 top-10 减少 544 对 |
| VLAD K=64 直接 top-8（对照） | 742 | 37.40% | 124/124 | 123/123 | 39 | 是 | — |
| **VLAD K=64 互近邻 top-10 ∪ 时间 ±6/60 秒（主路线）** | **374** | **18.85%** | **124/124** | **123/123** | **39** | **是** | 时间通道新增 6 对 |
| 主路线 int8 量化签名 | 373 | 18.80% | 124/124 | 123/123 | 39 | 是 | 相对主路线移除 9 对、新增 8 对，召回不变 |
| int8 直接 top-10（对照） | 913 | 46.02% | 124/124 | 123/123 | 39 | 是 | — |
| int8 互近邻 top-10（对照） | 367 | 18.50% | 124/124 | 123/123 | 39 | 是 | — |
| pHash+dHash top-8 | 655 | 33.01% | 124/124 | 123/123 | 39 | 是 | 32 张/日下 top-8 覆盖比例偏高 |
| pHash+dHash top-12 | 950 | 47.88% | 124/124 | 123/123 | 39 | 是 | — |
| pHash+dHash top-16（对照） | 1,244 | 62.70% | 124/124 | 123/123 | 39 | 是 | — |
| pHash 与 dHash Hamming ≤8 | 78 | 3.93% | 75/124 | 74/123 | 35 | 否 | 漏 19 组、拆出 15 组 |
| pHash 与 dHash Hamming ≤12 | 106 | 5.34% | 103/124 | 102/123 | 36 | 否 | 漏 10 组、拆出 7 组 |
| 主路线 ∪ pHash+dHash top-8 | 843 | 42.49% | 124/124 | 123/123 | 39 | 是 | 相对主路线增加 469 对候选，无召回增益 |

### 3.2 主路线与 int8 结果

主路线候选 374 对，其中 VLAD 互近邻 top-10 为 368 对，时间 ±6/60 为 121 对，两者交集 115 对，时间通道新增 6 对。按日期的主路线候选数为 95 / 100 / 95 / 84 对（分别占当日 496 对的 19.15% / 20.16% / 19.15% / 16.94%）。主路线覆盖全部 124 条 `similar`（含跨组 `similar` 对 `D1204_03_horizon_rotate`–`D1204_04_horizon_compress`）和全部 123 条组内边，完全链接输出 39 组与基线一致，无缺失组与额外组。

int8 量化签名的主路线候选 373 对，覆盖 124/124 `similar`、123/123 组内边与 39 组一致。与精确主路线比较，量化后候选集合减少 9 对（如 `D1201_16_ridge_base`–`D1201_19_surfer_wb_cool`、`D1201_04_alpineLake_compress`–`D1201_05_mountain_base`）并新增 8 对（如 `D1201_01_alpineLake_base`–`D1201_05_mountain_base`、`D1128_16_skyline_crop`–`D1128_32_alley_heavy_crop`），候选集合总对数仅减少 1，召回与分组结果保持不变，量化边界候选变化未影响覆盖率。

### 3.3 IVF 近似检索（日构建粗量化、精确重排）

每日在当日 32 个 VLAD 签名上按固定种子 17 训练 `nlist` 个粗中心，按 `nprobe` 取最近粗列表后对桶内照片做精确余弦重排取 top-10，再执行互近邻并与时间 ±6/60 取并集。下表为互近邻主路线结果；非互近邻 direct 变体结果也保存在 `results/candidateSummary.json`。

| nlist | nprobe | 候选对数 | 占 1,984 | `similar` 124 | 组内边 123 | 分组数 | 分组一致 | 失败样本摘要 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: | --- |
| 8 | 1 | 321 | 16.18% | 122/124 | 121/123 | 38 | 否 | 漏 2 组、拆出 1 组；漏 `boat_rotate`–`boat_bright_high`、`hiker_base`–`hiker_crop` |
| 8 | 2 | 325 | 16.38% | 124/124 | 123/123 | 39 | 是 | — |
| 8 | 4 | 367 | 18.50% | 124/124 | 123/123 | 39 | 是 | — |
| 16 | 1 | 151 | 7.61% | 116/124 | 115/123 | 42 | 否 | 漏 5 组、拆出 8 组；漏 `alpineLake`、`horizon`、`valley`、`peak`、`boat` 组内边 |
| 16 | 2 | 181 | 9.12% | 122/124 | 121/123 | 40 | 否 | 漏 `D1201_02_alpineLake_rotate`–`D1201_04_alpineLake_compress`、`D1204_01_horizon_base`–`D1204_05_horizon_lowcontrast_50`；漏 2 组、拆出 3 组 |
| 16 | 4 | 307 | 15.47% | 124/124 | 123/123 | 39 | 是 | — |

非互近邻 direct 变体：`nlist=8, nprobe=1` 为 329 对、122/124、38 组不一致；`nlist=8, nprobe=2` 为 837 对、分组一致；`nlist=8, nprobe=4` 为 919 对、分组一致；`nlist=16, nprobe=1` 为 151 对、116/124、42 组不一致；`nlist=16, nprobe=2` 为 449 对、123/124、40 组不一致；`nlist=16, nprobe=4` 为 905 对、分组一致。32 张/日规模下推荐 `nlist=8, nprobe=2` 或 `nlist=16, nprobe=4`；`nprobe=1` 与 `nlist=16, nprobe=2` 的粗列表覆盖不足，会导致组内边漏检。

### 3.4 与单日 136 张基线的差异

单日基线数据来自 [优化方案 2.2 节](../plan/20261223_photoSelection/similarityOptimization.md#22-单日基线准确率回放2026-12-23)，两者使用相同的 `similar` 判定与完全链接口径：

| 指标 | 单日 136 张基线 | 多场景 128 张复核 | 差异说明 |
| --- | ---: | ---: | --- |
| 照片 / 日期 / 基线对数 | 136 / 1 / 9,180 | 128 / 4 / 1,984 | 复核集每日期 32 张，基线密度更高 |
| 基线 `similar` / 组 / 组内边 | 98 / 27 / 63 | 124 / 39 / 123 | 复核集含跨组 `similar` 1 对 |
| 主路线候选 / 比例 | 696 / 7.58% | 374 / 18.85% | 固定 top-10 在 32 张日上的候选占比较高 |
| 主路线 `similar` / 组内边 / 分组 | 98/98、63/63、27 组一致 | 124/124、123/123、39 组一致 | 两条数据均完整覆盖 |
| 时间 ±6/60 | 570 / 6.21%、93/98、63/63、27 组一致 | 121 / 6.10%、111/124、110/123、40 组不一致 | 单日相似组均落在连续连拍窗口内；复核集含跨时段、超 60 秒窗口与超过 ±6 邻域的组内边 |
| 构图阈值 `0.90/0.85` | 719 / 7.83%、98/98、63/63、27 组一致 | 122 / 6.15%、116/124、116/123、38 组不一致 | 复核集低对比度与弱纹理照片对的 color/gradient 低于阈值 |
| 构图阈值 `0.85/0.75` | 1,379 / 15.0%、98/98、63/63（方案 2.1 回算） | 128 / 6.45%、120/124、119/123、38 组不一致 | 复核集漏 4 条 `similar`，horizon 与 street 组仍拆分 |
| VLAD K=64 直接 top-10 | 930 / 10.13%、98/98、63/63、27 组一致 | 912 / 45.97%、124/124、123/123、39 组一致 | 32 张日上 top-10 覆盖 10/31 个候选，比例高于 136 张日的 10/135 |
| VLAD K=64 互近邻 top-10 ∪ 时间 ±6/60 | 696 / 7.58%、98/98、63/63、27 组一致 | 374 / 18.85%、124/124、123/123、39 组一致 | 复核集主路线召回与分组一致，比例差异由日期规模导致 |
| int8 主路线 | 695 / 7.57%、98/98、63/63、27 组一致 | 373 / 18.80%、124/124、123/123、39 组一致 | 量化均保持召回与分组一致 |
| pHash/dHash top-8 | 708 / 7.71%、84/98、60/63、分组不一致 | 655 / 33.01%、124/124、123/123、39 组一致 | 单日 136 张上 top-8 较稀疏；复核集 32 张日的 top-8 覆盖比例达 33%，不足以说明哈希通道稳定 |
| IVF `nlist=8, nprobe=2` | 700 / 7.63%、98/98、63/63、27 组一致 | 325 / 16.38%、124/124、123/123、39 组一致 | 两套数据均完整 |
| IVF `nlist=8, nprobe=1` | 752 / 8.19%、98/98、63/63、27 组一致 | 321 / 16.18%、122/124、121/123、38 组不一致 | 复核集粗列表过窄，跨时段 photos 落入不同粗簇 |

候选比例的规模效应需要单独说明：方案第 8.2 节 A3 门槛“`hybrid` 在 136 张基线上候选比例 ≤ 10%（≤ 918 对）”在单日 136 张数据上由 696 对满足。复核集每日 32 张，每张照片 top-10 占同日其他照片的 10/(32−1)≈32%；双向对称并集后直接 top-10 候选比例达到 45.97%，互近邻后为 18.55%，主路线为 18.85%。因此当日比例高于 10% 属于日期规模效应，不能据此直接判定 136 张生产场景回归。生产启用前仍需在多日期、每日期 ≥136 张的真实图库上复核绝对候选比例，并保留 `minPhotosForCandidates=24` 与候选超限回退。

## 4. 失败样本与漏检清单

所有策略的候选边均为基线 `similar` 边的子集，完全链接失败均表现为组内边缺失导致基线组被拆分；所有额外组均为对应基线组的真子集，未出现跨基线相似组的错误合并。以下按策略列出漏检照片对与分组差异，完整数据保存在 `results/candidateSummary.json` 的 `strategies[].missedSimilarPairs`、`missedGroupEdges`、`missingGroups`、`extraGroups` 字段。

### 4.1 时间 ±6 邻域且窗口 ≤60 秒

漏检 13 条 `similar`（全部为组内边）：

| 场景组 | 漏检照片对 | 原因 |
| --- | --- | --- |
| boat（Day1） | `D1128_05_boat_base`–`D1128_28_boat_bright_high`、`D1128_06_boat_rotate`–`D1128_28_boat_bright_high`、`D1128_07_boat_wb_warm`–`D1128_28_boat_bright_high` | 后段重复与突发间隔 1,995–2,040 秒，位置间隔 21–23 |
| hiker（Day1） | `D1128_11_hiker_base`–`D1128_27_hiker_crop` | 间隔 1,440 秒，位置间隔 16 |
| alpineLake（Day2） | `D1201_01_alpineLake_base`–`D1201_04_alpineLake_compress`、`D1201_02_alpineLake_rotate`–`D1201_04_alpineLake_compress` | 时间差 90 秒与 70 秒，超出 60 秒窗口 |
| horizon（Day3） | `D1204_01_horizon_base`–`D1204_05_horizon_lowcontrast_50`、`D1204_02_horizon_bright_high`–`D1204_05_horizon_lowcontrast_50`、`D1204_03_horizon_rotate`–`D1204_05_horizon_lowcontrast_50` | 时间差 100 / 82 / 64 秒，超出 60 秒窗口 |
| peak（Day4） | `D1207_09_peak_base`–`D1207_16_peak_crop`、`D1207_10_peak_crop`–`D1207_16_peak_crop`、`D1207_11_peak_bright_high`–`D1207_16_peak_crop` | 无 EXIF 的 `D1207_16` 使用文件修改时间回退，核心时间次序将其排至当日开头，时间差约 28,440 秒 |
| valley（Day4） | `D1207_01_valley_base`–`D1207_08_valley_bright_low` | 8 张密集连拍内时间差仅 36 秒，位置间隔 7，超出 ±6 邻域 |

分组差异（6 个基线组缺失，7 个额外拆分）：

- boat 4 张组拆为 `[D1128_05_boat_base, D1128_06_boat_rotate, D1128_07_boat_wb_warm]` 与正常成员 `D1128_28_boat_bright_high`。
- hiker 2 张组拆为两张正常成员。
- alpineLake 4 张组拆为 `[D1201_01_alpineLake_base, D1201_02_alpineLake_rotate]` 与 `[D1201_03_alpineLake_bright_high, D1201_04_alpineLake_compress]`。
- horizon 4 张组拆为 `[D1204_01_horizon_base, D1204_02_horizon_bright_high, D1204_03_horizon_rotate]` 与正常成员 `D1204_05_horizon_lowcontrast_50`。
- valley 8 张组拆为 `[D1207_01_valley_base, D1207_02_valley_crop_mild, D1207_03_valley_bright_high, D1207_04_valley_compress, D1207_06_valley_wb_cool_mild, D1207_07_valley_rotate]` 与 `[D1207_05_valley_wb_warm_mild, D1207_08_valley_bright_low]`。
- peak 4 张组拆为 `[D1207_09_peak_base, D1207_10_peak_crop, D1207_11_peak_bright_high]` 与正常成员 `D1207_16_peak_crop`。

### 4.2 构图阈值

`color ≥ 0.90 且 gradient ≥ 0.85` 漏检 8 条 `similar`（7 条组内边 + 1 条跨组边）：

- `D1204_01_horizon_base`–`D1204_03_horizon_rotate`（color 0.996，gradient 0.818）
- `D1204_01_horizon_base`–`D1204_05_horizon_lowcontrast_50`（0.788，0.659）
- `D1204_02_horizon_bright_high`–`D1204_03_horizon_rotate`（0.956，0.818）
- `D1204_02_horizon_bright_high`–`D1204_05_horizon_lowcontrast_50`（0.648，0.659）
- `D1204_03_horizon_rotate`–`D1204_05_horizon_lowcontrast_50`（0.793，0.627）
- `D1204_03_horizon_rotate`–`D1204_04_horizon_compress`（0.995，0.818，跨组 `similar`）
- `D1204_06_pier_base`–`D1204_07_pier_lowcontrast_50`（0.896，0.998）
- `D1204_09_street_base`–`D1204_10_street_lowcontrast_50`（0.796，1.000）

分组差异：horizon 4 张组拆为 `[D1204_01_horizon_base, D1204_02_horizon_bright_high]` 与正常成员 `D1204_03_horizon_rotate`、`D1204_05_horizon_lowcontrast_50`；pier 3 张组拆为 `[D1204_07_pier_lowcontrast_50, D1204_08_pier_lowcontrast_50_bright]` 与正常成员 `D1204_06_pier_base`；street 2 张组拆为两个正常成员。

`color ≥ 0.85 且 gradient ≥ 0.75` 漏检 4 条组内边：

- `D1204_01_horizon_base`–`D1204_05_horizon_lowcontrast_50`
- `D1204_02_horizon_bright_high`–`D1204_05_horizon_lowcontrast_50`
- `D1204_03_horizon_rotate`–`D1204_05_horizon_lowcontrast_50`
- `D1204_09_street_base`–`D1204_10_street_lowcontrast_50`

分组差异：horizon 组拆为 `[D1204_01_horizon_base, D1204_02_horizon_bright_high, D1204_03_horizon_rotate]` 与正常成员 `D1204_05_horizon_lowcontrast_50`；street 组拆为两个正常成员。

### 4.3 pHash/dHash 阈值通道

- Hamming ≤8：候选 78 对，漏检 49 条 `similar`，覆盖 75/124、74/123、35 组，缺失 19 个基线组、产生 15 个额外拆分。典型漏检包括 `alley_base`–`alley_crop`、`skyline_base`–`skyline_crop`、`valley_base`–`valley_crop`、`peak_base`–`peak_crop`、`hiker_base`–`hiker_crop` 等裁切、旋转与跨时段照片对。
- Hamming ≤12：候选 106 对，漏检 21 条 `similar`，覆盖 103/124、102/123、36 组，缺失 10 个基线组、产生 7 个额外拆分。漏检照片对为：`D1128_01_alley_base`–`D1128_02_alley_crop`、`D1128_02_alley_crop`–`D1128_03_alley_wb_warm`、`D1128_02_alley_crop`–`D1128_04_alley_compress`、`D1128_15_skyline_base`–`D1128_16_skyline_crop`、`D1128_15_skyline_base`–`D1128_17_skyline_rotate`、`D1201_05_mountain_base`–`D1201_06_mountain_crop`、`D1201_06_mountain_crop`–`D1201_07_mountain_bright_low`、`D1201_13_foam_base`–`D1201_14_foam_crop`、`D1201_19_surfer_wb_cool`–`D1201_20_surfer_crop`、`D1201_21_pier_base`–`D1201_22_pier_crop`、`D1201_22_pier_crop`–`D1201_23_pier_bright_high`、`D1201_24_skyline_base`–`D1201_25_skyline_crop`、`D1204_30_skyline_base`–`D1204_31_skyline_crop`、`D1207_01_valley_base`–`D1207_07_valley_rotate`、`D1207_03_valley_bright_high`–`D1207_07_valley_rotate`、`D1207_04_valley_compress`–`D1207_07_valley_rotate`、`D1207_05_valley_wb_warm_mild`–`D1207_07_valley_rotate`、`D1207_06_valley_wb_cool_mild`–`D1207_07_valley_rotate`、`D1207_07_valley_rotate`–`D1207_08_valley_bright_low`、`D1207_18_alley_base`–`D1207_19_alley_crop`、`D1207_19_alley_crop`–`D1207_20_alley_compress`。缺失组为 Day1 alley 4 张、skyline 3 张；Day2 mountain 3 张、foam 2 张、surfer 3 张、pier 3 张、skyline 2 张；Day3 skyline 2 张；Day4 valley 8 张、alley 3 张；额外 7 组均为这些组的拆分。
- top-8 / top-12 / top-16 对称并集在本复核集上均覆盖 124/124，但单日 136 张基线上 top-8 仅覆盖 84/98 与 60/63 组内边并破坏分组，说明小规模日期的 top-K 覆盖率偏高，哈希通道仅适合作为可选补充，不能替代阈值判定或主召回通道。

### 4.4 IVF 失败样本

互近邻主路线失败结果：

- `nlist=8, nprobe=1`：漏 `D1128_06_boat_rotate`–`D1128_28_boat_bright_high`、`D1128_11_hiker_base`–`D1128_27_hiker_crop`；缺失 boat 4 张组与 hiker 2 张组，产生 boat 3 张拆分。
- `nlist=16, nprobe=1`：漏 8 条 `similar`，即 boat 1 条、alpineLake 2 条、horizon 2 条、valley 1 条、peak 2 条；缺失 boat、alpineLake、horizon、valley、peak 共 5 组，产生 8 个拆分。
- `nlist=16, nprobe=2`：漏 `D1201_02_alpineLake_rotate`–`D1201_04_alpineLake_compress`、`D1204_01_horizon_base`–`D1204_05_horizon_lowcontrast_50`；缺失 alpineLake 4 张组、horizon 4 张组，产生 3 个拆分。
- 非互近邻 direct 变体在 `nlist=16, nprobe=2` 下另漏 `D1201_02_alpineLake_rotate`–`D1201_04_alpineLake_compress` 1 条；在 `nlist=8, nprobe=2`、`nlist=8, nprobe=4`、`nlist=16, nprobe=4` 下均为 124/124、123/123、39 组一致。

### 4.5 关键边界照片对证据

关键照片对的时间、构图、pHash/dHash、VLAD 余弦与排名记录在 `results/criticalPairs.json` 与 `results/criticalPairs.csv`。下表选取代表性样本（VLAD 排名为同日 32 张中的 1-based 排名）：

| 样本说明 | 照片对 | 基线 | color / gradient | 时间覆盖 | 构图 .90/.85 | pHash / dHash Hamming | VLAD 余弦 | VLAD 双向排名 | 主路线 |
| --- | --- | --- | --- | :---: | :---: | --- | ---: | --- | :---: |
| 弱纹理低对比 | `D1204_01_horizon_base`–`D1204_05_horizon_lowcontrast_50` | similar 0.845 | 0.788 / 0.659 | 否（100s） | 否 | 2 / 0 | 0.651 | 3 / 4 | 是 |
| 弱纹理低对比 | `D1204_02_horizon_bright_high`–`D1204_05_horizon_lowcontrast_50` | similar 0.833 | 0.648 / 0.659 | 否（82s） | 否 | 2 / 0 | 0.713 | 1 / 1 | 是 |
| 弱纹理低对比 | `D1204_03_horizon_rotate`–`D1204_05_horizon_lowcontrast_50` | similar 0.831 | 0.793 / 0.627 | 否（64s） | 否 | 8 / 0 | 0.696 | 1 / 2 | 是 |
| 跨组 similar | `D1204_03_horizon_rotate`–`D1204_04_horizon_compress` | similar 0.913 | 0.995 / 0.818 | 是（18s） | 否 | 8 / 0 | 0.638 | 4 / 3 | 是 |
| 低对比 | `D1204_06_pier_base`–`D1204_07_pier_lowcontrast_50` | similar 0.976 | 0.896 / 0.998 | 是（20s） | 否 | 0 / 0 | 0.879 | 1 / 1 | 是 |
| 低对比 | `D1204_09_street_base`–`D1204_10_street_lowcontrast_50` | similar 0.930 | 0.796 / 1.000 | 是（25s） | 否 | 0 / 1 | 0.860 | 1 / 1 | 是 |
| 跨时段 | `D1128_11_hiker_base`–`D1128_27_hiker_crop` | similar 0.982 | 0.994 / 0.915 | 否（1,440s） | 是 | 8 / 12 | 0.678 | 1 / 1 | 是 |
| 跨时段 | `D1128_06_boat_rotate`–`D1128_28_boat_bright_high` | similar 0.996 | 0.965 / 0.985 | 否（2,018s） | 是 | 10 / 9 | 0.643 | 3 / 3 | 是 |
| 超过 60 秒窗口 | `D1201_02_alpineLake_rotate`–`D1201_04_alpineLake_compress` | similar 1.000 | 0.995 / 0.980 | 否（70s） | 是 | 10 / 11 | 0.562 | 2 / 3 | 是 |
| 时间回退 | `D1207_09_peak_base`–`D1207_16_peak_crop` | similar 1.000 | 0.993 / 0.975 | 否（28,440s） | 是 | 12 / 5 | 0.661 | 2 / 2 | 是 |
| 密集连拍 > ±6 | `D1207_01_valley_base`–`D1207_08_valley_bright_low` | similar 0.999 | 0.978 / 1.000 | 否（36s） | 是 | 0 / 0 | 0.846 | 3 / 3 | 是 |
| 几何越界 | `D1128_01_alley_base`–`D1128_32_alley_heavy_crop` | different `transformOutOfRange` 0.980 | 0.964 / 0.939 | 否 | 是 | 32 / 32 | 0.468 | 4 / 4 | 是 |
| 零描述子 | `D1204_11_flat_flat_a`–`D1204_12_flat_flat_b` | uncertain `insufficientMatches` 0.940 | 0.948 / 0.000 | 是（20s） | 否 | 30 / 0 | 0.000 | 11 / 11 | 是（时间通道） |

### 4.6 弱纹理、低对比、时间回退与几何边界观察

1. **弱纹理与低对比度照片的处理需要选用弱纹理描述子。** `D1204_05_horizon_lowcontrast_50` 的标准 RootSIFT 仅 3 行，弱纹理重提取得到 101 行；基线对 3 张 horizon 照片使用 `weakTextureUsed=1` 并判为 `similar`。VLAD 使用弱纹理 101 行描述子时，该照片与 horizon 组 3 张照片的双向排名为 3/4、1/1、1/2，余弦 0.651–0.713，主路线完整覆盖。若 VLAD 仅使用标准描述子，3 行描述子将无法稳定支撑近邻检索。生产签名生成需要明确采用弱纹理描述子，或在 `weakTextureUsed` 场景对低关键点照片启用豁免与时间/构图上界候选。
2. **零描述子照片需要显式回退。** 两张合成 flat 照片标准与弱纹理描述子均为 0，VLAD 余弦恒为 0，排名落在同日第 11；两者基线为 `uncertain`，不涉及 `similar` 召回，但当前 main 路线仅因时间通道相邻（20 秒）才将其纳入候选。生产候选规划对无描述子或签名不可用的照片应记录状态并走弱纹理豁免、构图上界或整日 `full` 回退，避免将零向量相似度 0 作为正常排序依据。
3. **构图阈值对低对比度与弱纹理不通用。** `horizon` 低对比度边 color 0.648–0.793、gradient 0.627–0.659，同时低于 `0.90/0.85` 与 `0.85/0.75`；`street` 低对比度 color 0.796 低于 `0.85`；`pier` 低对比度 color 0.896 低于 `0.90`。单日 136 张基线上 `0.90/0.85` 覆盖完整，复核集暴露出阈值漂移，说明构图通道需要保留阈值带、低可靠性豁免与回退，或仅作为候选扩展通道。
4. **时间回退的时区语义存在偏移。** 本机时区为 UTC+08:00。`D1207_16_peak_crop` 与 `D1207_17_ridge_base` 无 EXIF，核心 `fileModifiedTime` 使用带本地偏移的时间并转换为 UTC 日序秒数；其余照片的 EXIF `DateTimeOriginal` 无偏移字段，核心按墙上时间直接比较，导致 14:08 的回退照片排在 14:00 的 EXIF 照片之前，`D1207_09_peak_base` 与 `D1207_16_peak_crop` 的时间差达到 28,440 秒。时间通道因此漏掉 3 条 peak 组内边，VLAD 互近邻以双向第 2 名完整覆盖。生产若存在 `fileModified` 回退照片，需要在时间通道处理前统一时区口径，或对回退照片扩大窗口并依赖索引通道。
5. **几何越界边界对候选精度的影响。** `D1128_32_alley_heavy_crop` 与 alley 组 4 张照片的综合分 0.974–0.998，但几何缩放约 1.43，超过 `maxScale=1.25`，基线判为 `different`（`transformOutOfRange`）。该照片仍被构图阈值、VLAD 互近邻纳入候选（VLAD 双向第 4），说明高构图相似与局部高匹配分数会进入候选，但精比较判定仍将其排除，不会产生错误合并；生产需要保留几何边界验证并关注其候选占比。

## 5. 结论、参数建议与剩余风险

### 5.1 参数与路线建议

| 通道/参数 | 复核结论 | 建议 |
| --- | --- | --- |
| VLAD K=64 互近邻 top-10 ∪ 时间 ±6/60 秒 | 124/124 `similar`、123/123 组内边、39 组一致 | 保持主路线；VLAD 负责跨时段、跨窗口、密集连拍和低对比度/弱纹理召回，时间通道作为低成本补充 |
| RootSIFT 描述子选择 | horizon 低对比度标准 3 行、弱纹理 101 行，VLAD 弱纹理签名完整覆盖 | 签名生成在标准关键点少于 64 时使用弱纹理描述子；零描述子照片记录状态并走豁免或 `full` 回退 |
| int8 量化 | 373 对、124/124、123/123、39 组一致；候选集合交换 17 对，召回不变 | 保持定点量化签名；量化参数与词典一同版本化 |
| 时间 ±6 邻域 / 60 秒窗口 | 单独覆盖 111/124、110/123，缺 6 组、拆出 7 组；跨时段与密集连拍超过窗口/邻域上限 | 作为辅助通道保留；对 `fileModified` 回退统一时区口径或扩大窗口，不能单独承担召回保证 |
| 构图阈值 `.90/.85` 与 `.85/.75` | 分别漏 8 条与 4 条 `similar`，低对比度与弱纹理边低于阈值 | 不将构图阈值作为硬过滤条件；保留高阈值上界、top-K 扩展、低可靠性豁免与边界带回退；阈值按多场景重新标定 |
| 构图 top-8 / top-12 | 全量召回，但 32 张日候选比例 36.14% / 51.31% | 仅作为候选扩展通道，需结合日规模与 `maxCandidateRatio` 回退 |
| IVF 近似检索 | `nlist=8, nprobe=2` 与 `nlist=16, nprobe=4` 完整一致；`nprobe=1` 及 `nlist=16, nprobe=2` 漏检拆分 | 32 张日规模推荐 `nlist=8, nprobe=2` 或 `nlist=16, nprobe=4` 并精确重排；小规模日优先精确扫描；参数按日规模标定并记录 `recall@K` |
| pHash/dHash | Hamming ≤8 / ≤12 仅 75/124、103/124；top-8 在 32 张日覆盖偏高但单日 136 张失效 | 保留为可选弱通道；不单独用阈值决定候选，主路线默认不强制并入（并入后候选 843 对、42.49%，无召回增益） |

### 5.2 剩余风险与未覆盖项

1. **测试图库为示例图派生与合成图组合。** 18 个场景来自 `pickpickApp/resources/samples/*.webp` 派生变体，加入 2 张合成低纹理图，日期与时间为人工编排，未使用第二套真实多日相机图库；真实摄影中的 RAW/JPG 混合、复杂透视、强噪声、多主体和跨日重复仍需补充验证。
2. **候选比例受日期规模影响。** 复核集每日 32 张，主路线比例 18.85%，无法直接验证 136 张/日及更大日期规模下的 ≤10% 候选门槛；生产启用前需要在多日期且单日 ≥136 张的真实图库上复核候选对数、描述子行数与耗时。
3. **词典规模有限。** 独立词典训练使用 6 个留出示例场景、7,164 条 RootSIFT 描述子、K=64；生产资产需要扩大场景覆盖、记录许可与 SHA-256，并在更换特征版本时重新训练与全量验收。当前结果仅证明样本隔离下 K=64 VLAD 路线可行。
4. **VLAD 与索引执行路径未覆盖 HNSW 实测。** 本文仅评估精确余弦与 IVF 粗量化加精确重排；HNSW 的 `recall@K`、构建/查询耗时、内存占用与确定性不在本次复核范围内，启用前需单独测量。
5. **评估仅使用当前核心 CPU 全量路径。** 基线由 `similarityEval` 使用当前 `libsimilarityCore.a` 的全量比较路径生成，未运行 Metal 后端；基线证据与 `full` CPU 路径一致，Metal 路径需要按方案 A4/A5 单独验证。候选策略评估使用基线全量判定作为真值，未对候选集合再次执行图像精比较，因此被跳过照片对的影子完整比较与阈值边界复核仍需在生产实现后补充。
6. **零描述子与弱纹理回退策略尚未实现。** 当前探针仅记录零向量排序与弱纹理描述子选择，生产候选规划器的 `weakTexture` 豁免、边界带、审计抽样、候选超限回退与整日 `full` 回退仍需按方案实现并纳入验收。
7. **时间回退与时区语义差异。** 复核集发现 EXIF 无偏移照片与 `fileModified` 带本地偏移照片混合时，核心时间顺序会出现约 8 小时偏移；该差异与现有核心时间处理一致，本文未修改核心，只在候选评估中按实际核心排序与时间秒数复现，生产前需要决定统一口径或对回退照片走独立通道。

## 6. 可复现命令与证据路径

### 6.1 复现命令

```bash
cd /Users/wilbur/project/pickpick
.tmp/selectionInstall261223/multiSceneProbe/tools/buildProbes.sh
.tmp/selectionInstall261223/multiSceneProbe/tools/runAll.sh
```

`buildProbes.sh` 编译 `similarityEval` 与 `dumpFeaturesProbe`，链接现有 `.tmp/selectionInstall261223/native/Release/core/libsimilarityCore.a` 和仓库内 OpenCV 静态库；`runAll.sh` 生成图库与训练库、运行全量基线、导出描述子、训练词典、评估候选并提取关键边界照片对证据。脚本与生成器均位于 `.tmp/selectionInstall261223/multiSceneProbe/tools/`。

### 6.2 证据路径

| 路径（相对仓库根目录） | 内容 |
| --- | --- |
| `.tmp/selectionInstall261223/multiSceneProbe/library/`、`library/manifest.json` | 128 张测试照片及来源、变体、时间、SHA-256 清单 |
| `.tmp/selectionInstall261223/multiSceneProbe/codebook/trainLib/`、`codebook/trainManifest.json` | 6 个留出训练场景与来源哈希 |
| `.tmp/selectionInstall261223/multiSceneProbe/codebook/vladCodebookK64.npy`、`codebook/codebookMeta.json` | K=64 VLAD 词典与训练元数据，SHA-256 `9b3f0496…c55b1` |
| `.tmp/selectionInstall261223/multiSceneProbe/baseline/pairs.csv`、`photos.csv`、`groups.json` | 完整全量基线照片对记录、照片摘要与分组 |
| `.tmp/selectionInstall261223/multiSceneProbe/results/baselineRerun/` | 基线重复运行结果，与 `baseline/` 逐字节一致 |
| `.tmp/selectionInstall261223/multiSceneProbe/descriptors/testDescriptors.bin` | 测试图库 RootSIFT 标准/弱纹理描述子 |
| `.tmp/selectionInstall261223/multiSceneProbe/codebook/trainDescriptors.bin` | 独立训练库描述子 |
| `.tmp/selectionInstall261223/multiSceneProbe/results/candidateSummary.json`、`candidateSummary.csv` | 全部策略指标、漏检对、缺失组、额外组与自检结果 |
| `.tmp/selectionInstall261223/multiSceneProbe/results/candidatePairs.json` | 每个策略的完整候选照片对集合 |
| `.tmp/selectionInstall261223/multiSceneProbe/results/baselineSummary.json` | 基线统计、相似对、组内边与跨组相似对 |
| `.tmp/selectionInstall261223/multiSceneProbe/results/criticalPairs.json`、`criticalPairs.csv` | 关键边界照片对的时间、构图、pHash/dHash 与 VLAD 排名证据 |
| `.tmp/selectionInstall261223/multiSceneProbe/results/hashes_final.txt` | 基线、词典、候选结果与清单文件 SHA-256 |
| `.tmp/selectionInstall261223/multiSceneProbe/logs/` | 构建、基线、描述子导出、候选评估与关键对日志 |

基线文件 SHA-256：`baseline/pairs.csv` 为 `819a749ec5232728d2c335edc90d58749a4f65c3f945515e049a36b4fd188105`，`baseline/photos.csv` 为 `2bcb1ed0be81aaadb50dfe62473c47263b985e51d213efc28d1d256a7198ddd6`，`baseline/groups.json` 为 `c1f3ecdd2dfa6d30cd2d8e9c1fe5d39af048a6f99322680395b68e1c33154ef3`；候选结果 `results/candidateSummary.json` 为 `654f528ece77c4cd52bdde684d60b45dda6d753c0f6d9f7ee07b84f090d84baf`。`.tmp/selectionInstall261223/multiSceneProbe/pilot75_library/` 与 `pilot75_baseline/` 为初始 75 张试运行产物，保留未删除，不参与本文统计。

本次复核未修改仓库源码、未修改 `docs/plan/20261223_photoSelection/similarityOptimization.md` 或生产文件，未提交、未安装、未联网、未引入测试框架，未使用任何学习模型、Vision、Core ML 或 ANE。
