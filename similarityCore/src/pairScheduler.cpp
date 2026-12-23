// version: 1.0
// author: wilbur
// decription: 照片对矩阵的分块调度、特征缓存与并行比较

#include "pairScheduler.h"

#include <algorithm>
#include <atomic>
#include <list>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <utility>

#include <opencv2/features2d.hpp>

#include "completeLinkage.h"
#include "decisionPolicy.h"
#include "imagePreprocessor.h"
#include "pairEvaluator.h"
#include "parallelFor.h"
#include "photoFeatures.h"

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
                    const analysisConfig& config, const std::string& fingerprint) {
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
        record.evidence = evaluatePair(*firstFeatures, *secondFeatures, config);
        record.evidence.steps.preparation = stepState::done;
    }
    record.decision = decidePair(record.evidence, config);
}

}  // namespace

dayAnalysis analyzeDayPairs(const dayBatch& batch, imageSource& source, const analysisConfig& config, const cancelToken* cancel,
                            const progressCallback& progress, analysisProgress& progressState) {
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

    std::vector<std::shared_ptr<const photoFeatures>> pinned(count);
    std::vector<std::size_t> needed;
    std::vector<std::size_t> missing;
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
                if (visited[index]) {
                    pinned[index] = store.find(batch.photos[index].id);
                }
                if (!visited[index] || !pinned[index]) {
                    missing.push_back(index);
                }
            }

            std::vector<extractedFeatures> extracted(missing.size());
            parallelFor(missing.size(), featureThreads, [&](std::size_t slot) {
                checkCancelled(cancel);
                extracted[slot] = extractOne(batch.photos[missing[slot]], source, config);
            });

            std::size_t newlyVisited = 0;
            for (std::size_t slot = 0; slot < missing.size(); ++slot) {
                const std::size_t index = missing[slot];
                extractedFeatures& item = extracted[slot];
                if (!visited[index]) {
                    visited[index] = 1;
                    newlyVisited += 1;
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
            if (newlyVisited > 0) {
                reporter.addPhotos(newlyVisited);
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
                               pinned[first].get(), pinned[second].get(), errors[first], errors[second], config, fingerprint);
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
    return analysis;
}

}  // namespace pickpick::similarity
