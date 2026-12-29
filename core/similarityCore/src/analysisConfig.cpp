// version: 1.2
// author: wilbur
// decription: 配置校验与配置指纹

#include "similarityCore/analysisConfig.h"

#include <cmath>
#include <cstdint>
#include <cstring>
#include <stdexcept>
#include <string>

#include "similarityCore/stableHash.h"
#include "similarityCore/version.h"
#include "retrievalCodebook.h"

namespace pickpick::similarity {
namespace {

void require(bool condition, const std::string& message) {
    if (!condition) {
        throw std::invalid_argument("analysisConfig: " + message);
    }
}

bool inRange(double value, double low, double high) {
    return std::isfinite(value) && value >= low && value <= high;
}

bool positive(double value) {
    return std::isfinite(value) && value > 0;
}

std::uint64_t mixDouble(std::uint64_t seed, double value) {
    std::uint64_t bits = 0;
    std::memcpy(&bits, &value, sizeof(bits));
    return fnv1a64(bits, seed);
}

std::uint64_t mixInt(std::uint64_t seed, std::int64_t value) {
    return fnv1a64(static_cast<std::uint64_t>(value), seed);
}

std::uint64_t mixPreprocess(std::uint64_t seed, const preprocessConfig& config) {
    seed = mixInt(seed, config.detailLongEdge);
    seed = mixInt(seed, config.colorLongEdge);
    seed = mixInt(seed, config.registerLongEdge);
    seed = mixInt(seed, config.minSourceLongEdge);
    for (sourceKind kind : config.sourceOrder) {
        seed = mixInt(seed, static_cast<std::int64_t>(kind));
    }
    return seed;
}

std::uint64_t mixFeature(std::uint64_t seed, const featureConfig& config) {
    seed = mixInt(seed, config.maxKeypoints);
    seed = mixInt(seed, config.siftOctaveLayers);
    seed = mixDouble(seed, config.siftContrastThreshold);
    seed = mixDouble(seed, config.siftEdgeThreshold);
    seed = mixDouble(seed, config.siftSigma);
    seed = mixInt(seed, config.weakTextureKeypoints);
    seed = mixDouble(seed, config.weakTextureContrastThreshold);
    seed = mixDouble(seed, config.activeCellRms);
    seed = mixDouble(seed, config.layerWeightRoot);
    seed = mixDouble(seed, config.layerWeightHalf);
    seed = mixDouble(seed, config.layerWeightQuarter);
    return seed;
}

std::uint64_t mixMatch(std::uint64_t seed, const matchConfig& config) {
    seed = mixDouble(seed, config.ratioThreshold);
    seed = mixDouble(seed, config.dedupeCellSize);
    seed = mixInt(seed, config.minMatchesForModel);
    seed = mixDouble(seed, config.ransacThreshold);
    seed = mixInt(seed, config.ransacMaxIterations);
    seed = mixDouble(seed, config.ransacConfidence);
    seed = mixInt(seed, config.ransacRefineIterations);
    return seed;
}

std::uint64_t mixGeometry(std::uint64_t seed, const geometryConfig& config) {
    seed = mixInt(seed, config.minInliers);
    seed = mixDouble(seed, config.minInlierRatio);
    seed = mixInt(seed, config.ratioCheckInliers);
    seed = mixInt(seed, config.minGridCells);
    seed = mixDouble(seed, config.minHullArea);
    seed = mixDouble(seed, config.maxMedianError);
    seed = mixDouble(seed, config.minScale);
    seed = mixDouble(seed, config.maxScale);
    seed = mixDouble(seed, config.maxRotationDegrees);
    seed = mixDouble(seed, config.minOverlap);
    return seed;
}

std::uint64_t mixStructure(std::uint64_t seed, const structureConfig& config) {
    seed = mixInt(seed, config.ssimWindow);
    seed = mixDouble(seed, config.ssimSigma);
    seed = mixDouble(seed, config.ssimC1);
    seed = mixDouble(seed, config.ssimC2);
    seed = mixInt(seed, config.maskErosion);
    seed = mixDouble(seed, config.minWindowValidFraction);
    seed = mixDouble(seed, config.minWindowTexture);
    seed = mixDouble(seed, config.minSpreadForGain);
    seed = mixDouble(seed, config.minGain);
    seed = mixDouble(seed, config.maxGain);
    seed = mixDouble(seed, config.maxOffset);
    seed = mixInt(seed, config.coarseWindowDivisions);
    seed = mixInt(seed, config.coarseWindowSpan);
    seed = mixInt(seed, config.fineWindowDivisions);
    seed = mixInt(seed, config.fineWindowSpan);
    seed = mixDouble(seed, config.conflictWindowThreshold);
    seed = mixInt(seed, config.coarseScaleDivisor);
    seed = mixInt(seed, config.minCoarseWindows);
    seed = mixDouble(seed, config.minOverlapForStatistics);
    return seed;
}

std::uint64_t mixFusion(std::uint64_t seed, const fusionConfig& config) {
    seed = mixDouble(seed, config.weightColor);
    seed = mixDouble(seed, config.weightGradient);
    seed = mixDouble(seed, config.weightLocal);
    seed = mixDouble(seed, config.weightAligned);
    seed = mixDouble(seed, config.colorRampLow);
    seed = mixDouble(seed, config.colorRampHigh);
    seed = mixDouble(seed, config.gradientRampLow);
    seed = mixDouble(seed, config.gradientRampHigh);
    seed = mixDouble(seed, config.localFullRatio);
    seed = mixDouble(seed, config.alignedRampLow);
    seed = mixDouble(seed, config.alignedRampHigh);
    seed = mixDouble(seed, config.exposureShiftScale);
    seed = mixDouble(seed, config.exposureShiftFloor);
    seed = mixDouble(seed, config.gradientActiveCellsFull);
    seed = mixDouble(seed, config.sharpnessFloor);
    seed = mixDouble(seed, config.localInliersFull);
    seed = mixDouble(seed, config.localGridCellsFull);
    seed = mixDouble(seed, config.localInlierRatioFull);
    seed = mixDouble(seed, config.alignedErrorScale);
    seed = mixDouble(seed, config.minEvidenceWeight);
    seed = mixDouble(seed, config.mergeThreshold);
    seed = mixDouble(seed, config.structureConflictArea);
    seed = mixDouble(seed, config.structureConflictSeverity);
    seed = mixDouble(seed, config.layoutConflictColor);
    seed = mixDouble(seed, config.layoutConflictGradient);
    seed = mixDouble(seed, config.minLayoutEvidence);
    return seed;
}

std::uint64_t mixExecution(std::uint64_t seed, const executionConfig& config) {
    seed = mixInt(seed, config.featureThreads);
    seed = mixInt(seed, config.pairThreads);
    seed = mixInt(seed, static_cast<std::int64_t>(config.memoryBudgetBytes));
    seed = mixInt(seed, config.tilePhotos);
    return seed;
}

void validatePreprocess(const preprocessConfig& config) {
    require(config.detailLongEdge >= 16, "preprocess.detailLongEdge 必须不小于 16");
    require(config.colorLongEdge >= 16, "preprocess.colorLongEdge 必须不小于 16");
    require(config.registerLongEdge >= 16, "preprocess.registerLongEdge 必须不小于 16");
    require(config.minSourceLongEdge >= 0, "preprocess.minSourceLongEdge 不能为负");
    require(!config.sourceOrder.empty(), "preprocess.sourceOrder 不能为空");
}

void validateFeature(const featureConfig& config) {
    require(config.maxKeypoints >= 1, "feature.maxKeypoints 必须为正");
    require(config.siftOctaveLayers >= 1, "feature.siftOctaveLayers 必须为正");
    require(inRange(config.siftContrastThreshold, 0.0, 1.0) && config.siftContrastThreshold > 0, "feature.siftContrastThreshold 必须在 (0, 1] 内");
    require(positive(config.siftEdgeThreshold), "feature.siftEdgeThreshold 必须为正");
    require(positive(config.siftSigma), "feature.siftSigma 必须为正");
    require(config.weakTextureKeypoints >= 0, "feature.weakTextureKeypoints 不能为负");
    require(inRange(config.weakTextureContrastThreshold, 0.0, 1.0) && config.weakTextureContrastThreshold > 0,
            "feature.weakTextureContrastThreshold 必须在 (0, 1] 内");
    require(positive(config.activeCellRms), "feature.activeCellRms 必须为正");
    require(config.layerWeightRoot >= 0 && config.layerWeightHalf >= 0 && config.layerWeightQuarter >= 0,
            "feature 的层权重不能为负");
    require(config.layerWeightRoot + config.layerWeightHalf + config.layerWeightQuarter > 0, "feature 的层权重总和必须为正");
}

void validateMatch(const matchConfig& config) {
    require(inRange(config.ratioThreshold, 0.0, 1.0) && config.ratioThreshold > 0, "match.ratioThreshold 必须在 (0, 1] 内");
    require(positive(config.dedupeCellSize), "match.dedupeCellSize 必须为正");
    require(config.minMatchesForModel >= 2, "match.minMatchesForModel 必须不小于 2");
    require(positive(config.ransacThreshold), "match.ransacThreshold 必须为正");
    require(config.ransacMaxIterations >= 1, "match.ransacMaxIterations 必须为正");
    require(inRange(config.ransacConfidence, 0.0, 1.0) && config.ransacConfidence > 0, "match.ransacConfidence 必须在 (0, 1] 内");
    require(config.ransacRefineIterations >= 0, "match.ransacRefineIterations 不能为负");
}

void validateGeometry(const geometryConfig& config) {
    require(config.minInliers >= 2, "geometry.minInliers 必须不小于 2");
    require(inRange(config.minInlierRatio, 0.0, 1.0), "geometry.minInlierRatio 必须在 [0, 1] 内");
    require(config.ratioCheckInliers >= 0, "geometry.ratioCheckInliers 不能为负");
    require(config.minGridCells >= 0 && config.minGridCells <= 16, "geometry.minGridCells 必须在 [0, 16] 内");
    require(inRange(config.minHullArea, 0.0, 1.0), "geometry.minHullArea 必须在 [0, 1] 内");
    require(positive(config.maxMedianError), "geometry.maxMedianError 必须为正");
    require(positive(config.minScale) && config.minScale <= config.maxScale, "geometry 的缩放范围不合法");
    require(inRange(config.maxRotationDegrees, 0.0, 180.0), "geometry.maxRotationDegrees 必须在 [0, 180] 内");
    require(inRange(config.minOverlap, 0.0, 1.0) && config.minOverlap > 0, "geometry.minOverlap 必须在 (0, 1] 内");
}

void validateStructure(const structureConfig& config) {
    require(config.ssimWindow >= 3 && config.ssimWindow % 2 == 1, "structure.ssimWindow 必须是不小于 3 的奇数");
    require(positive(config.ssimSigma), "structure.ssimSigma 必须为正");
    require(positive(config.ssimC1) && positive(config.ssimC2), "structure 的 SSIM 常数必须为正");
    require(config.maskErosion >= 1 && config.maskErosion % 2 == 1, "structure.maskErosion 必须是不小于 1 的奇数");
    require(inRange(config.minWindowValidFraction, 0.0, 1.0) && config.minWindowValidFraction > 0,
            "structure.minWindowValidFraction 必须在 (0, 1] 内");
    require(config.minWindowTexture >= 0, "structure.minWindowTexture 不能为负");
    require(config.minSpreadForGain >= 0, "structure.minSpreadForGain 不能为负");
    require(positive(config.minGain) && config.minGain <= config.maxGain, "structure 的增益范围不合法");
    require(config.maxOffset >= 0, "structure.maxOffset 不能为负");
    require(config.coarseWindowSpan >= 1 && config.coarseWindowSpan <= config.coarseWindowDivisions, "structure 的粗窗口尺寸不合法");
    require(config.fineWindowSpan >= 1 && config.fineWindowSpan <= config.fineWindowDivisions, "structure 的细窗口尺寸不合法");
    require(inRange(config.conflictWindowThreshold, -1.0, 1.0), "structure.conflictWindowThreshold 必须在 [-1, 1] 内");
    require(config.coarseScaleDivisor >= 1, "structure.coarseScaleDivisor 必须为正");
    require(config.minCoarseWindows >= 0, "structure.minCoarseWindows 不能为负");
    require(inRange(config.minOverlapForStatistics, 0.0, 1.0), "structure.minOverlapForStatistics 必须在 [0, 1] 内");
}

void validateFusion(const fusionConfig& config) {
    require(config.weightColor >= 0 && config.weightGradient >= 0 && config.weightLocal >= 0 && config.weightAligned >= 0,
            "fusion 的通道权重不能为负");
    const double weightSum = config.weightColor + config.weightGradient + config.weightLocal + config.weightAligned;
    require(std::fabs(weightSum - 1.0) <= 1e-6, "fusion 的通道权重总和必须为 1");
    require(config.colorRampLow < config.colorRampHigh, "fusion 的颜色校准区间不合法");
    require(config.gradientRampLow < config.gradientRampHigh, "fusion 的梯度校准区间不合法");
    require(positive(config.localFullRatio), "fusion.localFullRatio 必须为正");
    require(config.alignedRampLow < config.alignedRampHigh, "fusion 的对齐结构校准区间不合法");
    require(positive(config.exposureShiftScale), "fusion.exposureShiftScale 必须为正");
    require(inRange(config.exposureShiftFloor, 0.0, 1.0), "fusion.exposureShiftFloor 必须在 [0, 1] 内");
    require(positive(config.gradientActiveCellsFull), "fusion.gradientActiveCellsFull 必须为正");
    require(positive(config.sharpnessFloor), "fusion.sharpnessFloor 必须为正");
    require(positive(config.localInliersFull), "fusion.localInliersFull 必须为正");
    require(positive(config.localGridCellsFull), "fusion.localGridCellsFull 必须为正");
    require(positive(config.localInlierRatioFull), "fusion.localInlierRatioFull 必须为正");
    require(positive(config.alignedErrorScale), "fusion.alignedErrorScale 必须为正");
    require(inRange(config.minEvidenceWeight, 0.0, 1.0), "fusion.minEvidenceWeight 必须在 [0, 1] 内");
    require(inRange(config.mergeThreshold, 0.0, 1.0), "fusion.mergeThreshold 必须在 [0, 1] 内");
    require(inRange(config.structureConflictArea, 0.0, 1.0), "fusion.structureConflictArea 必须在 [0, 1] 内");
    require(inRange(config.structureConflictSeverity, -1.0, 1.0), "fusion.structureConflictSeverity 必须在 [-1, 1] 内");
    require(inRange(config.layoutConflictColor, 0.0, 1.0), "fusion.layoutConflictColor 必须在 [0, 1] 内");
    require(inRange(config.layoutConflictGradient, 0.0, 1.0), "fusion.layoutConflictGradient 必须在 [0, 1] 内");
    require(inRange(config.minLayoutEvidence, 0.0, 1.0), "fusion.minLayoutEvidence 必须在 [0, 1] 内");
}

void validateExecution(const executionConfig& config) {
    require(config.featureThreads >= 0, "execution.featureThreads 不能为负");
    require(config.pairThreads >= 0, "execution.pairThreads 不能为负");
    require(config.memoryBudgetBytes > 0, "execution.memoryBudgetBytes 必须为正");
    require(config.tilePhotos >= 1, "execution.tilePhotos 必须为正");
}

void validateRetrieval(const retrievalConfig& config) {
    require(config.timeNeighborsPerSide >= 0, "retrieval.timeNeighborsPerSide 不能为负");
    require(config.timeWindowSeconds >= 0, "retrieval.timeWindowSeconds 不能为负");
    require(config.layoutTopK >= 0, "retrieval.layoutTopK 不能为负");
    require(inRange(config.layoutMinColor, 0.0, 1.0), "retrieval.layoutMinColor 必须在 [0, 1] 内");
    require(inRange(config.layoutMinGradient, 0.0, 1.0), "retrieval.layoutMinGradient 必须在 [0, 1] 内");
    require(inRange(config.layoutBoundaryMargin, 0.0, 1.0), "retrieval.layoutBoundaryMargin 必须在 [0, 1] 内");
    require(inRange(config.layoutMinWeight, 0.0, 1.0), "retrieval.layoutMinWeight 必须在 [0, 1] 内");
    require(config.layoutExactPhotos >= 1, "retrieval.layoutExactPhotos 必须为正");
    require(config.vladTopK >= 0, "retrieval.vladTopK 不能为负");
    require(config.indexExactPhotos >= 1, "retrieval.indexExactPhotos 必须为正");
    require(config.pHashTopK >= 0, "retrieval.pHashTopK 不能为负");
    require(config.pHashMaxDistance >= 0 && config.pHashMaxDistance <= 128, "retrieval.pHashMaxDistance 必须在 [0, 128] 内");
    require(config.componentCompletionMaxPairs >= 0, "retrieval.componentCompletionMaxPairs 不能为负");
    require(positive(config.maxCandidateRatio) && config.maxCandidateRatio <= 1.0, "retrieval.maxCandidateRatio 必须在 (0, 1] 内");
    require(config.auditSampleMax >= 0, "retrieval.auditSampleMax 不能为负");
    require(config.auditPermille >= 0 && config.auditPermille <= 1000, "retrieval.auditPermille 必须在 [0, 1000] 内");
    require(config.maxExpansionRounds >= 0, "retrieval.maxExpansionRounds 不能为负");
    require(inRange(config.scoreBoundaryMargin, 0.0, 1.0), "retrieval.scoreBoundaryMargin 必须在 [0, 1] 内");
    require(config.minPhotosForCandidates >= 2, "retrieval.minPhotosForCandidates 必须不小于 2");
    require(config.featureWindow >= 1, "retrieval.featureWindow 必须为正");
    require(config.codebookVersion == kRetrievalCodebookVersion, "retrieval.codebookVersion 与当前词典资源不一致");
}

std::uint64_t mixRetrieval(std::uint64_t seed, const retrievalConfig& config) {
    seed = mixInt(seed, static_cast<std::int64_t>(config.mode));
    seed = mixInt(seed, config.timeNeighborsPerSide);
    seed = mixInt(seed, config.timeWindowSeconds);
    seed = mixInt(seed, config.layoutTopK);
    seed = mixDouble(seed, config.layoutMinColor);
    seed = mixDouble(seed, config.layoutMinGradient);
    seed = mixDouble(seed, config.layoutBoundaryMargin);
    seed = mixDouble(seed, config.layoutMinWeight);
    seed = mixInt(seed, config.layoutExactPhotos);
    seed = mixInt(seed, config.vladTopK);
    seed = mixInt(seed, config.vladMutualOnly ? 1 : 0);
    seed = mixInt(seed, config.indexExactPhotos);
    seed = mixInt(seed, config.pHashEnabled ? 1 : 0);
    seed = mixInt(seed, config.pHashTopK);
    seed = mixInt(seed, config.pHashMaxDistance);
    seed = mixInt(seed, config.componentCompletion ? 1 : 0);
    seed = mixInt(seed, config.componentCompletionMaxPairs);
    seed = mixDouble(seed, config.maxCandidateRatio);
    seed = mixInt(seed, config.auditSampleMax);
    seed = mixInt(seed, config.auditPermille);
    seed = mixInt(seed, config.maxExpansionRounds);
    seed = mixDouble(seed, config.scoreBoundaryMargin);
    seed = mixInt(seed, config.minPhotosForCandidates);
    seed = mixInt(seed, config.featureWindow);
    seed = fnv1a64(config.codebookVersion, seed);
    seed = fnv1a64(kRetrievalCodebookSha256, seed);
    seed = fnv1a64("vlad-hnsw-m16-efc200-v1", seed);
    return seed;
}

}  // namespace

void analysisConfig::validate() const {
    validatePreprocess(preprocess);
    validateFeature(feature);
    validateMatch(match);
    validateGeometry(geometry);
    validateStructure(structure);
    validateFusion(fusion);
    validateExecution(execution);
    validateRetrieval(retrieval);
}

std::string featureFingerprint(const analysisConfig& config) {
    std::uint64_t seed = fnv1a64(kFeatureVersion);
    seed = mixPreprocess(seed, config.preprocess);
    seed = mixFeature(seed, config.feature);
    return hex16(seed);
}

std::string evidenceFingerprint(const analysisConfig& config) {
    std::uint64_t seed = fnv1a64(featureFingerprint(config));
    seed = mixMatch(seed, config.match);
    seed = mixGeometry(seed, config.geometry);
    seed = mixStructure(seed, config.structure);
    return hex16(seed);
}

std::string configFingerprint(const analysisConfig& config) {
    std::uint64_t seed = fnv1a64(evidenceFingerprint(config));
    seed = fnv1a64(kAlgorithmVersion, seed);
    seed = mixFusion(seed, config.fusion);
    seed = mixExecution(seed, config.execution);
    return hex16(seed);
}

std::string retrievalFingerprint(const analysisConfig& config) {
    std::uint64_t seed = mixRetrieval(kFnvOffsetBasis, config.retrieval);
    return hex16(seed);
}

}  // namespace pickpick::similarity
