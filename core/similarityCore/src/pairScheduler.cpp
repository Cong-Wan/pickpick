// version: 1.2
// author: wilbur
// decription: 照片对矩阵的分块调度、特征缓存与并行比较

#include "pairScheduler.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <list>
#include <memory>
#include <mutex>
#include <numeric>
#include <unordered_map>
#include <utility>

#include <opencv2/features2d.hpp>

#include "candidatePlanner.h"
#include "completeLinkage.h"
#include "decisionPolicy.h"
#include "imagePreprocessor.h"
#include "pairEvaluator.h"
#include "parallelFor.h"
#include "photoFeatures.h"
#include "retrievalSignature.h"

namespace pickpick::similarity {
namespace {

struct extractedFeatures {
    bool ok = false;
    std::string error;
    std::shared_ptr<const photoFeatures> features;
    photoSummary summary;
};

extractedFeatures extractOne(const photoAsset& asset, imageSource& source, const analysisConfig& config) {
    extractedFeatures result;
    result.summary.photoId = asset.id;
    try {
        preparedFrame prepared = prepareFrame(asset, source, config.preprocess);
        if (!prepared.ok) {
            result.error = prepared.error;
            return result;
        }
        auto features = std::make_shared<photoFeatures>(extractFeatures(asset.id, prepared.frame, config.feature));
        result.summary.analyzed = true;
        result.summary.usedSource = prepared.frame.usedSource;
        result.summary.sourceWidth = prepared.frame.sourceSize.width;
        result.summary.sourceHeight = prepared.frame.sourceSize.height;
        result.summary.keypoints = static_cast<int>(features->local.count());
        result.summary.weakKeypoints = static_cast<int>(features->localWeak.count());
        result.summary.quality = features->global.quality;
        result.features = std::move(features);
        result.ok = true;
    } catch (const std::exception& error) {
        result.error = error.what();
    }
    return result;
}

// 按字节预算保留特征；超出预算时淘汰最久未用的条目。调用方持有的 shared_ptr 不受淘汰影响。
class featureStore {
public:
    explicit featureStore(std::size_t budgetBytes) : budget_(budgetBytes) {}

    std::shared_ptr<const photoFeatures> find(const PhotoId& id) {
        auto found = index_.find(id);
        if (found == index_.end()) {
            return nullptr;
        }
        lru_.splice(lru_.begin(), lru_, found->second);
        return found->second->features;
    }

    void insert(const PhotoId& id, std::shared_ptr<const photoFeatures> features) {
        auto found = index_.find(id);
        if (found != index_.end()) {
            bytes_ -= found->second->bytes;
            lru_.erase(found->second);
            index_.erase(found);
        }
        const std::size_t bytes = features->memoryBytes();
        lru_.push_front(entry{id, std::move(features), bytes});
        index_[id] = lru_.begin();
        bytes_ += bytes;
        while (bytes_ > budget_ && lru_.size() > 1) {
            const entry& back = lru_.back();
            bytes_ -= back.bytes;
            index_.erase(back.id);
            lru_.pop_back();
        }
    }

private:
    struct entry {
        PhotoId id;
        std::shared_ptr<const photoFeatures> features;
        std::size_t bytes;
    };

    std::size_t budget_;
    std::size_t bytes_ = 0;
    std::list<entry> lru_;
    std::unordered_map<PhotoId, std::list<entry>::iterator> index_;
};

class progressReporter {
public:
    progressReporter(const progressCallback& callback, analysisProgress& state) : callback_(callback), state_(state) {}

    void addPhotos(std::size_t count) {
        std::lock_guard<std::mutex> lock(mutex_);
        state_.photosDone += count;
        report();
    }

    void addPairs(std::size_t count) {
        std::lock_guard<std::mutex> lock(mutex_);
        state_.pairsDone += count;
        report();
    }

    void addComparedPairs(std::size_t count) {
        std::lock_guard<std::mutex> lock(mutex_);
        state_.pairsDone += count;
        state_.comparedPairsDone += count;
        report();
    }

    void setComparedTotal(std::size_t total) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (total > state_.comparedPairsTotal) {
            state_.comparedPairsTotal = total;
        }
        report();
    }

    void completeCompared(std::size_t total, std::size_t skipped) {
        std::lock_guard<std::mutex> lock(mutex_);
        state_.comparedPairsTotal = total;
        state_.comparedPairsDone = total;
        state_.skippedPairs = skipped;
        report();
    }

private:
    void report() {
        if (callback_) {
            callback_(state_);
        }
    }

