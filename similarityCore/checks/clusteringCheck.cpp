// version: 1.0
// author: wilbur
// decription: 日期分区、完全链接聚类与分组汇总的集成检查

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <iostream>
#include <map>
#include <random>
#include <set>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "completeLinkage.h"
#include "dayPartitioner.h"
#include "groupAssembler.h"
#include "similarityCore/dayResult.h"
#include "similarityCore/pairRecord.h"
#include "similarityCore/photoAsset.h"
#include "similarityCore/stableHash.h"

namespace pickpick::similarity {
namespace {

using decisionMap = std::map<std::pair<PhotoId, PhotoId>, pairDecision>;

struct checkRecorder {
    int failureCount = 0;

    void expect(bool condition, const std::string& message) {
        if (condition) {
            return;
        }
        ++failureCount;
        std::cout << "失败: " << message << "\n";
    }
};

bool nearlyEqual(double left, double right) {
    return std::fabs(left - right) <= 1e-12;
}

photoAsset makePhoto(const PhotoId& id, const std::string& libraryId, int year, int month, int day, int hour, int minute,
                     int second) {
    photoAsset asset;
    asset.id = id;
    asset.libraryId = libraryId;
    asset.captured.source = timeSource::rawCapture;
    asset.captured.year = year;
    asset.captured.month = month;
    asset.captured.day = day;
    asset.captured.hour = hour;
    asset.captured.minute = minute;
    asset.captured.second = second;
    return asset;
}

pairDecision makeDecision(pairVerdict verdict, double score) {
    pairDecision decision;
    decision.verdict = verdict;
    decision.reason = verdict == pairVerdict::similar ? pairReason::fusedScore : pairReason::layoutConflict;
    decision.score = score;
    return decision;
}

std::pair<PhotoId, PhotoId> orderedPair(const PhotoId& left, const PhotoId& right) {
    return {std::min(left, right), std::max(left, right)};
}

// 照片对记录按排序后下标的上三角顺序排列，first 与 second 保持字典序
std::vector<pairRecord> buildPairs(const dayBatch& batch, const decisionMap& decisions) {
    const std::size_t photoCount = batch.photos.size();
    std::vector<pairRecord> pairs;
    pairs.reserve(photoCount * (photoCount - 1) / 2);
    for (std::size_t first = 0; first < photoCount; ++first) {
        for (std::size_t second = first + 1; second < photoCount; ++second) {
            pairRecord record;
            const std::pair<PhotoId, PhotoId> key = orderedPair(batch.photos[first].id, batch.photos[second].id);
            record.first = key.first;
            record.second = key.second;
            record.decision = decisions.at(key);
            pairs.push_back(std::move(record));
        }
    }
    return pairs;
}

std::vector<photoSummary> summariesOf(const dayBatch& batch) {
    std::vector<photoSummary> summaries;
    summaries.reserve(batch.photos.size());
    for (const photoAsset& photo : batch.photos) {
        photoSummary summary;
        summary.photoId = photo.id;
        summary.analyzed = true;
        summaries.push_back(std::move(summary));
    }
    return summaries;
}

std::vector<PhotoId> idsOf(const dayBatch& batch) {
    std::vector<PhotoId> ids;
    ids.reserve(batch.photos.size());
    for (const photoAsset& photo : batch.photos) {
        ids.push_back(photo.id);
    }
    return ids;
}

std::vector<std::vector<std::size_t>> membersOf(const std::vector<cluster>& clusters) {
    std::vector<std::vector<std::size_t>> members;
    members.reserve(clusters.size());
    for (const cluster& current : clusters) {
        members.push_back(current.members);
    }
    return members;
}

bool sameMembers(const std::vector<cluster>& actual, const std::vector<std::vector<std::size_t>>& expected) {
    if (actual.size() != expected.size()) {
        return false;
    }
    for (std::size_t index = 0; index < actual.size(); ++index) {
        if (actual[index].members != expected[index]) {
            return false;
        }
    }
    return true;
}

std::vector<cluster> clusterOfIds(const std::vector<PhotoId>& ids, const decisionMap& decisions) {
    std::vector<photoAsset> photos;
    for (std::size_t index = 0; index < ids.size(); ++index) {
        photos.push_back(makePhoto(ids[index], "library", 2024, 5, 1, 9, 0, static_cast<int>(index)));
    }
    const std::vector<dayBatch> batches = partitionByDay(photos);
    const dayBatch& batch = batches.front();
    return clusterByCompleteLinkage(buildPairs(batch, decisions), batch.photos.size());
}

void checkDesignExample(checkRecorder& recorder) {
    const std::vector<photoAsset> photos = {
        makePhoto("A", "library", 2024, 5, 1, 9, 0, 0),
        makePhoto("B", "library", 2024, 5, 1, 9, 0, 1),
        makePhoto("C", "library", 2024, 5, 1, 9, 0, 2),
        makePhoto("D", "library", 2024, 5, 1, 9, 0, 3),
    };
    decisionMap decisions;
    decisions[{"A", "B"}] = makeDecision(pairVerdict::similar, 0.95);
    decisions[{"A", "C"}] = makeDecision(pairVerdict::different, 0.50);
    decisions[{"A", "D"}] = makeDecision(pairVerdict::different, 0.32);
    decisions[{"B", "C"}] = makeDecision(pairVerdict::similar, 0.93);
    // 设计文档没有给出 B–D；A–C 与 A–D 已经阻止两组合并，取值不影响期望结果
    decisions[{"B", "D"}] = makeDecision(pairVerdict::different, 0.40);
    decisions[{"C", "D"}] = makeDecision(pairVerdict::similar, 0.96);

    const std::vector<dayBatch> batches = partitionByDay(photos);
    recorder.expect(batches.size() == 1, "设计示例应当只有一个拍摄日");
    if (batches.size() != 1) {
        return;
    }
    const dayBatch& batch = batches.front();
    const std::vector<pairRecord> pairs = buildPairs(batch, decisions);
    const std::vector<cluster> clusters = clusterByCompleteLinkage(pairs, batch.photos.size());
    const dayResult result = assembleDay(batch, clusters, pairs, summariesOf(batch), {});

    recorder.expect(result.normalMembers.empty(), "设计示例不应当有正常组成员");
    recorder.expect(result.similarGroups.size() == 2, "设计示例应当有两个相似组");
    if (result.similarGroups.size() != 2) {
        return;
    }
    const similarGroup& first = result.similarGroups[0];
    const similarGroup& second = result.similarGroups[1];
    recorder.expect(first.members == std::vector<PhotoId>{"A", "B"}, "第一个相似组应当是 {A, B}");
    recorder.expect(nearlyEqual(first.minPairScore, 0.95), "第一个相似组的最低分应当是 0.95");
    recorder.expect(first.minPairFirst == "A" && first.minPairSecond == "B", "第一个相似组的最低分照片对应当是 A–B");
    recorder.expect(second.members == std::vector<PhotoId>{"C", "D"}, "第二个相似组应当是 {C, D}");
    recorder.expect(nearlyEqual(second.minPairScore, 0.96), "第二个相似组的最低分应当是 0.96");
    recorder.expect(second.minPairFirst == "C" && second.minPairSecond == "D", "第二个相似组的最低分照片对应当是 C–D");
    recorder.expect(first.groupId.size() == 17 && first.groupId.front() == 'g' && second.groupId.size() == 17 &&
                       second.groupId.front() == 'g',
                   "groupId 应当是 g 加 16 位十六进制");
    recorder.expect(first.groupId != second.groupId, "不同成员的相似组应当有不同的 groupId");
}

void checkTieBreak(checkRecorder& recorder) {
    {
        decisionMap decisions;
        decisions[{"p0", "p1"}] = makeDecision(pairVerdict::similar, 0.90);
        decisions[{"p0", "p2"}] = makeDecision(pairVerdict::different, 0.10);
        decisions[{"p1", "p2"}] = makeDecision(pairVerdict::similar, 0.90);
        const std::vector<cluster> clusters = clusterOfIds({"p0", "p1", "p2"}, decisions);
        recorder.expect(sameMembers(clusters, {{0, 1}, {2}}), "并列 0.90 时应当先合并 (0, 1) 而不是 (1, 2)");
    }
    {
        decisionMap decisions;
        decisions[{"p0", "p1"}] = makeDecision(pairVerdict::different, 0.10);
        decisions[{"p0", "p2"}] = makeDecision(pairVerdict::similar, 0.90);
        decisions[{"p1", "p2"}] = makeDecision(pairVerdict::similar, 0.90);
        const std::vector<cluster> clusters = clusterOfIds({"p0", "p1", "p2"}, decisions);
        recorder.expect(sameMembers(clusters, {{0, 2}, {1}}), "并列 0.90 时应当先合并 (0, 2) 而不是 (1, 2)");
    }
    {
        decisionMap decisions;
        decisions[{"p0", "p1"}] = makeDecision(pairVerdict::similar, 0.90);
        decisions[{"p0", "p2"}] = makeDecision(pairVerdict::similar, 0.90);
        decisions[{"p1", "p2"}] = makeDecision(pairVerdict::different, 0.10);
        const std::vector<cluster> clusters = clusterOfIds({"p0", "p1", "p2"}, decisions);
        recorder.expect(sameMembers(clusters, {{0, 1}, {2}}), "并列 0.90 时应当先合并 (0, 1) 而不是 (0, 2)");
    }
    {
        // 合并后 L 取两者较小值：先合并 (0, 2)，下一轮应当在 0.90 与 0.92 之间选择 (1, 3)
        decisionMap decisions;
        decisions[{"p0", "p1"}] = makeDecision(pairVerdict::similar, 0.90);
        decisions[{"p0", "p2"}] = makeDecision(pairVerdict::similar, 0.99);
        decisions[{"p0", "p3"}] = makeDecision(pairVerdict::different, 0.50);
        decisions[{"p1", "p2"}] = makeDecision(pairVerdict::similar, 0.95);
        decisions[{"p1", "p3"}] = makeDecision(pairVerdict::similar, 0.92);
        decisions[{"p2", "p3"}] = makeDecision(pairVerdict::similar, 0.40);
        const std::vector<cluster> clusters = clusterOfIds({"p0", "p1", "p2", "p3"}, decisions);
        recorder.expect(sameMembers(clusters, {{0, 2}, {1, 3}}), "合并后的簇间分数应当取两者的较小值");
    }
}

struct syntheticInput {
    std::vector<photoAsset> photos;
    decisionMap decisions;
};

struct dayRun {
    dayBatch batch;
    std::vector<pairRecord> pairs;
    std::vector<cluster> clusters;
    dayResult result;
};

std::size_t nextBelow(std::mt19937_64& generator, std::size_t bound) {
    return static_cast<std::size_t>(generator() % bound);
}

double nextUnit(std::mt19937_64& generator) {
    return static_cast<double>(generator() >> 11) / 9007199254740992.0;
}

pairDecision makeRandomDecision(std::mt19937_64& generator, bool sameTrueGroup) {
    if (sameTrueGroup) {
        return makeDecision(pairVerdict::similar, 0.85 + 0.15 * nextUnit(generator));
    }
    const std::size_t roll = nextBelow(generator, 100);
    if (roll < 25) {
        return makeDecision(pairVerdict::similar, 0.60 + 0.35 * nextUnit(generator));
    }
    if (roll < 70) {
        return makeDecision(pairVerdict::different, 0.40 * nextUnit(generator));
    }
    return makeDecision(pairVerdict::uncertain, 0.50 * nextUnit(generator));
}

syntheticInput makeSyntheticInput(std::mt19937_64& generator) {
    static constexpr int kUtcOffsets[] = {-480, -300, 0, 60, 120, 480};

    syntheticInput input;
    std::set<PhotoId> usedIds;
    for (int dayIndex = 0; dayIndex < 3; ++dayIndex) {
        const std::size_t photoCount = 30 + nextBelow(generator, 91);
        std::vector<photoAsset> dayPhotos;
        std::vector<std::size_t> trueGroupOf;
        std::size_t groupCount = 0;
        while (dayPhotos.size() < photoCount) {
            // 首个真实分组至少两张，保证每天都存在应当合并的照片
            const std::size_t groupSize = groupCount == 0 ? 2 + nextBelow(generator, 4) : 1 + nextBelow(generator, 5);
            for (std::size_t member = 0; member < groupSize && dayPhotos.size() < photoCount; ++member) {
                photoAsset photo;
                do {
                    photo.id = "img" + std::to_string(nextBelow(generator, 10000));
                } while (!usedIds.insert(photo.id).second);
                photo.libraryId = "library";
                photo.captured.source = nextBelow(generator, 5) == 0 ? timeSource::fileModified : timeSource::rawCapture;
                photo.captured.year = 2024;
                photo.captured.month = 6;
                photo.captured.day = 1 + dayIndex;
                photo.captured.hour = 8 + static_cast<int>(nextBelow(generator, 10));
                photo.captured.minute = static_cast<int>(nextBelow(generator, 60));
                photo.captured.second = static_cast<int>(nextBelow(generator, 60));
                photo.captured.nanosecond = static_cast<int>(nextBelow(generator, 1000000000));
                if (nextBelow(generator, 3) == 0) {
                    photo.captured.hasUtcOffset = true;
                    photo.captured.utcOffsetMinutes = kUtcOffsets[nextBelow(generator, 6)];
                }
                dayPhotos.push_back(std::move(photo));
                trueGroupOf.push_back(groupCount);
            }
            ++groupCount;
        }

        for (std::size_t first = 0; first < dayPhotos.size(); ++first) {
            for (std::size_t second = first + 1; second < dayPhotos.size(); ++second) {
                const std::pair<PhotoId, PhotoId> key = orderedPair(dayPhotos[first].id, dayPhotos[second].id);
                input.decisions[key] = makeRandomDecision(generator, trueGroupOf[first] == trueGroupOf[second]);
            }
        }
        // 每对真实分组之间保留一条不合格的跨组记录，使分组结果需要真正依赖完全链接
        for (std::size_t left = 0; left < groupCount; ++left) {
            for (std::size_t right = left + 1; right < groupCount; ++right) {
                std::vector<std::pair<std::size_t, std::size_t>> crossPairs;
                for (std::size_t first = 0; first < dayPhotos.size(); ++first) {
                    for (std::size_t second = first + 1; second < dayPhotos.size(); ++second) {
                        if (trueGroupOf[first] == left && trueGroupOf[second] == right) {
                            crossPairs.emplace_back(first, second);
                        }
                    }
                }
                const std::pair<std::size_t, std::size_t> chosen = crossPairs[nextBelow(generator, crossPairs.size())];
                const std::pair<PhotoId, PhotoId> key =
                    orderedPair(dayPhotos[chosen.first].id, dayPhotos[chosen.second].id);
                input.decisions[key] = makeDecision(
                    nextBelow(generator, 2) == 0 ? pairVerdict::different : pairVerdict::uncertain,
                    0.30 * nextUnit(generator));
            }
        }

        input.photos.insert(input.photos.end(), dayPhotos.begin(), dayPhotos.end());
    }
    return input;
}

std::vector<dayRun> runPipeline(const std::vector<photoAsset>& photos, const decisionMap& decisions) {
    std::vector<dayRun> runs;
    for (const dayBatch& batch : partitionByDay(photos)) {
        dayRun run;
        run.pairs = buildPairs(batch, decisions);
        run.clusters = clusterByCompleteLinkage(run.pairs, batch.photos.size());
        run.result = assembleDay(batch, run.clusters, run.pairs, summariesOf(batch), {});
        run.batch = batch;
        runs.push_back(std::move(run));
    }
    return runs;
}

bool everyCrossPairSimilar(const std::vector<pairRecord>& pairs, std::size_t photoCount, const cluster& left,
                           const cluster& right) {
    for (std::size_t leftIndex : left.members) {
        for (std::size_t rightIndex : right.members) {
            const pairDecision& decision =
                pairs[pairIndex(std::min(leftIndex, rightIndex), std::max(leftIndex, rightIndex), photoCount)].decision;
            if (decision.verdict != pairVerdict::similar) {
                return false;
            }
        }
    }
    return true;
}

void verifyDayRun(checkRecorder& recorder, const dayRun& run) {
    const std::size_t photoCount = run.batch.photos.size();
    const std::string dayKey = run.batch.dayKey.empty() ? std::string("日期未知") : run.batch.dayKey;

    std::map<PhotoId, std::size_t> indexOfId;
    for (std::size_t index = 0; index < photoCount; ++index) {
        indexOfId[run.batch.photos[index].id] = index;
    }

    std::map<PhotoId, std::size_t> occurrences;
    for (const photoAsset& photo : run.batch.photos) {
        occurrences[photo.id] = 0;
    }
    for (const PhotoId& id : run.result.normalMembers) {
        ++occurrences[id];
    }
    for (const similarGroup& group : run.result.similarGroups) {
        for (const PhotoId& id : group.members) {
            ++occurrences[id];
        }
    }
    bool everyPhotoOnce = occurrences.size() == photoCount;
    for (const auto& [id, count] : occurrences) {
        if (count != 1) {
            everyPhotoOnce = false;
        }
    }
    recorder.expect(everyPhotoOnce, "拍摄日 " + dayKey + " 的 photoId 没有恰好出现一次");
    recorder.expect(run.result.dayKey == run.batch.dayKey, "分组快照的 dayKey 与批次不一致");
    recorder.expect(run.result.timeFallbackCount == run.batch.timeFallbackCount, "分组快照的时间回退数量与批次不一致");
    recorder.expect(run.result.photos.size() == photoCount, "分组快照的照片摘要数量与批次不一致");
    recorder.expect(run.result.pairs.size() == photoCount * (photoCount - 1) / 2,
                   "分组快照的照片对数量不正确");

    bool clustersCoverAll = true;
    std::vector<std::size_t> seen(photoCount, 0);
    for (const cluster& current : run.clusters) {
        if (!std::is_sorted(current.members.begin(), current.members.end())) {
            clustersCoverAll = false;
        }
        for (std::size_t index : current.members) {
            if (index >= photoCount) {
                clustersCoverAll = false;
                continue;
            }
            ++seen[index];
        }
    }
    for (std::size_t count : seen) {
        if (count != 1) {
            clustersCoverAll = false;
        }
    }
    recorder.expect(clustersCoverAll, "拍摄日 " + dayKey + " 的簇没有恰好覆盖每张照片");

    std::size_t previousFirstIndex = 0;
    bool firstRun = true;
    for (const similarGroup& group : run.result.similarGroups) {
        std::vector<std::size_t> memberIndices;
        for (const PhotoId& id : group.members) {
            memberIndices.push_back(indexOfId.at(id));
        }
        const bool ascending = std::is_sorted(memberIndices.begin(), memberIndices.end());
        std::sort(memberIndices.begin(), memberIndices.end());

        bool allSimilar = memberIndices.size() >= 2;
        bool found = false;
        double expectedScore = 0;
        PhotoId expectedFirst;
        PhotoId expectedSecond;
        for (std::size_t first = 0; first < memberIndices.size(); ++first) {
            for (std::size_t second = first + 1; second < memberIndices.size(); ++second) {
                const pairRecord& record = run.pairs[pairIndex(memberIndices[first], memberIndices[second], photoCount)];
                if (record.decision.verdict != pairVerdict::similar) {
                    allSimilar = false;
                }
                if (!found || record.decision.score < expectedScore) {
                    found = true;
                    expectedScore = record.decision.score;
                    expectedFirst = record.first;
                    expectedSecond = record.second;
                }
            }
        }
        recorder.expect(memberIndices.size() >= 2, "相似组 " + group.groupId + " 少于两张照片");
        recorder.expect(ascending, "相似组 " + group.groupId + " 的成员没有按拍摄顺序排列");
        recorder.expect(allSimilar, "相似组 " + group.groupId + " 内存在不是 similar 的照片对");
        recorder.expect(nearlyEqual(group.minPairScore, expectedScore) && group.minPairFirst == expectedFirst &&
                           group.minPairSecond == expectedSecond,
                       "相似组 " + group.groupId + " 的最低分记录与照片对记录不一致");
        recorder.expect(group.groupId.size() == 17 && group.groupId.front() == 'g',
                       "相似组 " + group.groupId + " 的 groupId 格式不正确");
        std::vector<PhotoId> sortedMembers = group.members;
        std::sort(sortedMembers.begin(), sortedMembers.end());
        std::string groupIdText = run.batch.photos[memberIndices.front()].libraryId + "\n" + run.batch.dayKey;
        for (const PhotoId& id : sortedMembers) {
            groupIdText += "\n" + id;
        }
        recorder.expect(group.groupId == "g" + hex16(fnv1a64(groupIdText)),
                       "相似组 " + group.groupId + " 的 groupId 与图库、日期和排序后的成员 ID 不一致");
        if (!firstRun && memberIndices.front() <= previousFirstIndex) {
            recorder.expect(false, "拍摄日 " + dayKey + " 的相似组没有按首张照片升序排列");
        }
        previousFirstIndex = memberIndices.front();
        firstRun = false;
    }

    bool mergeablePairFound = false;
    for (std::size_t left = 0; left < run.clusters.size(); ++left) {
        for (std::size_t right = left + 1; right < run.clusters.size(); ++right) {
            if (everyCrossPairSimilar(run.pairs, photoCount, run.clusters[left], run.clusters[right])) {
                mergeablePairFound = true;
            }
        }
    }
    recorder.expect(!mergeablePairFound, "拍摄日 " + dayKey + " 的异组照片记录全部是 similar，聚类没有停止");
}

bool sameGroup(const similarGroup& left, const similarGroup& right) {
    return left.groupId == right.groupId && left.members == right.members && left.minPairFirst == right.minPairFirst &&
           left.minPairSecond == right.minPairSecond && left.minPairScore == right.minPairScore;
}

bool sameDayResult(const dayResult& left, const dayResult& right) {
    if (left.dayKey != right.dayKey || left.normalMembers != right.normalMembers ||
        left.similarGroups.size() != right.similarGroups.size() || left.timeFallbackCount != right.timeFallbackCount ||
        left.photos.size() != right.photos.size() || left.failures.size() != right.failures.size() ||
        left.pairs.size() != right.pairs.size()) {
        return false;
    }
    for (std::size_t index = 0; index < left.similarGroups.size(); ++index) {
        if (!sameGroup(left.similarGroups[index], right.similarGroups[index])) {
            return false;
        }
    }
    for (std::size_t index = 0; index < left.photos.size(); ++index) {
        if (left.photos[index].photoId != right.photos[index].photoId) {
            return false;
        }
    }
    for (std::size_t index = 0; index < left.failures.size(); ++index) {
        if (left.failures[index].photoId != right.failures[index].photoId ||
            left.failures[index].reason != right.failures[index].reason) {
            return false;
        }
    }
    for (std::size_t index = 0; index < left.pairs.size(); ++index) {
        const pairRecord& leftRecord = left.pairs[index];
        const pairRecord& rightRecord = right.pairs[index];
        if (leftRecord.first != rightRecord.first || leftRecord.second != rightRecord.second ||
            leftRecord.decision.verdict != rightRecord.decision.verdict ||
            leftRecord.decision.score != rightRecord.decision.score) {
            return false;
        }
    }
    return true;
}

void checkRandomDays(checkRecorder& recorder) {
    std::mt19937_64 generator(20240601);
    const syntheticInput input = makeSyntheticInput(generator);
    const std::vector<dayRun> runs = runPipeline(input.photos, input.decisions);

    recorder.expect(runs.size() == 3, "随机合成应当得到三个拍摄日");
    for (const dayRun& run : runs) {
        recorder.expect(run.batch.photos.size() >= 30 && run.batch.photos.size() <= 120,
                       "每个拍摄日应当有 30 到 120 张照片");
        verifyDayRun(recorder, run);
    }

    std::vector<photoAsset> shuffled = input.photos;
    for (std::size_t remaining = shuffled.size(); remaining > 1; --remaining) {
        std::swap(shuffled[remaining - 1], shuffled[nextBelow(generator, remaining)]);
    }
    const std::vector<dayRun> shuffledRuns = runPipeline(shuffled, input.decisions);

    bool sameAfterShuffle = runs.size() == shuffledRuns.size();
    for (std::size_t index = 0; sameAfterShuffle && index < runs.size(); ++index) {
        if (!sameDayResult(runs[index].result, shuffledRuns[index].result) ||
            membersOf(runs[index].clusters) != membersOf(shuffledRuns[index].clusters)) {
            sameAfterShuffle = false;
        }
    }
    recorder.expect(sameAfterShuffle, "打乱输入照片顺序后分组结果或 groupId 不一致");
}

void checkPartitionByDay(checkRecorder& recorder) {
    photoAsset early = makePhoto("e1", "library", 2024, 1, 15, 12, 0, 0);
    early.captured.source = timeSource::fileModified;

    photoAsset firstDayEarly = makePhoto("d", "library", 2024, 3, 1, 9, 59, 59);
    firstDayEarly.captured.source = timeSource::fileModified;
    photoAsset firstDayA = makePhoto("a", "library", 2024, 3, 1, 10, 0, 0);
    firstDayA.captured.source = timeSource::fileModified;
    photoAsset firstDayB = makePhoto("b", "library", 2024, 3, 1, 10, 0, 0);
    photoAsset firstDayC = makePhoto("c", "library", 2024, 3, 1, 10, 0, 0);
    firstDayC.captured.nanosecond = 1;

    photoAsset secondDayEast = makePhoto("z1", "library", 2024, 3, 2, 10, 0, 0);
    secondDayEast.captured.hasUtcOffset = true;
    secondDayEast.captured.utcOffsetMinutes = 120;
    photoAsset secondDayUtc = makePhoto("z2", "library", 2024, 3, 2, 9, 0, 0);
    secondDayUtc.captured.hasUtcOffset = true;
    secondDayUtc.captured.utcOffsetMinutes = 0;
    photoAsset secondDayWest = makePhoto("z3", "library", 2024, 3, 2, 0, 30, 0);
    secondDayWest.captured.hasUtcOffset = true;
    secondDayWest.captured.utcOffsetMinutes = 480;
    photoAsset secondDayLocal = makePhoto("z4", "library", 2024, 3, 2, 8, 30, 0);

    photoAsset unknownFirst;
    unknownFirst.id = "u1";
    unknownFirst.libraryId = "library";
    photoAsset unknownSecond;
    unknownSecond.id = "u2";
    unknownSecond.libraryId = "library";
    unknownSecond.captured.source = timeSource::fileModified;

    const std::vector<photoAsset> photos = {
        firstDayB, secondDayUtc, unknownSecond, early, secondDayEast, firstDayC, unknownFirst,
        firstDayA, secondDayWest, firstDayEarly, secondDayLocal,
    };
    const std::vector<dayBatch> batches = partitionByDay(photos);

    recorder.expect(batches.size() == 4, "应当得到四个批次");
    if (batches.size() != 4) {
        return;
    }
    recorder.expect(batches[0].dayKey == "2024-01-15", "第一个批次应当是 2024-01-15");
    recorder.expect(idsOf(batches[0]) == std::vector<PhotoId>{"e1"}, "2024-01-15 应当只有 e1");
    recorder.expect(batches[0].timeFallbackCount == 1, "2024-01-15 的时间回退数量应当是 1");

    recorder.expect(batches[1].dayKey == "2024-03-01", "第二个批次应当是 2024-03-01");
    recorder.expect(idsOf(batches[1]) == (std::vector<PhotoId>{"d", "a", "b", "c"}),
                   "2024-03-01 应当按时间排序，时间相同按 ID 排序，纳秒较大者靠后");
    recorder.expect(batches[1].timeFallbackCount == 2, "2024-03-01 的时间回退数量应当是 2");

    recorder.expect(batches[2].dayKey == "2024-03-02", "第三个批次应当是 2024-03-02");
    recorder.expect(idsOf(batches[2]) == (std::vector<PhotoId>{"z3", "z1", "z4", "z2"}),
                   "跨时区照片应当按绝对时间排序");
    recorder.expect(batches[2].timeFallbackCount == 0, "2024-03-02 的时间回退数量应当是 0");

    recorder.expect(batches[3].dayKey.empty(), "日期未知的批次应当排在最后且 dayKey 为空");
    recorder.expect(idsOf(batches[3]) == (std::vector<PhotoId>{"u1", "u2"}), "日期未知的照片应当按 ID 排序");
    recorder.expect(batches[3].timeFallbackCount == 1, "日期未知批次的时间回退数量应当是 1");

    bool duplicateRejected = false;
    try {
        partitionByDay({makePhoto("dup", "library", 2024, 3, 1, 10, 0, 0),
                        makePhoto("dup", "library", 2024, 3, 2, 10, 0, 0)});
    } catch (const std::invalid_argument& error) {
        duplicateRejected = std::string(error.what()).find("dup") != std::string::npos;
    }
    recorder.expect(duplicateRejected, "重复 photoId 应当抛出 std::invalid_argument 且消息包含该 ID");
}

void expectLogicError(checkRecorder& recorder, const dayBatch& batch, const std::vector<cluster>& clusters,
                      const std::vector<pairRecord>& pairs, const PhotoId& expectedId, const std::string& description) {
    bool thrown = false;
    try {
        assembleDay(batch, clusters, pairs, summariesOf(batch), {});
    } catch (const std::logic_error& error) {
        thrown = expectedId.empty() || std::string(error.what()).find(expectedId) != std::string::npos;
    }
    recorder.expect(thrown, description + " 应当抛出 std::logic_error");
}

void checkAssembleDayValidation(checkRecorder& recorder) {
    // 拍摄顺序与 ID 字典序不同，覆盖成员顺序与记录中 first、second 顺序的差异
    const std::vector<PhotoId> ids = {"x2", "x1", "y1", "y0", "x4", "x0", "x3"};
    std::vector<photoAsset> photos;
    for (std::size_t index = 0; index < ids.size(); ++index) {
        photos.push_back(makePhoto(ids[index], "library", 2024, 5, 1, 9, 0, static_cast<int>(index)));
    }
    decisionMap decisions;
    for (std::size_t first = 0; first < ids.size(); ++first) {
        for (std::size_t second = first + 1; second < ids.size(); ++second) {
            decisions[orderedPair(ids[first], ids[second])] =
                makeDecision(pairVerdict::different, 0.10 + 0.01 * static_cast<double>(first));
        }
    }
    decisions[{"x1", "x2"}] = makeDecision(pairVerdict::similar, 0.90);
    decisions[{"x0", "x3"}] = makeDecision(pairVerdict::similar, 0.80);
    decisions[{"x0", "x4"}] = makeDecision(pairVerdict::similar, 0.80);
    decisions[{"x3", "x4"}] = makeDecision(pairVerdict::similar, 0.85);

    const std::vector<dayBatch> batches = partitionByDay(photos);
    const dayBatch& batch = batches.front();
    const std::vector<pairRecord> pairs = buildPairs(batch, decisions);
    const std::vector<cluster> clusters = clusterByCompleteLinkage(pairs, batch.photos.size());
    const dayResult result = assembleDay(batch, clusters, pairs, summariesOf(batch), {});
    recorder.expect(result.normalMembers == (std::vector<PhotoId>{"y1", "y0"}),
                   "单张簇应当按批次顺序进入正常组");
    recorder.expect(result.similarGroups.size() == 2, "应当有两个相似组");
    if (result.similarGroups.size() == 2) {
        const similarGroup& first = result.similarGroups[0];
        const similarGroup& second = result.similarGroups[1];
        recorder.expect(first.members == (std::vector<PhotoId>{"x2", "x1"}), "第一个相似组成员应当按批次顺序排列");
        recorder.expect(nearlyEqual(first.minPairScore, 0.90) && first.minPairFirst == "x1" && first.minPairSecond == "x2",
                       "第一个相似组的最低分照片对应当按记录的 first 与 second 记录");
        recorder.expect(second.members == (std::vector<PhotoId>{"x4", "x0", "x3"}),
                       "第二个相似组成员应当按批次顺序排列");
        // 0.80 并列出现在 (x4, x0) 与 (x0, x3)，上三角顺序中先出现的是 (x4, x0)
        recorder.expect(nearlyEqual(second.minPairScore, 0.80) && second.minPairFirst == "x0" &&
                           second.minPairSecond == "x4",
                       "最低分并列时应当取上三角顺序中先出现的一对，并按记录的 first 与 second 记录");
    }

    const std::vector<cluster> reversedClusters(clusters.rbegin(), clusters.rend());
    const dayResult reversedResult = assembleDay(batch, reversedClusters, pairs, summariesOf(batch), {});
    recorder.expect(sameDayResult(result, reversedResult), "簇的输入顺序不应当影响分组快照");

    expectLogicError(recorder, batch, {cluster{{0, 1}}, cluster{{2}}, cluster{{3}}, cluster{{4, 5}}}, pairs, "x3",
                     "缺少一张照片");
    expectLogicError(recorder, batch,
                     {cluster{{0, 1}}, cluster{{2}}, cluster{{3}}, cluster{{4, 5, 6}}, cluster{{2}}}, pairs, "y1",
                     "多出一张照片");
    expectLogicError(recorder, batch,
                     {cluster{{0, 1}}, cluster{{2}}, cluster{{3}}, cluster{{4, 5, 6}}, cluster{{9}}}, pairs,
                     std::string(), "簇成员下标越界");
    expectLogicError(recorder, batch, clusters, std::vector<pairRecord>(pairs.begin(), pairs.end() - 1),
                     std::string(), "照片对数量不足");
}

int runChecks() {
    checkRecorder recorder;
    checkDesignExample(recorder);
    checkTieBreak(recorder);
    checkRandomDays(recorder);
    checkPartitionByDay(recorder);
    checkAssembleDayValidation(recorder);

    if (recorder.failureCount == 0) {
        std::cout << "全部通过\n";
        return 0;
    }
    std::cout << recorder.failureCount << " 项检查失败\n";
    return 1;
}

}  // namespace
}  // namespace pickpick::similarity

int main() {
    try {
        return pickpick::similarity::runChecks();
    } catch (const std::exception& error) {
        std::cout << "失败: 未预期的异常 " << error.what() << "\n";
        return 1;
    }
}
