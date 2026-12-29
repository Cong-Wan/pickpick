// version: 1.1
// author: wilbur
// decription: 照片对证据、判定与记录的数据契约

#pragma once

#include <array>
#include <cstdint>
#include <string>

#include "similarityCore/photoAsset.h"

namespace pickpick::similarity {

// 单图质量指标，取值范围见各项说明
struct photoQuality {
    // 亮度介于 8/255 与 247/255 之间的像素占比，[0, 1]
    double exposureGood = 0;
    // 灰度中位数，[0, 1]
    double medianLuma = 0;
    // 梯度均方根幅值达标的 8×8 单元数，0 到 64
    int activeCells = 0;
    // 梯度幅值第 90 百分位，[0, 1]；虚焦时明显降低
    double sharpness = 0;
};

// 原始构图比较：空间金字塔颜色与梯度。相似度取值 [0, 1]。
struct layoutEvidence {
    bool available = false;
    double colorSimilarity = 0;
    double gradientSimilarity = 0;
    photoQuality firstQuality;
    photoQuality secondQuality;
};

enum class geometryStatus : std::uint8_t { notAttempted, noModel, modelFound };

// 几何验证的失败原因，按检查顺序取第一个命中的项
enum class geometryFailure : std::uint8_t {
    none,
    tooFewMatches,
    modelNotFound,
    fewInliers,
    lowInlierRatio,
    concentratedInliers,
    largeResidual,
    scaleOutOfRange,
    rotationOutOfRange,
    lowOverlap
};

// 局部对应与几何一致性。长度与面积的单位为细节视图像素。
struct geometryEvidence {
    geometryStatus status = geometryStatus::notAttempted;
    geometryFailure failure = geometryFailure::none;
    // 行主序 2×3 仿射矩阵，把 first 的细节视图坐标映射到 second 的细节视图坐标；无模型时全为 0
    std::array<double, 6> transform = {0, 0, 0, 0, 0, 0};
    int keypointsFirst = 0;
    int keypointsSecond = 0;
    // 双向一致且去重后的匹配数
    int matches = 0;
    int inliers = 0;
    double inlierRatio = 0;
    // 内点在 4×4 网格中覆盖的格数，取两图较小值，0 到 16
    int gridCells = 0;
    // 内点凸包面积占画面的比例，取两图较小值
    double hullArea = 0;
    // 双向重投影误差中位数
    double medianError = 0;
    double scale = 1;
    double angleDegrees = 0;
    // 双向有效覆盖率，取两图较小值；未计算对齐时为 0
    double overlap = 0;
    // 内点条件、缩放、旋转与覆盖率全部通过
    bool trusted = false;
};

// 对齐后的结构验证。SSIM 取两方向较小值。
struct structureEvidence {
    bool available = false;
    double overlap = 0;
    double meanSsim = 0;
    // 边长为画面 2/8 的滑动窗口
    double minCoarseSsim = 0;
    int coarseWindows = 0;
    int lowCoarseWindows = 0;
    // 边长为画面 1/8 的滑动窗口
    double minFineSsim = 0;
    int fineWindows = 0;
    int lowFineWindows = 0;
    // 最大连通低相似区域占有效重叠面积的比例
    double changedArea = 0;
    // 缩小 coarseScaleDivisor 倍后的同一统计；小位移与噪声在粗尺度下不再计入差异
    double coarseChangedArea = 0;
    double coarseMeanSsim = -1;
    double coarseMinSsim = -1;
    int coarseScaleWindows = 0;
    // 因有效面积或纹理不足而跳过的粗窗口数
    int skippedCoarseWindows = 0;
    // 受限亮度增益与偏移
    double luminanceGain = 1;
    double luminanceOffset = 0;
};

enum class stepState : std::uint8_t { notRun, done, failed };

struct pairSteps {
    // 图像来源读取与单图特征提取
    stepState preparation = stepState::notRun;
    stepState matching = stepState::notRun;
    stepState geometry = stepState::notRun;
    stepState alignment = stepState::notRun;
};

// 照片对的全部原始量，足以在不访问图像的情况下重新评分
struct pairEvidence {
    bool available = false;
    bool identicalSource = false;
    bool weakTextureUsed = false;
    // 图像来源不可用或计算失败时的原因
    std::string failureReason;
    layoutEvidence layout;
    geometryEvidence geometry;
    structureEvidence structure;
    pairSteps steps;
};

enum class pairVerdict : std::uint8_t { similar, different, uncertain, unavailable, skipped };

enum class pairReason : std::uint8_t {
    identicalSource,
    fusedScore,
    layoutConflict,
    insufficientCoverage,
    transformOutOfRange,
    localStructureConflict,
    insufficientMatches,
    concentratedKeypoints,
    unstableGeometry,
    insufficientOverlapDetail,
    insufficientEvidence,
    sourceUnavailable,
    computeFailed,
    candidateSkipped
};

// 参与融合的单个通道
struct channelValue {
    bool available = false;
    double similarity = 0;
    double reliability = 0;
    double weight = 0;
};

struct pairDecision {
    pairVerdict verdict = pairVerdict::uncertain;
    pairReason reason = pairReason::insufficientEvidence;
    // 综合分 S，取值 [0, 1]，用于排序和阈值判断
    double score = 0;
    // 有效权重总和 E，取值 [0, 1]
    double evidenceWeight = 0;
    channelValue color;
    channelValue gradient;
    channelValue local;
    channelValue aligned;
};

struct pairRecord {
    // 字典序 first < second
    PhotoId first;
    PhotoId second;
    // 生成证据时的特征与比较配置指纹
    std::string evidenceFingerprint;
    pairEvidence evidence;
    pairDecision decision;
};

}  // namespace pickpick::similarity
