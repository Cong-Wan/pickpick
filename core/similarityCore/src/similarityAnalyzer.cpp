// version: 1.2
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
            clusters = clusterByCompleteLinkageSparse(analysis.pairs, analysis.pairSlots, batch.photos.size());
        }
        dayResult assembled = assembleDaySparse(batch, clusters, analysis.pairs, analysis.pairSlots, analysis.summaries, analysis.failures);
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

    struct pendingRecord {
        std::size_t slot = 0;
        std::size_t order = 0;
        pairRecord record;
    };
    std::vector<std::vector<pendingRecord>> dayRecords(batches.size());
    std::size_t order = 0;
    for (const pairRecord& input : records) {
        pairRecord record = input;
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
        if (record.first > record.second) {
            std::swap(record.first, record.second);
        }
        if (record.decision.verdict == pairVerdict::skipped) {
            continue;
        }
        record.decision = decidePair(record.evidence, config);
        dayRecords[dayIndex].push_back(pendingRecord{pairIndex(low, high, count), order++, std::move(record)});
    }

    const char* modeName = config.retrieval.mode == retrievalMode::hybrid
                               ? "hybrid"
                               : (config.retrieval.mode == retrievalMode::timeLayout ? "timeLayout" : "full");
    std::vector<dayResult> results;
    results.reserve(batches.size());
    for (std::size_t dayIndex = 0; dayIndex < batches.size(); ++dayIndex) {
        const dayBatch& batch = batches[dayIndex];
        std::vector<pairRecord> dayPairs;
        std::vector<std::size_t> daySlots;
        std::vector<pendingRecord>& pending = dayRecords[dayIndex];
        std::sort(pending.begin(), pending.end(), [](const pendingRecord& left, const pendingRecord& right) {
            if (left.slot != right.slot) {
                return left.slot < right.slot;
            }
            return left.order < right.order;
        });
        for (std::size_t index = 0; index < pending.size(); ++index) {
            const bool replaced = index + 1 < pending.size() && pending[index + 1].slot == pending[index].slot;
            if (replaced) {
                continue;
            }
            daySlots.push_back(pending[index].slot);
            dayPairs.push_back(std::move(pending[index].record));
        }
        std::vector<cluster> clusters;
        if (batch.dayKey.empty()) {
            clusters.resize(batch.photos.size());
            for (std::size_t index = 0; index < batch.photos.size(); ++index) {
                clusters[index].members.push_back(index);
            }
        } else {
            clusters = clusterByCompleteLinkageSparse(dayPairs, daySlots, batch.photos.size());
        }
        dayResult assembled = assembleDaySparse(batch, clusters, dayPairs, daySlots, {}, {});
        const std::size_t total = batch.dayKey.empty() ? 0 : pairCount(batch.photos.size());
        assembled.retrieval.mode = modeName;
        assembled.retrieval.totalPairs = total;
        assembled.retrieval.comparedPairs = dayPairs.size();
        assembled.retrieval.skippedPairs = total - dayPairs.size();
        results.push_back(std::move(assembled));
    }
    return results;
}

}  // namespace pickpick::similarity
