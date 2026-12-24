// version: 1.1
// author: wilbur
// decription: 按拍摄日串联特征提取、照片对比较、判定、聚类与分组

#include "similarityCore/similarityAnalyzer.h"

#include <algorithm>
#include <stdexcept>
#include <unordered_map>
#include <utility>

#include <opencv2/core.hpp>

#include "completeLinkage.h"
#include "dayPartitioner.h"
#include "decisionPolicy.h"
#include "groupAssembler.h"
#include "neighborRuntime.h"
#include "pairScheduler.h"
#include "similarityCore/version.h"

namespace pickpick::similarity {
namespace {

// 分析期间把 OpenCV 内部线程数固定为 1，避免与外层线程池重复占用核心
class openCvThreadGuard {
public:
    openCvThreadGuard() : previous_(cv::getNumThreads()) { cv::setNumThreads(1); }
    ~openCvThreadGuard() { cv::setNumThreads(previous_); }
    openCvThreadGuard(const openCvThreadGuard&) = delete;
    openCvThreadGuard& operator=(const openCvThreadGuard&) = delete;

private:
    int previous_;
};

void reportProgress(const progressCallback& progress, const analysisProgress& state) {
    if (progress) {
        progress(state);
    }
}

std::size_t pairCount(std::size_t photoCount) {
    return photoCount * (photoCount - 1) / 2;
}

}  // namespace

analysisResult analyze(const analysisRequest& request) {
    if (!request.source) {
        throw std::invalid_argument("analyze: imageSource 为空");
    }
    request.config.validate();
    if (request.cancel != nullptr && request.cancel->cancelled()) {
        throw analysisCancelled("分析已取消");
    }

    const openCvThreadGuard threadGuard;
    const std::vector<dayBatch> batches = partitionByDay(request.photos);

    analysisResult result;
    result.algorithmVersion = kAlgorithmVersion;
    result.featureFingerprint = featureFingerprint(request.config);
    result.evidenceFingerprint = evidenceFingerprint(request.config);
    result.configFingerprint = configFingerprint(request.config);
    result.retrievalFingerprint = retrievalFingerprint(request.config);

    auto matcherRuntime = std::make_shared<matcherRunState>(request.matcher, request.cancel);
    analysisProgress progress;
    progress.daysTotal = batches.size();
    progress.photosTotal = request.photos.size();
    for (const dayBatch& batch : batches) {
        progress.pairsTotal += pairCount(batch.photos.size());
    }
    reportProgress(request.progress, progress);

    for (const dayBatch& batch : batches) {
        dayAnalysis analysis =
            analyzeDayPairs(batch, *request.source, request.config, matcherRuntime.get(), request.cancel, request.progress, progress);
        std::vector<cluster> clusters;
        if (batch.dayKey.empty()) {
            clusters.resize(batch.photos.size());
            for (std::size_t index = 0; index < batch.photos.size(); ++index) {
                clusters[index].members.push_back(index);
            }
        } else {
            clusters = clusterByCompleteLinkage(analysis.pairs, batch.photos.size());
        }
        dayResult assembled = assembleDay(batch, clusters, analysis.pairs, analysis.summaries, analysis.failures);
        assembled.retrieval = analysis.retrieval;
        result.days.push_back(std::move(assembled));
        progress.daysDone += 1;
        reportProgress(request.progress, progress);
    }
    result.matcher = matcherRuntime->snapshot();
    return result;
}

std::vector<dayResult> rescore(const std::vector<photoAsset>& photos, const std::vector<pairRecord>& records, const analysisConfig& config) {
    config.validate();
    const std::vector<dayBatch> batches = partitionByDay(photos);

    std::unordered_map<PhotoId, std::pair<std::size_t, std::size_t>> location;
    for (std::size_t dayIndex = 0; dayIndex < batches.size(); ++dayIndex) {
        const std::vector<photoAsset>& dayPhotos = batches[dayIndex].photos;
        for (std::size_t index = 0; index < dayPhotos.size(); ++index) {
            location.emplace(dayPhotos[index].id, std::make_pair(dayIndex, index));
        }
    }

    std::vector<std::vector<pairRecord>> dayRecords(batches.size());
    for (std::size_t dayIndex = 0; dayIndex < batches.size(); ++dayIndex) {
        const std::size_t count = batches[dayIndex].photos.size();
        dayRecords[dayIndex].resize(batches[dayIndex].dayKey.empty() ? 0 : pairCount(count));
        for (pairRecord& record : dayRecords[dayIndex]) {
            record.evidence.available = false;
            record.evidence.failureReason = "缺少照片对记录";
            record.evidence.steps.preparation = stepState::failed;
            record.decision = decidePair(record.evidence, config);
        }
    }

    for (const pairRecord& record : records) {
        const auto first = location.find(record.first);
        const auto second = location.find(record.second);
        if (first == location.end() || second == location.end() || first->second.first != second->second.first) {
            continue;
        }
        const std::size_t dayIndex = first->second.first;
        if (batches[dayIndex].dayKey.empty()) {
            continue;
        }
        const std::size_t count = batches[dayIndex].photos.size();
        const std::size_t low = std::min(first->second.second, second->second.second);
        const std::size_t high = std::max(first->second.second, second->second.second);
        if (low == high) {
            continue;
        }
        pairRecord& target = dayRecords[dayIndex][pairIndex(low, high, count)];
        target = record;
        if (target.first > target.second) {
            std::swap(target.first, target.second);
        }
        if (target.decision.verdict != pairVerdict::skipped) {
            target.decision = decidePair(target.evidence, config);
        }
    }

    std::vector<dayResult> results;
    results.reserve(batches.size());
    for (std::size_t dayIndex = 0; dayIndex < batches.size(); ++dayIndex) {
        const dayBatch& batch = batches[dayIndex];
        std::vector<cluster> clusters;
        if (batch.dayKey.empty()) {
            clusters.resize(batch.photos.size());
            for (std::size_t index = 0; index < batch.photos.size(); ++index) {
                clusters[index].members.push_back(index);
            }
        } else {
            clusters = clusterByCompleteLinkage(dayRecords[dayIndex], batch.photos.size());
        }
        results.push_back(assembleDay(batch, clusters, dayRecords[dayIndex], {}, {}));
    }
    return results;
}

}  // namespace pickpick::similarity
