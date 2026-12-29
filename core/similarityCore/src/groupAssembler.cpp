// version: 1.3
// author: wilbur
// decription: 由簇生成当天的分组快照，支持稀疏已比较记录并校验照片恰好归属一次

#include "groupAssembler.h"

#include <algorithm>
#include <cstddef>
#include <limits>
#include <map>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "similarityCore/stableHash.h"

namespace pickpick::similarity {
namespace {

bool pairCountMatches(std::size_t photoCount, std::size_t pairCount) {
    if (photoCount < 2) {
        return pairCount == 0;
    }
    if (photoCount > std::numeric_limits<std::size_t>::max() / (photoCount - 1)) {
        return false;
    }
    return photoCount * (photoCount - 1) / 2 == pairCount;
}

std::string groupIdOf(const photoAsset& firstPhoto, const std::string& dayKey, const std::vector<PhotoId>& members) {
    std::vector<PhotoId> sortedMembers = members;
    std::sort(sortedMembers.begin(), sortedMembers.end());
    std::string text = firstPhoto.libraryId;
    text += '\n';
    text += dayKey;
    for (const PhotoId& member : sortedMembers) {
        text += '\n';
        text += member;
    }
    return "g" + hex16(fnv1a64(text));
}

const pairRecord& findPairRecord(const std::vector<pairRecord>& pairs, const std::vector<std::size_t>& pairSlots, std::size_t slot) {
    const auto found = std::lower_bound(pairSlots.begin(), pairSlots.end(), slot);
    if (found == pairSlots.end() || *found != slot) {
        throw std::logic_error("相似组内缺少照片对记录: slot=" + std::to_string(slot));
    }
    const std::size_t index = static_cast<std::size_t>(found - pairSlots.begin());
    if (index >= pairs.size()) {
        throw std::logic_error("稀疏照片对下标表与记录长度不一致");
    }
    return pairs[index];
}

similarGroup makeGroup(const dayBatch& batch, const std::vector<std::size_t>& memberIndices,
                       const std::vector<pairRecord>& pairs, const std::vector<std::size_t>& pairSlots) {
    const std::size_t photoCount = batch.photos.size();
    similarGroup group;
    group.members.reserve(memberIndices.size());
    for (std::size_t index : memberIndices) {
        group.members.push_back(batch.photos[index].id);
    }

    bool found = false;
    for (std::size_t first = 0; first < memberIndices.size(); ++first) {
        for (std::size_t second = first + 1; second < memberIndices.size(); ++second) {
            const std::size_t slot = pairIndex(memberIndices[first], memberIndices[second], photoCount);
            const pairRecord& record = findPairRecord(pairs, pairSlots, slot);
            // 成员下标升序即上三角顺序，严格小于保留先出现的并列最低分
            if (!found || record.decision.score < group.minPairScore) {
                found = true;
                group.minPairScore = record.decision.score;
                group.minPairFirst = record.first;
                group.minPairSecond = record.second;
            }
        }
    }

    group.groupId = groupIdOf(batch.photos[memberIndices.front()], batch.dayKey, group.members);
    return group;
}

}  // namespace

dayResult assembleDaySparse(const dayBatch& batch, const std::vector<cluster>& clusters, const std::vector<pairRecord>& pairs,
                            const std::vector<std::size_t>& pairSlots, const std::vector<photoSummary>& summaries,
                            const std::vector<failedPhoto>& failures) {
    const std::size_t photoCount = batch.photos.size();
    if (pairSlots.size() != pairs.size()) {
        throw std::logic_error("稀疏照片对记录与下标表长度不一致: photos=" + std::to_string(photoCount) +
                               ", pairs=" + std::to_string(pairs.size()) + ", slots=" + std::to_string(pairSlots.size()));
    }
    if (batch.dayKey.empty()) {
        if (!pairs.empty()) {
            throw std::logic_error("日期未知的批次不应包含照片对记录");
        }
    } else {
        if (photoCount >= 2 && photoCount > std::numeric_limits<std::size_t>::max() / (photoCount - 1)) {
            throw std::logic_error("照片数导致照片对数量溢出");
        }
        const std::size_t total = photoCount < 2 ? 0 : photoCount * (photoCount - 1) / 2;
        std::size_t previous = 0;
        bool hasPrevious = false;
        for (std::size_t slot : pairSlots) {
            if (slot >= total) {
                throw std::logic_error("照片对下标越界: slot=" + std::to_string(slot));
            }
            if (hasPrevious && slot <= previous) {
                throw std::logic_error("照片对下标未严格递增: slot=" + std::to_string(slot));
            }
            hasPrevious = true;
            previous = slot;
        }
    }

    std::map<PhotoId, std::size_t> occurrences;
    for (const photoAsset& photo : batch.photos) {
        occurrences[photo.id] = 0;
    }
    for (const cluster& current : clusters) {
        for (std::size_t index : current.members) {
            if (index >= photoCount) {
                // 下标越界意味着分组会出现批次之外的照片
                throw std::logic_error("簇成员下标超出批次照片数: " + std::to_string(index));
            }
            ++occurrences[batch.photos[index].id];
        }
    }
    std::string wrongIds;
    for (const auto& [id, count] : occurrences) {
        if (count == 1) {
            continue;
        }
        if (!wrongIds.empty()) {
            wrongIds += ", ";
        }
        wrongIds += id + "(" + std::to_string(count) + ")";
    }
    if (!wrongIds.empty()) {
        throw std::logic_error("photoId 出现次数不是 1: " + wrongIds);
    }

    std::vector<std::size_t> normalIndices;
    std::vector<std::pair<std::size_t, similarGroup>> groups;
    for (const cluster& current : clusters) {
        std::vector<std::size_t> memberIndices = current.members;
        std::sort(memberIndices.begin(), memberIndices.end());
        if (memberIndices.size() < 2) {
            normalIndices.insert(normalIndices.end(), memberIndices.begin(), memberIndices.end());
            continue;
        }
        groups.emplace_back(memberIndices.front(), makeGroup(batch, memberIndices, pairs, pairSlots));
    }
    std::sort(normalIndices.begin(), normalIndices.end());
    std::sort(groups.begin(), groups.end(),
              [](const std::pair<std::size_t, similarGroup>& left, const std::pair<std::size_t, similarGroup>& right) {
                  return left.first < right.first;
              });

    dayResult result;
    result.dayKey = batch.dayKey;
    result.normalMembers.reserve(normalIndices.size());
    for (std::size_t index : normalIndices) {
        result.normalMembers.push_back(batch.photos[index].id);
    }
    result.similarGroups.reserve(groups.size());
    for (std::pair<std::size_t, similarGroup>& entry : groups) {
        result.similarGroups.push_back(std::move(entry.second));
    }
    result.failures = failures;
    result.photos = summaries;
    result.timeFallbackCount = batch.timeFallbackCount;
    result.pairs = pairs;
    result.pairSlots = pairSlots;
    return result;
}

dayResult assembleDay(const dayBatch& batch, const std::vector<cluster>& clusters, const std::vector<pairRecord>& pairs,
                      const std::vector<photoSummary>& summaries, const std::vector<failedPhoto>& failures) {
    const std::size_t photoCount = batch.photos.size();
    const bool pairsMatch = batch.dayKey.empty() ? pairs.empty() : pairCountMatches(photoCount, pairs.size());
    if (!pairsMatch) {
        throw std::logic_error("照片对数量与批次照片数不匹配: photos=" + std::to_string(photoCount) +
                               ", pairs=" + std::to_string(pairs.size()));
    }
    std::vector<std::size_t> slots(pairs.size());
    for (std::size_t index = 0; index < pairs.size(); ++index) {
        slots[index] = index;
    }
    return assembleDaySparse(batch, clusters, pairs, slots, summaries, failures);
}

}  // namespace pickpick::similarity
