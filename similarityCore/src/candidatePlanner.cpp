// version: 1.0
// author: wilbur
// decription: 非学习多通道候选生成与连通分量补比的确定性实现

#include "candidatePlanner.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <limits>
#include <numeric>
#include <string>
#include <unordered_map>
#include <vector>

#include "completeLinkage.h"
#include "parallelFor.h"
#include "retrievalCodebook.h"
#include "similarityCore/stableHash.h"

namespace pickpick::similarity {
namespace {

constexpr std::size_t kVladDims = kRetrievalCodebookClusters * kRetrievalDescriptorDims;

std::int64_t daysFromCivil(int year, int month, int day) {
    const std::int64_t shiftedYear = year - (month <= 2 ? 1 : 0);
    const std::int64_t era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400;
    const std::int64_t yearOfEra = shiftedYear - era * 400;
    const int shiftedMonth = month > 2 ? month - 3 : month + 9;
    const std::int64_t dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1;
    const std::int64_t dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear;
    return era * 146097 + dayOfEra - 719468;
}

std::int64_t captureSeconds(const captureTime& captured) {
    if (!captured.hasDate()) {
        return 0;
    }
    std::int64_t seconds = daysFromCivil(captured.year, captured.month, captured.day) * 86400;
    seconds += static_cast<std::int64_t>(captured.hour) * 3600 + captured.minute * 60 + captured.second;
    if (captured.hasUtcOffset) {
        seconds -= static_cast<std::int64_t>(captured.utcOffsetMinutes) * 60;
    }
    return seconds;
}

double clamp01(double value) {
    return std::min(1.0, std::max(0.0, value));
}

double ramp(double value, double low, double high) {
    return clamp01((value - low) / (high - low));
}

double layoutStrength(const layoutEvidence& layout, const featureConfig& feature, const fusionConfig& fusion) {
    const double exposure = std::min(layout.firstQuality.exposureGood, layout.secondQuality.exposureGood);
    const double shift = std::fabs(layout.firstQuality.medianLuma - layout.secondQuality.medianLuma);
    const double colorReliability = clamp01(exposure) * std::max(fusion.exposureShiftFloor, 1.0 - shift / fusion.exposureShiftScale);
    const double colorScore = ramp(layout.colorSimilarity, fusion.colorRampLow, fusion.colorRampHigh);
    const int active = std::min(layout.firstQuality.activeCells, layout.secondQuality.activeCells);
    const double sharpness = std::min(layout.firstQuality.sharpness, layout.secondQuality.sharpness);
    const double gradientReliability = clamp01(static_cast<double>(active) / fusion.gradientActiveCellsFull) *
                                       clamp01(sharpness / fusion.sharpnessFloor);
    const double gradientScore = ramp(layout.gradientSimilarity, fusion.gradientRampLow, fusion.gradientRampHigh);
    (void)feature;
    return 0.15 * colorScore * colorReliability + 0.20 * gradientScore * gradientReliability;
}

std::uint64_t pairHash(const std::string& first, const std::string& second) {
    const std::string low = first < second ? first : second;
    const std::string high = first < second ? second : first;
    return fnv1a64(low + "\n" + high);
}

std::size_t findRoot(std::vector<std::size_t>& parent, std::size_t index) {
    while (parent[index] != index) {
        parent[index] = parent[parent[index]];
        index = parent[index];
    }
    return index;
}

void unite(std::vector<std::size_t>& parent, std::size_t left, std::size_t right) {
    left = findRoot(parent, left);
    right = findRoot(parent, right);
    if (left != right) {
        if (left < right) {
            parent[right] = left;
        } else {
            parent[left] = right;
        }
    }
}

}  // namespace

candidatePlan buildCandidatePlan(const dayBatch& batch, const std::vector<const photoFeatures*>& features,
                                 const std::vector<const retrievalSignature*>& signatures,
                                 const std::vector<char>& failed, const analysisConfig& config) {
    candidatePlan plan;
    const std::size_t count = batch.photos.size();
    if (count < 2) {
        return plan;
    }
    plan.totalPairs = count * (count - 1) / 2;
    const retrievalConfig& retrieval = config.retrieval;
    if (count < static_cast<std::size_t>(std::max(2, retrieval.minPhotosForCandidates))) {
        plan.fallback = true;
        plan.fallbackReason = "photosBelowMinimum";
        return plan;
    }
    if (retrieval.mode == retrievalMode::full) {
        return plan;
    }

    std::vector<unsigned char> selected(plan.totalPairs, 0);
    auto addPair = [&](std::size_t left, std::size_t right) -> bool {
        if (left == right) {
            return false;
        }
        if (left > right) {
            std::swap(left, right);
        }
        const std::size_t slot = pairIndex(left, right, count);
        if (selected[slot] != 0) {
            return false;
        }
        selected[slot] = 1;
        plan.candidatePairs += 1;
        return true;
    };

    // 失败照片涉及全部对，保证不可用记录数量与原校验一致
    for (std::size_t index = 0; index < count; ++index) {
        if (failed[index] == 0) {
            continue;
        }
        for (std::size_t other = 0; other < count; ++other) {
            if (index == other) {
                continue;
            }
            addPair(index, other);
        }
    }

    // 时间通道
    const std::int64_t window = static_cast<std::int64_t>(retrieval.timeWindowSeconds);
    for (std::size_t left = 0; left < count && left < batch.photos.size(); ++left) {
        if (failed[left] != 0) {
            continue;
        }
        const std::int64_t leftTime = captureSeconds(batch.photos[left].captured);
        for (int step = 1; step <= retrieval.timeNeighborsPerSide; ++step) {
            const std::size_t right = left + static_cast<std::size_t>(step);
            if (right >= count) {
                break;
            }
            if (failed[right] != 0) {
                continue;
            }
            const std::int64_t rightTime = captureSeconds(batch.photos[right].captured);
            if (window > 0 && std::llabs(leftTime - rightTime) > window) {
                continue;
            }
            if (addPair(left, right)) {
                plan.timePairs += 1;
            }
        }
    }

    // 构图通道
    if (retrieval.layoutTopK > 0 || (retrieval.layoutMinColor < 1.0 && retrieval.layoutMinGradient < 1.0)) {
        std::vector<float> strength(count * count, 0.0f);
        std::vector<unsigned char> layoutColor(count * count, 0);
        std::vector<unsigned char> layoutGradient(count * count, 0);
        parallelFor(count, 4, [&](std::size_t row) {
            if (failed[row] != 0 || features[row] == nullptr) {
                return;
            }
            for (std::size_t column = row + 1; column < count; ++column) {
                if (failed[column] != 0 || features[column] == nullptr) {
                    continue;
                }
                const layoutEvidence layout = compareLayout(features[row]->global, features[column]->global, config.feature);
                const double value = layoutStrength(layout, config.feature, config.fusion);
                const std::size_t forward = row * count + column;
                const std::size_t backward = column * count + row;
                strength[forward] = static_cast<float>(value);
                strength[backward] = static_cast<float>(value);
                layoutColor[forward] = layoutColor[backward] =
                    layout.colorSimilarity >= retrieval.layoutMinColor ? 1 : 0;
                layoutGradient[forward] = layoutGradient[backward] =
                    layout.gradientSimilarity >= retrieval.layoutMinGradient ? 1 : 0;
            }
        });
        for (std::size_t left = 0; left < count; ++left) {
            if (failed[left] != 0 || features[left] == nullptr) {
                continue;
            }
            std::vector<std::pair<double, std::size_t>> row;
            row.reserve(count - 1);
            for (std::size_t right = 0; right < count; ++right) {
                if (right == left || failed[right] != 0 || features[right] == nullptr) {
                    continue;
                }
                const std::size_t cell = left * count + right;
                if (layoutColor[cell] != 0 && layoutGradient[cell] != 0) {
                    if (addPair(left, right)) {
                        plan.layoutPairs += 1;
                    }
                }
                row.emplace_back(static_cast<double>(strength[cell]), right);
            }
            if (retrieval.layoutTopK > 0) {
                std::sort(row.begin(), row.end(), [](const auto& a, const auto& b) {
                    if (a.first != b.first) {
                        return a.first > b.first;
                    }
                    return a.second < b.second;
                });
                const std::size_t limit = std::min(row.size(), static_cast<std::size_t>(retrieval.layoutTopK));
                for (std::size_t index = 0; index < limit; ++index) {
                    if (addPair(left, row[index].second)) {
                        plan.layoutPairs += 1;
                    }
                }
            }
        }
    }

    // 感知哈希通道（可选）
    if (retrieval.pHashEnabled && retrieval.pHashTopK > 0) {
        auto bits = [](std::uint64_t value) { return static_cast<int>(__builtin_popcountll(value)); };
        for (std::size_t left = 0; left < count; ++left) {
            if (failed[left] != 0 || signatures[left] == nullptr) {
                continue;
            }
            std::vector<std::pair<int, std::size_t>> row;
            row.reserve(count - 1);
            for (std::size_t right = 0; right < count; ++right) {
                if (right == left || failed[right] != 0 || signatures[right] == nullptr) {
                    continue;
                }
                const int pHash = bits(signatures[left]->pHash ^ signatures[right]->pHash);
                const int dHash = bits(signatures[left]->dHash ^ signatures[right]->dHash);
                if (pHash <= retrieval.pHashMaxDistance && dHash <= retrieval.pHashMaxDistance) {
                    if (addPair(left, right)) {
                        plan.pHashPairs += 1;
                    }
                }
                row.emplace_back(pHash + dHash, right);
            }
            std::sort(row.begin(), row.end(), [](const auto& a, const auto& b) {
                if (a.first != b.first) {
                    return a.first < b.first;
                }
                return a.second < b.second;
            });
            const std::size_t limit = std::min(row.size(), static_cast<std::size_t>(retrieval.pHashTopK));
            for (std::size_t index = 0; index < limit; ++index) {
                if (addPair(left, row[index].second)) {
                    plan.pHashPairs += 1;
                }
            }
        }
    }

    // RootSIFT VLAD 检索通道
    if (retrieval.mode == retrievalMode::hybrid && retrieval.vladTopK > 0) {
        std::vector<std::size_t> active;
        active.reserve(count);
        for (std::size_t index = 0; index < count; ++index) {
            if (failed[index] == 0 && signatures[index] != nullptr) {
                active.push_back(index);
            }
        }
        const std::size_t activeCount = active.size();
        std::vector<std::vector<std::uint32_t>> top(activeCount);
        if (activeCount >= 2) {
            const std::size_t dims = kVladDims;
            for (std::size_t row = 0; row < activeCount; ++row) {
                const std::vector<float>& query = signatures[active[row]]->vlad;
                std::vector<std::pair<double, std::size_t>> scores;
                scores.reserve(activeCount - 1);
                for (std::size_t column = 0; column < activeCount; ++column) {
                    if (column == row) {
                        continue;
                    }
                    const std::vector<float>& other = signatures[active[column]]->vlad;
                    double dot = 0.0;
                    for (std::size_t dim = 0; dim < dims; ++dim) {
                        dot += static_cast<double>(query[dim]) * other[dim];
                    }
                    scores.emplace_back(dot, column);
                }
                std::sort(scores.begin(), scores.end(), [](const auto& a, const auto& b) {
                    if (a.first != b.first) {
                        return a.first > b.first;
                    }
                    return a.second < b.second;
                });
                const std::size_t limit = std::min(scores.size(), static_cast<std::size_t>(retrieval.vladTopK));
                top[row].reserve(limit);
                for (std::size_t index = 0; index < limit; ++index) {
                    top[row].push_back(static_cast<std::uint32_t>(scores[index].second));
                }
            }
            for (std::size_t row = 0; row < activeCount; ++row) {
                for (std::uint32_t column : top[row]) {
                    if (retrieval.vladMutualOnly) {
                        const auto& reverse = top[column];
                        if (std::find(reverse.begin(), reverse.end(), row) == reverse.end()) {
                            continue;
                        }
                    }
                    if (addPair(active[row], active[column])) {
                        plan.vladPairs += 1;
                    }
                }
            }
        }
    }

    const double allowed = retrieval.maxCandidateRatio * static_cast<double>(plan.totalPairs);
    if (static_cast<double>(plan.candidatePairs) > allowed) {
        plan.fallback = true;
        plan.fallbackReason = "candidateRatioExceeded";
        plan.pairs.clear();
        return plan;
    }
    plan.pairs.reserve(plan.candidatePairs);
    for (std::size_t left = 0; left < count; ++left) {
        for (std::size_t right = left + 1; right < count; ++right) {
            if (selected[pairIndex(left, right, count)] != 0) {
                plan.pairs.emplace_back(left, right);
            }
        }
    }
    return plan;
}

completionOutcome buildComponentCompletion(std::size_t photoCount, const std::vector<pairRecord>& records,
                                           const std::vector<char>& compared, const std::vector<char>& failed,
                                           const std::vector<std::pair<std::size_t, std::size_t>>& comparedPairs,
                                           std::size_t totalPairs, const analysisConfig& config) {
    completionOutcome outcome;
    if (!config.retrieval.componentCompletion || photoCount < 2) {
        return outcome;
    }
    std::vector<std::size_t> parent(photoCount);
    std::iota(parent.begin(), parent.end(), 0);
    for (const auto& [left, right] : comparedPairs) {
        const std::size_t slot = pairIndex(left, right, photoCount);
        if (slot >= records.size() || compared[slot] == 0) {
            continue;
        }
        if (records[slot].decision.verdict == pairVerdict::similar) {
            unite(parent, left, right);
        }
    }
    for (std::size_t index = 0; index < photoCount; ++index) {
        if (failed[index] != 0) {
            parent[index] = photoCount + index;
        }
    }
    for (std::size_t left = 0; left < photoCount; ++left) {
        if (failed[left] != 0) {
            continue;
        }
        for (std::size_t right = left + 1; right < photoCount; ++right) {
            if (failed[right] != 0) {
                continue;
            }
            if (findRoot(parent, left) != findRoot(parent, right)) {
                continue;
            }
            const std::size_t slot = pairIndex(left, right, photoCount);
            if (compared[slot] == 0) {
                outcome.pairs.emplace_back(left, right);
            }
        }
    }
    outcome.added = outcome.pairs.size();
    outcome.maxPairs = static_cast<std::size_t>(std::max(0, config.retrieval.componentCompletionMaxPairs));
    const double allowed = config.retrieval.maxCandidateRatio * static_cast<double>(totalPairs);
    if (outcome.added > outcome.maxPairs || static_cast<double>(outcome.added) > allowed) {
        outcome.budgetExceeded = true;
    }
    return outcome;
}

std::vector<std::pair<std::size_t, std::size_t>> selectAuditPairs(
    std::size_t photoCount, const std::vector<pairRecord>& records, const std::vector<char>& compared,
    const analysisConfig& config) {
    std::vector<std::pair<std::size_t, std::size_t>> result;
    if (config.retrieval.auditPermille <= 0 || config.retrieval.auditSampleMax <= 0 || photoCount < 2) {
        return result;
    }
    const std::size_t totalPairs = photoCount * (photoCount - 1) / 2;
    const std::size_t sampleCount = std::min(
        static_cast<std::size_t>(config.retrieval.auditSampleMax),
        std::max<std::size_t>(1, totalPairs * static_cast<std::size_t>(config.retrieval.auditPermille) / 1000));
    struct item {
        std::uint64_t hash;
        std::size_t left;
        std::size_t right;
    };
    std::vector<item> skipped;
    for (std::size_t left = 0; left < photoCount; ++left) {
        for (std::size_t right = left + 1; right < photoCount; ++right) {
            const std::size_t slot = pairIndex(left, right, photoCount);
            if (compared[slot] != 0) {
                continue;
            }
            skipped.push_back(item{pairHash(records[slot].first, records[slot].second), left, right});
        }
    }
    if (skipped.empty()) {
        return result;
    }
    std::sort(skipped.begin(), skipped.end(), [](const item& a, const item& b) {
        if (a.hash != b.hash) {
            return a.hash < b.hash;
        }
        if (a.left != b.left) {
            return a.left < b.left;
        }
        return a.right < b.right;
    });
    const std::size_t limit = std::min(sampleCount, skipped.size());
    result.reserve(limit);
    for (std::size_t index = 0; index < limit; ++index) {
        result.emplace_back(skipped[index].left, skipped[index].right);
    }
    std::sort(result.begin(), result.end());
    return result;
}

bool isTimeNeighborPair(const dayBatch& batch, std::size_t left, std::size_t right, const analysisConfig& config) {
    if (left >= batch.photos.size() || right >= batch.photos.size() || left == right) {
        return false;
    }
    if (left > right) {
        std::swap(left, right);
    }
    if (right - left > static_cast<std::size_t>(std::max(0, config.retrieval.timeNeighborsPerSide))) {
        return false;
    }
    const std::int64_t window = static_cast<std::int64_t>(config.retrieval.timeWindowSeconds);
    if (window <= 0) {
        return true;
    }
    return std::llabs(captureSeconds(batch.photos[left].captured) - captureSeconds(batch.photos[right].captured)) <= window;
}

}  // namespace pickpick::similarity