    const progressCallback& callback_;
    analysisProgress& state_;
    std::mutex mutex_;
};

void checkCancelled(const cancelToken* cancel) {
    if (cancel != nullptr && cancel->cancelled()) {
        throw analysisCancelled("分析已取消");
    }
}

// 估计单张照片特征的字节数上界，用于由内存预算确定分块边长
std::size_t estimateFeatureBytes(const analysisConfig& config) {
    const std::size_t local = static_cast<std::size_t>(config.feature.maxKeypoints) * (128 * sizeof(float) + sizeof(cv::KeyPoint));
    const double registerPixels = 0.4 * config.preprocess.registerLongEdge * config.preprocess.registerLongEdge;
    return local + static_cast<std::size_t>(registerPixels) + 64 * 1024;
}

std::size_t tileSize(const analysisConfig& config) {
    const std::size_t perTile = std::max<std::size_t>(1, config.execution.memoryBudgetBytes / (2 * estimateFeatureBytes(config)));
    return std::min<std::size_t>(perTile, static_cast<std::size_t>(config.execution.tilePhotos));
}

void fillPairRecord(pairRecord& record, const photoAsset& left, const photoAsset& right, const photoFeatures* leftFeatures,
                    const photoFeatures* rightFeatures, const std::string& leftError, const std::string& rightError,
                    const analysisConfig& config, const std::string& fingerprint, matcherRunState* matcherRuntime) {
    const bool swapped = right.id < left.id;
    const photoAsset& first = swapped ? right : left;
    const photoAsset& second = swapped ? left : right;
    const photoFeatures* firstFeatures = swapped ? rightFeatures : leftFeatures;
    const photoFeatures* secondFeatures = swapped ? leftFeatures : rightFeatures;
    const std::string& firstError = swapped ? rightError : leftError;
    const std::string& secondError = swapped ? leftError : rightError;

    record = pairRecord{};
    record.first = first.id;
    record.second = second.id;
    record.evidenceFingerprint = fingerprint;

    if (hasIdenticalSource(first, second)) {
        record.evidence.identicalSource = true;
    } else if (firstFeatures == nullptr || secondFeatures == nullptr) {
        const std::string& error = firstFeatures == nullptr ? firstError : secondError;
        record.evidence.failureReason = error.empty() ? "图像来源不可用" : error;
        record.evidence.steps.preparation = stepState::failed;
    } else {
        record.evidence = evaluatePair(*firstFeatures, *secondFeatures, config, matcherRuntime);
        record.evidence.steps.preparation = stepState::done;
    }
    record.decision = decidePair(record.evidence, config);
}

}  // namespace

dayAnalysis analyzeDayPairsCandidate(const dayBatch& batch, imageSource& source, const analysisConfig& config,
                                     matcherRunState* matcherRuntime, const cancelToken* cancel,
                                     const progressCallback& progress, analysisProgress& progressState);

