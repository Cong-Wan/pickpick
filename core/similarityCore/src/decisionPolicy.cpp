// version: 1.0
// author: wilbur
// decription: 自适应融合与照片对判定

#include "decisionPolicy.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <utility>
#include <vector>

namespace pickpick::similarity {
namespace {

double clamp01(double value) {
    return std::min(1.0, std::max(0.0, value));
}

double ramp(double value, double low, double high) {
    return clamp01((value - low) / (high - low));
}

channelValue makeChannel(bool available, double similarity, double reliability, double weight) {
    channelValue channel;
    channel.available = available;
    channel.similarity = similarity;
    channel.reliability = reliability;
    channel.weight = weight;
    return channel;
}

double colorReliability(const layoutEvidence& layout, const fusionConfig& fusion) {
    const double exposure = std::min(layout.firstQuality.exposureGood, layout.secondQuality.exposureGood);
    const double shift = std::fabs(layout.firstQuality.medianLuma - layout.secondQuality.medianLuma);
    return clamp01(exposure) * std::max(fusion.exposureShiftFloor, 1.0 - shift / fusion.exposureShiftScale);
}

double gradientReliability(const layoutEvidence& layout, const fusionConfig& fusion) {
    const double active = std::min(layout.firstQuality.activeCells, layout.secondQuality.activeCells);
    const double sharpness = std::min(layout.firstQuality.sharpness, layout.secondQuality.sharpness);
    return clamp01(active / fusion.gradientActiveCellsFull) * clamp01(sharpness / fusion.sharpnessFloor);
}

bool hasLayoutConflict(const layoutEvidence& layout, const fusionConfig& fusion) {
    if (!layout.available) {
        return false;
    }
    const double colorWeight = fusion.weightColor * colorReliability(layout, fusion);
    const double gradientWeight = fusion.weightGradient * gradientReliability(layout, fusion);
    if (colorWeight + gradientWeight < fusion.minLayoutEvidence) {
        return false;
    }
    return layout.colorSimilarity < fusion.layoutConflictColor && layout.gradientSimilarity < fusion.layoutConflictGradient;
}

void setVerdict(pairDecision& decision, pairVerdict verdict, pairReason reason) {
    decision.verdict = verdict;
    decision.reason = reason;
}

}  // namespace

bool hasIdenticalSource(const photoAsset& first, const photoAsset& second) {
    if (first.files.empty() || first.files.size() != second.files.size()) {
        return false;
    }
    std::vector<std::pair<bool, std::string>> left;
    std::vector<std::pair<bool, std::string>> right;
    left.reserve(first.files.size());
    right.reserve(second.files.size());
    for (const sourceFile& file : first.files) {
        if (file.contentDigest.empty()) {
            return false;
        }
        left.emplace_back(file.raw, file.contentDigest);
    }
    for (const sourceFile& file : second.files) {
        if (file.contentDigest.empty()) {
            return false;
        }
        right.emplace_back(file.raw, file.contentDigest);
    }
    std::sort(left.begin(), left.end());
    std::sort(right.begin(), right.end());
    return left == right;
}

pairDecision decidePair(const pairEvidence& evidence, const analysisConfig& config) {
    const fusionConfig& fusion = config.fusion;
    pairDecision decision;

    if (evidence.identicalSource) {
        decision.score = 1.0;
        decision.evidenceWeight = 1.0;
        setVerdict(decision, pairVerdict::similar, pairReason::identicalSource);
        return decision;
    }
    if (!evidence.available) {
        setVerdict(decision, pairVerdict::unavailable,
                   evidence.steps.preparation == stepState::failed ? pairReason::sourceUnavailable : pairReason::computeFailed);
        return decision;
    }

    const layoutEvidence& layout = evidence.layout;
    const geometryEvidence& geometry = evidence.geometry;
    const structureEvidence& structure = evidence.structure;
    const bool hasModel = geometry.status == geometryStatus::modelFound;

    decision.color = makeChannel(layout.available, ramp(layout.colorSimilarity, fusion.colorRampLow, fusion.colorRampHigh),
                                 layout.available ? colorReliability(layout, fusion) : 0.0, fusion.weightColor);
    decision.gradient = makeChannel(layout.available, ramp(layout.gradientSimilarity, fusion.gradientRampLow, fusion.gradientRampHigh),
                                    layout.available ? gradientReliability(layout, fusion) : 0.0, fusion.weightGradient);

    const double keypointTotal = static_cast<double>(std::max(1, geometry.keypointsFirst + geometry.keypointsSecond));
    const double localRatio = 2.0 * geometry.inliers / keypointTotal;
    const double localReliability = clamp01(geometry.inliers / fusion.localInliersFull) * clamp01(geometry.gridCells / fusion.localGridCellsFull) *
                                    clamp01(geometry.inlierRatio / fusion.localInlierRatioFull);
    decision.local = makeChannel(hasModel, std::sqrt(clamp01(localRatio / fusion.localFullRatio)), hasModel ? localReliability : 0.0,
                                 fusion.weightLocal);

    // 粗尺度整体 SSIM 对小位移、噪声和虚焦不敏感；粗尺度不可用时退回配准尺度
    const double alignedSimilarity = structure.coarseMeanSsim >= 0 ? structure.coarseMeanSsim : structure.meanSsim;
    const double alignedReliability = clamp01(structure.overlap) * clamp01(1.0 - geometry.medianError / fusion.alignedErrorScale);
    decision.aligned = makeChannel(structure.available, ramp(alignedSimilarity, fusion.alignedRampLow, fusion.alignedRampHigh),
                                   structure.available ? alignedReliability : 0.0, fusion.weightAligned);

    double weightSum = 0;
    double weighted = 0;
    for (const channelValue* channel : {&decision.color, &decision.gradient, &decision.local, &decision.aligned}) {
        if (channel->available) {
            weightSum += channel->weight * channel->reliability;
            weighted += channel->weight * channel->reliability * channel->similarity;
        }
    }
    decision.evidenceWeight = weightSum;
    decision.score = weightSum > 1e-9 ? weighted / weightSum : 0.0;

    if (hasModel && (geometry.failure == geometryFailure::scaleOutOfRange || geometry.failure == geometryFailure::rotationOutOfRange)) {
        setVerdict(decision, pairVerdict::different, pairReason::transformOutOfRange);
        return decision;
    }
    if (structure.available && structure.overlap < config.geometry.minOverlap) {
        setVerdict(decision, pairVerdict::different, pairReason::insufficientCoverage);
        return decision;
    }
    if (structure.available && structure.coarseWindows < config.structure.minCoarseWindows) {
        setVerdict(decision, pairVerdict::uncertain, pairReason::insufficientOverlapDetail);
        return decision;
    }
    // 大范围结构冲突：粗尺度下大面积连续变化，或存在整块与对方无关的内容
    const bool solidUnrelatedBlock = structure.minCoarseSsim < fusion.structureConflictSeverity &&
                                     structure.coarseMinSsim < fusion.structureConflictSeverity;
    if (structure.available && (structure.coarseChangedArea >= fusion.structureConflictArea || solidUnrelatedBlock)) {
        setVerdict(decision, pairVerdict::different, pairReason::localStructureConflict);
        return decision;
    }
    if (!hasModel) {
        if (hasLayoutConflict(layout, fusion)) {
            setVerdict(decision, pairVerdict::different, pairReason::layoutConflict);
        } else {
            setVerdict(decision, pairVerdict::uncertain, pairReason::insufficientMatches);
        }
        return decision;
    }
    switch (geometry.failure) {
        case geometryFailure::fewInliers:
            setVerdict(decision, pairVerdict::uncertain, pairReason::insufficientMatches);
            return decision;
        case geometryFailure::lowInlierRatio:
        case geometryFailure::largeResidual:
            setVerdict(decision, pairVerdict::uncertain, pairReason::unstableGeometry);
            return decision;
        case geometryFailure::concentratedInliers:
            setVerdict(decision, pairVerdict::uncertain, pairReason::concentratedKeypoints);
            return decision;
        default:
            break;
    }
    if (!structure.available) {
        setVerdict(decision, pairVerdict::uncertain, pairReason::insufficientOverlapDetail);
        return decision;
    }
    if (decision.evidenceWeight < fusion.minEvidenceWeight) {
        setVerdict(decision, pairVerdict::uncertain, pairReason::insufficientEvidence);
        return decision;
    }
    setVerdict(decision, decision.score >= fusion.mergeThreshold ? pairVerdict::similar : pairVerdict::different, pairReason::fusedScore);
    return decision;
}

}  // namespace pickpick::similarity
