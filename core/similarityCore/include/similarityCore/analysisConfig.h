// version: 1.1
// author: wilbur
// decription: 图像标准化、特征、比较、融合与执行的版本化配置

#pragma once

#include <cstddef>
#include <string>
#include <vector>

#include "similarityCore/imageSource.h"

namespace pickpick::similarity {

// 图像标准化
struct preprocessConfig {
    // RootSIFT 使用的细节灰度视图长边
    int detailLongEdge = 1280;
    // 空间金字塔使用的彩色视图长边
    int colorLongEdge = 512;
    // 配准与 SSIM 使用的灰度视图长边
    int registerLongEdge = 512;
    // 来源图像有效长边达到该值才视为分辨率充足
    int minSourceLongEdge = 1600;
    // 来源尝试顺序；前一个来源不可读或分辨率不足时尝试下一个
    std::vector<sourceKind> sourceOrder = {sourceKind::jpeg, sourceKind::rawPreview, sourceKind::rawDecode};
};

// 单图特征
struct featureConfig {
    int maxKeypoints = 1200;
    int siftOctaveLayers = 3;
    double siftContrastThreshold = 0.04;
    double siftEdgeThreshold = 10.0;
    double siftSigma = 1.6;
    // 标准配置的关键点数低于该值时，按弱纹理配置重新提取并缓存
    int weakTextureKeypoints = 64;
    double weakTextureContrastThreshold = 0.02;
    // 8×8 梯度单元的均方根梯度幅值达到该值才算有效边缘
    double activeCellRms = 0.008;
    // 空间金字塔三层的融合权重
    double layerWeightRoot = 0.2;
    double layerWeightHalf = 0.3;
    double layerWeightQuarter = 0.5;
};

// 局部对应
struct matchConfig {
    // 最近邻与次近邻距离比阈值
    double ratioThreshold = 0.78;
    // 同一位置重复响应的合并网格边长，细节视图像素
    double dedupeCellSize = 2.0;
    int minMatchesForModel = 4;
    // RANSAC 重投影阈值，细节视图像素
    double ransacThreshold = 3.0;
    int ransacMaxIterations = 2000;
    double ransacConfidence = 0.99;
    int ransacRefineIterations = 10;
};

// 几何一致性
struct geometryConfig {
    int minInliers = 24;
    // 内点数低于 ratioCheckInliers 时要求内点率达到 minInlierRatio
    double minInlierRatio = 0.3;
    int ratioCheckInliers = 60;
    // 内点在 4×4 网格中覆盖的格数下限
    int minGridCells = 4;
    double minHullArea = 0.06;
    double maxMedianError = 2.2;
    double minScale = 0.8;
    double maxScale = 1.25;
    double maxRotationDegrees = 12.0;
    double minOverlap = 0.64;
};

// 对齐后的结构验证
struct structureConfig {
    int ssimWindow = 11;
    double ssimSigma = 1.5;
    double ssimC1 = 1e-4;
    double ssimC2 = 9e-4;
    // 有效区域掩码的腐蚀边长，排除跨越边界的统计窗口
    int maskErosion = 11;
    double minWindowValidFraction = 0.8;
    // 窗口内梯度均方根幅值低于该值时视为缺少可比较纹理
    double minWindowTexture = 0.006;
    // 估计亮度增益所需的最小动态范围
    double minSpreadForGain = 0.08;
    double minGain = 2.0 / 3.0;
    double maxGain = 1.5;
    double maxOffset = 0.12;
    // 粗窗口边长为画面的 coarseWindowSpan / coarseWindowDivisions，步长为 1 / coarseWindowDivisions
    int coarseWindowDivisions = 8;
    int coarseWindowSpan = 2;
    // 细窗口边长为画面的 fineWindowSpan / fineWindowDivisions，步长为 1 / fineWindowDivisions
    int fineWindowDivisions = 32;
    int fineWindowSpan = 4;
    // 统计窗口的 SSIM 低于该值时计入低相似窗口
    double conflictWindowThreshold = 0.50;
    // 粗尺度统计的缩小倍数；1 表示不计算粗尺度
    int coarseScaleDivisor = 4;
    int minCoarseWindows = 9;
    // 覆盖率低于该值时不计算 SSIM
    double minOverlapForStatistics = 0.2;
};

// 自适应融合与判定门槛
struct fusionConfig {
    // 基础权重，非负且总和为 1
    double weightColor = 0.15;
    double weightGradient = 0.20;
    double weightLocal = 0.25;
    double weightAligned = 0.40;