dayAnalysis analyzeDayPairs(const dayBatch& batch, imageSource& source, const analysisConfig& config, matcherRunState* matcherRuntime,
                            const cancelToken* cancel, const progressCallback& progress, analysisProgress& progressState) {
    const std::size_t count = batch.photos.size();
    dayAnalysis analysis;
    analysis.summaries.resize(count);
    if (batch.dayKey.empty()) {
        // 日期未知的照片全部进入正常组，不做照片对比较
        for (std::size_t index = 0; index < count; ++index) {
            analysis.summaries[index].photoId = batch.photos[index].id;
        }
        return analysis;
    }
    if (config.retrieval.mode != retrievalMode::full) {
        return analyzeDayPairsCandidate(batch, source, config, matcherRuntime, cancel, progress, progressState);
    }
    analysis.pairs.resize(count * (count - 1) / 2);

    std::vector<std::string> errors(count);
    std::vector<char> visited(count, 0);
    featureStore store(config.execution.memoryBudgetBytes);
    progressReporter reporter(progress, progressState);
    const std::size_t tile = tileSize(config);
    const unsigned featureThreads = resolveThreads(config.execution.featureThreads);
    const unsigned pairThreads = resolveThreads(config.execution.pairThreads);
    const std::string fingerprint = evidenceFingerprint(config);
    const std::size_t progressStep = 64;

    struct missingPhoto {
        std::size_t index = 0;
        bool firstVisit = false;
    };

    std::vector<std::shared_ptr<const photoFeatures>> pinned(count);
    std::vector<std::size_t> needed;
    std::vector<missingPhoto> missing;
    std::vector<std::pair<std::size_t, std::size_t>> pairs;

    for (std::size_t rowStart = 0; rowStart < count; rowStart += tile) {
        const std::size_t rowEnd = std::min(count, rowStart + tile);
        for (std::size_t columnStart = rowStart; columnStart < count; columnStart += tile) {
            const std::size_t columnEnd = std::min(count, columnStart + tile);
            checkCancelled(cancel);

            needed.clear();
            missing.clear();
            for (std::size_t index = rowStart; index < rowEnd; ++index) {
                needed.push_back(index);
            }
            if (columnStart != rowStart) {
                for (std::size_t index = columnStart; index < columnEnd; ++index) {
                    needed.push_back(index);
                }
            }
            for (std::size_t index : needed) {
                pinned[index].reset();
                if (!errors[index].empty()) {
                    continue;
                }
                const bool firstVisit = !visited[index];
                if (visited[index]) {
                    pinned[index] = store.find(batch.photos[index].id);
                }
                if (firstVisit || !pinned[index]) {
                    missing.push_back(missingPhoto{index, firstVisit});
                }
            }

            std::vector<extractedFeatures> extracted(missing.size());
            parallelFor(missing.size(), featureThreads, [&](std::size_t slot) {
                checkCancelled(cancel);
                const missingPhoto item = missing[slot];
                extracted[slot] = extractOne(batch.photos[item.index], source, config);
                if (item.firstVisit) {
                    reporter.addPhotos(1);
                }
            });

            for (std::size_t slot = 0; slot < missing.size(); ++slot) {
                const std::size_t index = missing[slot].index;
                extractedFeatures& item = extracted[slot];
                if (!visited[index]) {
                    visited[index] = 1;
                    analysis.summaries[index] = item.summary;
                    if (!item.ok) {
                        errors[index] = item.error;
                        analysis.failures.push_back(failedPhoto{batch.photos[index].id, item.error});
                    }
                }
                if (item.ok) {
                    store.insert(batch.photos[index].id, item.features);
                    pinned[index] = std::move(item.features);
                }
            }
            for (std::size_t index : needed) {
                if (visited[index] && errors[index].empty() && !pinned[index]) {
                    extractedFeatures again = extractOne(batch.photos[index], source, config);
                    if (again.ok) {
                        store.insert(batch.photos[index].id, again.features);
                        pinned[index] = std::move(again.features);
                    } else {
                        errors[index] = again.error;
                        analysis.failures.push_back(failedPhoto{batch.photos[index].id, again.error});
                    }
                }
            }

            pairs.clear();
            if (columnStart == rowStart) {
                for (std::size_t first = rowStart; first < rowEnd; ++first) {
                    for (std::size_t second = first + 1; second < rowEnd; ++second) {
                        pairs.emplace_back(first, second);
                    }
                }
            } else {
                for (std::size_t first = rowStart; first < rowEnd; ++first) {
                    for (std::size_t second = columnStart; second < columnEnd; ++second) {
                        pairs.emplace_back(first, second);
                    }
                }
            }

            std::atomic<std::size_t> finished{0};
            parallelFor(pairs.size(), pairThreads, [&](std::size_t slot) {
                checkCancelled(cancel);
                const std::size_t first = pairs[slot].first;
                const std::size_t second = pairs[slot].second;
                fillPairRecord(analysis.pairs[pairIndex(first, second, count)], batch.photos[first], batch.photos[second],
                               pinned[first].get(), pinned[second].get(), errors[first], errors[second], config, fingerprint, matcherRuntime);
                const std::size_t done = finished.fetch_add(1, std::memory_order_relaxed) + 1;
                if (done % progressStep == 0) {
                    reporter.addPairs(progressStep);
                }
            });
            reporter.addPairs(finished.load() % progressStep);

            for (std::size_t index : needed) {
                pinned[index].reset();
            }
        }
    }
    analysis.retrieval.mode = "full";
    analysis.retrieval.totalPairs = analysis.pairs.size();
    analysis.retrieval.comparedPairs = analysis.pairs.size();
    analysis.pairSlots.resize(analysis.pairs.size());
    for (std::size_t index = 0; index < analysis.pairSlots.size(); ++index) {
        analysis.pairSlots[index] = index;
    }
    return analysis;
}

