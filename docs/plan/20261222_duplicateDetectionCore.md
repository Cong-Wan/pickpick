<!--
version: 1.0
author: wilbur
decription: pickpick 照片重复检测 C++ 核心库的实施计划
-->

# 照片重复检测核心库实施计划

## 目标

按 `docs/design/duplicateDetection.md` 实现 C++20 静态库 `similarityCore` 与离线评估工具 `similarityEval`，并用 `/Users/wilbur/project/lumix261220` 的 136 张逻辑照片标定判定参数。

本阶段交付 C++ 核心、离线评估工具和标定结果。Objective-C++ 桥接层与 Swift 界面接入在 `master` 分支的应用工程上另行实施。

## 目录

| 路径 | 内容 |
| --- | --- |
| `similarityCore/include/similarityCore/` | 对外数据契约与接口，不依赖 OpenCV |
| `similarityCore/src/` | 八个模块的实现，内部使用 OpenCV |
| `similarityCore/checks/` | 集成检查程序，直接使用真实数据，不使用测试框架 |
| `similarityCore/tools/similarityEval/` | 离线评估工具，Objective-C++ 编写 |
| `3rdPart/opencv/` | OpenCV 4.14.0 静态库，含 `features2d`、`calib3d`、`flann` |

## 模块与实现者

| 模块 | 文件 | 实现者 |
| --- | --- | --- |
| 数据契约 | `include/similarityCore/*.h`、`src/analysisFrame.h`、`src/photoFeatures.h` | 主会话 |
| `imagePreprocessor`、`featureExtractor`、`imageOps` | `src/imagePreprocessor.cpp`、`src/featureExtractor.cpp`、`src/imageOps.*` | 子代理 A |
| `pairEvaluator` | `src/pairEvaluator.cpp` | 子代理 B |
| `dayPartitioner`、`completeLinkage`、`groupAssembler` | 同名文件 | 子代理 C |
| `decisionPolicy`、`pairScheduler`、`similarityAnalyzer` | 同名文件 | 主会话 |
| 离线评估工具、构建脚本、标定 | `tools/similarityEval/`、`CMakeLists.txt` | 主会话 |

## 关键决策

| 事项 | 决策 |
| --- | --- |
| 图像解码 | 核心通过 `imageSource` 请求像素；离线工具用 ImageIO 实现，负责 EXIF 方向、sRGB 转换和按目标尺寸解码 |
| 单图解码次数 | 每张照片按细节视图尺寸解码一次，颜色视图与配准视图由 C++ 缩放得到 |
| 坐标 | 关键点保存在原图坐标系；几何验证在细节视图坐标系进行；配准前把变换换算到配准视图坐标系 |
| 确定性 | 输入按日期、时间、ID 排序；照片对按 ID 字典序计算；RANSAC 随机种子由照片对 ID 派生 |
| 并行 | OpenCV 内部线程在分析期间固定为 1，特征提取与照片对比较各用独立的线程池 |
| 内存 | 特征按预算分块调度；超出预算时淘汰最久未用的特征并重新提取，结果不受影响 |
| 可回放 | 照片对记录保存全部原始量；`rescore()` 仅凭记录重新评分与聚类 |

## 验证

1. 编译 `similarityCore`、`clusteringCheck`、`pipelineCheck`、`similarityEval`。
2. `clusteringCheck`：设计文档第 6 节的四张照片示例、同日唯一归属、组内任意两张均合格、输入乱序结果稳定。
3. `pipelineCheck`：真实照片上的乱序稳定性、取消、分块预算路径与不分块路径结果一致。
4. `similarityEval`：在 136 张照片上运行，输出照片对记录与分组，核对连拍组与不同场景。
5. 标定：调整权重与阈值，统计误合并、同场景漏分和弱纹理未判定比例。