    // 通道相似度校准区间：原始量不高于下限得 0，不低于上限得 1
    double colorRampLow = 0.45;
    double colorRampHigh = 0.98;
    double gradientRampLow = 0.40;
    double gradientRampHigh = 0.96;
    // 内点占两图关键点总数的比例达到该值时，局部对应相似度为 1
    double localFullRatio = 0.30;
    // 对齐结构通道使用粗尺度整体 SSIM
    double alignedRampLow = 0.30;
    double alignedRampHigh = 0.90;

    // 可靠性映射
    double exposureShiftScale = 0.35;
    double exposureShiftFloor = 0.2;
    double gradientActiveCellsFull = 32;
    double sharpnessFloor = 0.012;
    double localInliersFull = 48;
    double localGridCellsFull = 8;
    double localInlierRatioFull = 0.7;
    double alignedErrorScale = 6.0;

    // 证据与冲突门槛
    double minEvidenceWeight = 0.50;
    double mergeThreshold = 0.75;
    // 粗尺度最大连通低相似区域占有效重叠面积的比例达到该值视为大范围结构冲突
    double structureConflictArea = 0.50;
    // 边长为画面 2/8 的窗口 SSIM 与粗尺度细窗口最小值同时低于该值，视为存在整块不相关内容
    double structureConflictSeverity = 0.12;
    // 颜色与梯度同时低于这两个值视为构图冲突
    double layoutConflictColor = 0.30;
    double layoutConflictGradient = 0.35;
    double minLayoutEvidence = 0.20;
};

// 批量执行
struct executionConfig {
    // 0 表示按硬件并发数自动确定
    int featureThreads = 0;
    int pairThreads = 0;
    std::size_t memoryBudgetBytes = 1536ull * 1024 * 1024;
    // 照片对矩阵的分块边长，单位为照片数
    int tilePhotos = 512;
};

// 候选检索
enum class retrievalMode { full, timeLayout, hybrid };

struct retrievalConfig {
    retrievalMode mode = retrievalMode::full;
    int timeNeighborsPerSide = 6;
    int timeWindowSeconds = 60;
    int layoutTopK = 0;
    double layoutMinColor = 1.0;
    double layoutMinGradient = 1.0;
    double layoutBoundaryMargin = 0.05;
    double layoutMinWeight = 0.20;
    int layoutExactPhotos = 1024;
    int vladTopK = 10;
    bool vladMutualOnly = true;
    int indexExactPhotos = 1024;
    bool pHashEnabled = false;
    int pHashTopK = 4;
    int pHashMaxDistance = 16;
    bool componentCompletion = true;
    int componentCompletionMaxPairs = 512;
    double maxCandidateRatio = 0.35;
    int auditSampleMax = 64;
    int auditPermille = 1;
    int maxExpansionRounds = 1;
    double scoreBoundaryMargin = 0.03;
    int minPhotosForCandidates = 24;
    int featureWindow = 16;
    std::string codebookVersion = "rootsift-vlad-k64-v1";
};

struct analysisConfig {
    preprocessConfig preprocess;
    featureConfig feature;
    matchConfig match;
    geometryConfig geometry;
    structureConfig structure;
    fusionConfig fusion;
    executionConfig execution;
    retrievalConfig retrieval;

    // 权重、范围与尺寸不合法时抛出 std::invalid_argument
    void validate() const;
};

// 预处理与特征配置的指纹
std::string featureFingerprint(const analysisConfig& config);

// 特征指纹加上匹配、几何与结构配置的指纹
std::string evidenceFingerprint(const analysisConfig& config);

// 全部配置的指纹
std::string configFingerprint(const analysisConfig& config);

// 候选检索配置与版本化词典资产的指纹
std::string retrievalFingerprint(const analysisConfig& config);

}  // namespace pickpick::similarity