dayAnalysis analyzeDayPairsCandidate(const dayBatch& batch, imageSource& source, const analysisConfig& config,
                                     matcherRunState* matcherRuntime, const cancelToken* cancel,
                                     const progressCallback& progress, analysisProgress& progressState) {
    const std::size_t count = batch.photos.size();
    const std::size_t totalPairs = count * (count - 1) / 2;
    dayAnalysis analysis;
    analysis.summaries.resize(count);
    const std::string fingerprint = evidenceFingerprint(config);
    const retrievalConfig& retrieval = config.retrieval;
    analysis.retrieval.mode = retrieval.mode == retrievalMode::hybrid ? "hybrid" : "timeLayout";
    analysis.retrieval.totalPairs = totalPairs;
    progressReporter reporter(progress, progressState);
    const unsigned featureThreads = resolveThreads(config.execution.featureThreads);
    const unsigned pairThreads = resolveThreads(config.execution.pairThreads);
    const std::size_t progressStep = 64;

    const bool layoutActive = retrieval.layoutTopK > 0 || (retrieval.layoutMinColor < 1.0 && retrieval.layoutMinGradient < 1.0);
    const std::size_t cacheBudget =
        layoutActive ? config.execution.memoryBudgetBytes : std::max<std::size_t>(1, config.execution.memoryBudgetBytes / 2);
    std::vector<std::shared_ptr<const photoFeatures>> pinnedFeatures;
    if (layoutActive) {
        pinnedFeatures.resize(count);
    }
    featureStore featureCache(cacheBudget);
    std::mutex featureMutex;
    std::vector<std::string> errors(count);
    std::vector<retrievalSignature> signatures(count);
    std::vector<char> failed(count, 0);
    std::vector<const photoFeatures*> featurePointers(count, nullptr);
    std::vector<char> compared(totalPairs, 0);
    std::vector<std::pair<std::size_t, std::size_t>> comparedPairs;
    std::vector<pairRecord> comparedRecords;
    std::vector<std::size_t> comparedSlots;
    std::size_t countedPairs = 0;

    struct fetchedFeature {
        std::shared_ptr<const photoFeatures> features;
        std::string error;
    };
    auto fetchFeature = [&](std::size_t index) -> fetchedFeature {
        if (layoutActive) {
            if (failed[index] != 0) {
                return {nullptr, errors[index]};
            }
            return {pinnedFeatures[index], {}};
        }
        {
            std::lock_guard<std::mutex> lock(featureMutex);
            if (failed[index] != 0) {
                return {nullptr, errors[index]};
            }
            if (auto found = featureCache.find(batch.photos[index].id)) {
                return {found, {}};
            }
        }
        extractedFeatures again = extractOne(batch.photos[index], source, config);
        if (again.ok) {
            std::lock_guard<std::mutex> lock(featureMutex);
            featureCache.insert(batch.photos[index].id, again.features);
            return {again.features, {}};
        }
        std::lock_guard<std::mutex> lock(featureMutex);
        if (failed[index] == 0) {
            failed[index] = 1;
            errors[index] = again.error;
            analysis.failures.push_back(failedPhoto{batch.photos[index].id, again.error});
        }
        return {nullptr, errors[index]};
    };

    auto compareList = [&](const std::vector<std::pair<std::size_t, std::size_t>>& list, bool fullProgress)
        -> std::pair<std::size_t, std::size_t> {
        std::vector<std::pair<std::size_t, std::size_t>> todo;
        std::vector<std::size_t> targetIndices;
        todo.reserve(list.size());
        targetIndices.reserve(list.size());
        const std::size_t firstRecord = comparedRecords.size();
        for (const auto& [left, right] : list) {
            const std::size_t slot = pairIndex(left, right, count);
            if (compared[slot] != 0) {
                continue;
            }
            compared[slot] = 1;
            comparedPairs.emplace_back(left, right);
            comparedSlots.push_back(slot);
            targetIndices.push_back(comparedRecords.size());
            comparedRecords.emplace_back();
            todo.emplace_back(left, right);
        }
        if (todo.empty()) {
            return {firstRecord, 0};
        }
        std::atomic<std::size_t> finished{0};
        parallelFor(todo.size(), pairThreads, [&](std::size_t slot) {
            checkCancelled(cancel);
            const auto [left, right] = todo[slot];
            const fetchedFeature leftFeature = fetchFeature(left);
            const fetchedFeature rightFeature = fetchFeature(right);
            fillPairRecord(comparedRecords[targetIndices[slot]], batch.photos[left], batch.photos[right], leftFeature.features.get(),
                           rightFeature.features.get(), leftFeature.error, rightFeature.error, config, fingerprint, matcherRuntime);
            const std::size_t done = finished.fetch_add(1, std::memory_order_relaxed) + 1;
            if (!fullProgress && done % progressStep == 0) {
                reporter.addComparedPairs(progressStep);
            }
        });
        if (!fullProgress) {
            const std::size_t remainder = finished.load() % progressStep;
            if (remainder != 0) {
                reporter.addComparedPairs(remainder);
            }
        }
        countedPairs += todo.size();
        return {firstRecord, todo.size()};
    };

    const std::size_t windowSize = std::max<std::size_t>(1, static_cast<std::size_t>(std::max(1, retrieval.featureWindow)));
    auto extractRange = [&](std::size_t windowStart, std::size_t windowEnd) {
        if (windowStart >= windowEnd) {
            return;
        }
        checkCancelled(cancel);
        const std::size_t windowCount = windowEnd - windowStart;
        std::vector<extractedFeatures> windowExtracted(windowCount);
        std::vector<retrievalSignature> windowSignatures(windowCount);
        parallelFor(windowCount, featureThreads, [&](std::size_t slot) {
            checkCancelled(cancel);
            const std::size_t index = windowStart + slot;
            windowExtracted[slot] = extractOne(batch.photos[index], source, config);
            if (windowExtracted[slot].ok) {
                windowSignatures[slot] = buildRetrievalSignature(*windowExtracted[slot].features);
            }
            reporter.addPhotos(1);
        });
        for (std::size_t slot = 0; slot < windowCount; ++slot) {
            const std::size_t index = windowStart + slot;
            analysis.summaries[index] = windowExtracted[slot].summary;
            if (!windowExtracted[slot].ok) {
                errors[index] = windowExtracted[slot].error;
                failed[index] = 1;
                analysis.failures.push_back(failedPhoto{batch.photos[index].id, errors[index]});
            } else {
                if (layoutActive) {
                    pinnedFeatures[index] = windowExtracted[slot].features;
                    featurePointers[index] = pinnedFeatures[index].get();
                } else {
                    featureCache.insert(batch.photos[index].id, windowExtracted[slot].features);
                }
                signatures[index] = std::move(windowSignatures[slot]);
            }
        }
    };
    const std::size_t firstWindowSize = std::max<std::size_t>(1, windowSize / 2);
    const std::size_t firstWindowEnd = std::min(count, firstWindowSize);
    extractRange(0, firstWindowEnd);
    {
        std::vector<std::pair<std::size_t, std::size_t>> earlyTimePairs;
        for (std::size_t right = 0; right < firstWindowEnd; ++right) {
            if (failed[right] != 0) {
                continue;
            }
            for (int step = 1; step <= retrieval.timeNeighborsPerSide; ++step) {
                if (right < static_cast<std::size_t>(step)) {
                    break;
                }
                const std::size_t left = right - static_cast<std::size_t>(step);
                if (failed[left] != 0) {
                    continue;
                }
                if (!isTimeNeighborPair(batch, left, right, config)) {
                    continue;
                }
                if (compared[pairIndex(left, right, count)] == 0) {
                    earlyTimePairs.emplace_back(left, right);
                }
            }
        }
        compareList(earlyTimePairs, false);
    }
    for (std::size_t windowStart = firstWindowEnd; windowStart < count; windowStart += windowSize) {
        extractRange(windowStart, std::min(count, windowStart + windowSize));
    }

    std::vector<const retrievalSignature*> signaturePointers(count, nullptr);
    for (std::size_t index = 0; index < count; ++index) {
        if (failed[index] == 0 && analysis.summaries[index].analyzed) {
            signaturePointers[index] = &signatures[index];
        }
    }

    candidatePlan plan = buildCandidatePlan(batch, featurePointers, signaturePointers, failed, config);
    analysis.retrieval.candidatePairs = plan.candidatePairs;
    analysis.retrieval.timePairs = plan.timePairs;
    analysis.retrieval.layoutPairs = plan.layoutPairs;
    analysis.retrieval.vladPairs = plan.vladPairs;
    analysis.retrieval.pHashPairs = plan.pHashPairs;
    analysis.retrieval.indexMode = plan.indexMode;
    analysis.retrieval.indexVersion = plan.indexVersion;

    auto finishFull = [&](const std::string& reason) {
        std::vector<std::pair<std::size_t, std::size_t>> allPairs;
        allPairs.reserve(totalPairs);
        for (std::size_t left = 0; left < count; ++left) {
            for (std::size_t right = left + 1; right < count; ++right) {
                allPairs.emplace_back(left, right);
            }
        }
        std::vector<pairRecord> full(totalPairs);
        parallelFor(allPairs.size(), pairThreads, [&](std::size_t slot) {
            checkCancelled(cancel);
            const auto [left, right] = allPairs[slot];
            const fetchedFeature leftFeature = fetchFeature(left);
            const fetchedFeature rightFeature = fetchFeature(right);
            fillPairRecord(full[pairIndex(left, right, count)], batch.photos[left], batch.photos[right], leftFeature.features.get(),
                           rightFeature.features.get(), leftFeature.error, rightFeature.error, config, fingerprint, matcherRuntime);
        });
        analysis.pairs = std::move(full);
        analysis.pairSlots.resize(totalPairs);
        for (std::size_t index = 0; index < totalPairs; ++index) {
            analysis.pairSlots[index] = index;
        }
        if (countedPairs < totalPairs) {
            reporter.addPairs(totalPairs - countedPairs);
        }
        reporter.completeCompared(totalPairs, 0);
        countedPairs = totalPairs;
        analysis.retrieval.mode = "full";
        analysis.retrieval.fallbackReason = reason;
        analysis.retrieval.comparedPairs = totalPairs;
        analysis.retrieval.skippedPairs = 0;
        analysis.retrieval.candidatePairs = totalPairs;
    };

    if (plan.fallback) {
        finishFull(plan.fallbackReason.empty() ? "candidatePlanFallback" : plan.fallbackReason);
        return analysis;
    }

    std::size_t planUncompared = 0;
    for (const auto& [left, right] : plan.pairs) {
        if (compared[pairIndex(left, right, count)] == 0) {
            ++planUncompared;
        }
    }
    reporter.setComparedTotal(comparedPairs.size() + planUncompared);
    compareList(plan.pairs, false);

    completionOutcome completion =
        buildComponentCompletion(count, comparedRecords, comparedPairs, compared, failed, totalPairs, config);
    if (completion.budgetExceeded) {
        finishFull("componentCompletionBudgetExceeded");
        return analysis;
    }
    if (!completion.pairs.empty()) {
        reporter.setComparedTotal(comparedPairs.size() + completion.pairs.size());
        compareList(completion.pairs, false);
        analysis.retrieval.componentCompletionPairs = completion.added;
    }

    std::vector<PhotoId> orderedIds;
    orderedIds.reserve(count);
    for (const photoAsset& photo : batch.photos) {
        orderedIds.push_back(photo.id);
    }
    const std::vector<std::pair<std::size_t, std::size_t>> audit =
        selectAuditPairs(count, orderedIds, compared, config);
    bool auditHit = false;
    if (!audit.empty()) {
        reporter.setComparedTotal(comparedPairs.size() + audit.size());
        const auto [auditRecordStart, auditAdded] = compareList(audit, false);
        analysis.retrieval.auditPairs = audit.size();
        for (std::size_t index = 0; index < auditAdded; ++index) {
            if (comparedRecords[auditRecordStart + index].decision.verdict == pairVerdict::similar) {
                auditHit = true;
                break;
            }
        }
    }
    const double allowed = retrieval.maxCandidateRatio * static_cast<double>(totalPairs);
    if (auditHit) {
        finishFull("auditHit");
        return analysis;
    }
    if (countedPairs > allowed) {
        finishFull("candidateRatioExceededAfterExpansion");
        return analysis;
    }

    const std::size_t comparedCount = comparedPairs.size();
    const std::size_t skipped = totalPairs - comparedCount;
    std::vector<std::size_t> order(comparedCount);
    for (std::size_t index = 0; index < comparedCount; ++index) {
        order[index] = index;
    }
    std::sort(order.begin(), order.end(), [&](std::size_t left, std::size_t right) {
        return comparedSlots[left] < comparedSlots[right];
    });
    analysis.pairs.resize(comparedCount);
    analysis.pairSlots.resize(comparedCount);
    for (std::size_t position = 0; position < comparedCount; ++position) {
        const std::size_t sourceIndex = order[position];
        analysis.pairs[position] = std::move(comparedRecords[sourceIndex]);
        analysis.pairSlots[position] = comparedSlots[sourceIndex];
    }
    if (skipped > 0) {
        reporter.addPairs(skipped);
    }
    reporter.completeCompared(comparedCount, skipped);
    analysis.retrieval.comparedPairs = comparedCount;
    analysis.retrieval.skippedPairs = skipped;
    return analysis;
}

}  // namespace pickpick::similarity
