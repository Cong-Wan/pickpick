// version: 1.3
// author: wilbur
// decription: 完全链接层次聚类，支持完整记录与稀疏已比较记录，未比较对按不可合并边处理

#include "completeLinkage.h"

#include <algorithm>
#include <cstddef>
#include <limits>
#include <stdexcept>
#include <string>
#include <vector>

namespace pickpick::similarity {
namespace {

std::size_t totalPairCount(std::size_t photoCount, const char* message) {
    if (photoCount < 2) {
        return 0;
    }
    if (photoCount > std::numeric_limits<std::size_t>::max() / (photoCount - 1)) {
        throw std::invalid_argument(message);
    }
    return photoCount * (photoCount - 1) / 2;
}

bool pairCountMatches(std::size_t photoCount, std::size_t pairCount) {
    if (photoCount < 2) {
        return pairCount == 0;
    }
    if (photoCount > std::numeric_limits<std::size_t>::max() / (photoCount - 1)) {
        return false;
    }
    return photoCount * (photoCount - 1) / 2 == pairCount;
}

struct linkageGraph {
    std::vector<double> score;
    std::vector<char> linkable;
};

std::pair<std::size_t, std::size_t> indicesOfSlot(std::size_t slot, std::size_t photoCount) {
    const auto rowStart = [photoCount](std::size_t row) {
        return row * photoCount - row * (row + 1) / 2;
    };
    std::size_t low = 0;
    std::size_t high = photoCount - 1;
    while (low + 1 < high) {
        const std::size_t mid = low + (high - low) / 2;
        if (rowStart(mid) <= slot) {
            low = mid;
        } else {
            high = mid;
        }
    }
    const std::size_t second = low + 1 + (slot - rowStart(low));
    return {low, second};
}

std::vector<cluster> clusterFromGraph(linkageGraph graph, std::size_t photoCount) {
    std::vector<double>& linkScore = graph.score;
    std::vector<char>& linkable = graph.linkable;
    const auto cellOf = [photoCount](std::size_t left, std::size_t right) {
        return left < right ? left * photoCount + right : right * photoCount + left;
    };

    std::vector<std::vector<std::size_t>> members(photoCount);
    std::vector<std::size_t> active;
    active.reserve(photoCount);
    for (std::size_t index = 0; index < photoCount; ++index) {
        members[index].push_back(index);
        active.push_back(index);
    }

    while (active.size() > 1) {
        bool found = false;
        std::size_t bestFirstPosition = 0;
        std::size_t bestSecondPosition = 0;
        double bestScore = 0;
        for (std::size_t firstPosition = 0; firstPosition < active.size(); ++firstPosition) {
            const std::size_t first = active[firstPosition];
            const double* scoreRow = linkScore.data() + first * photoCount;
            const char* linkableRow = linkable.data() + first * photoCount;
            for (std::size_t secondPosition = firstPosition + 1; secondPosition < active.size(); ++secondPosition) {
                const std::size_t second = active[secondPosition];
                if (linkableRow[second] == 0) {
                    continue;
                }
                const double score = scoreRow[second];
                // active 升序，保留首个最高分即得到字典序最小的簇对
                if (!found || score > bestScore) {
                    found = true;
                    bestScore = score;
                    bestFirstPosition = firstPosition;
                    bestSecondPosition = secondPosition;
                }
            }
        }
        if (!found) {
            break;
        }

        const std::size_t keep = active[bestFirstPosition];
        const std::size_t absorbed = active[bestSecondPosition];
        members[keep].insert(members[keep].end(), members[absorbed].begin(), members[absorbed].end());
        std::sort(members[keep].begin(), members[keep].end());
        members[absorbed].clear();
        active.erase(active.begin() + static_cast<std::ptrdiff_t>(bestSecondPosition));

        for (std::size_t other : active) {
            if (other == keep) {
                continue;
            }
            const std::size_t mergedCell = cellOf(keep, other);
            const std::size_t absorbedCell = cellOf(absorbed, other);
            linkScore[mergedCell] = std::min(linkScore[mergedCell], linkScore[absorbedCell]);
            linkable[mergedCell] = (linkable[mergedCell] != 0 && linkable[absorbedCell] != 0) ? 1 : 0;
        }
    }

    std::vector<cluster> clusters;
    clusters.reserve(active.size());
    for (std::size_t clusterId : active) {
        cluster result;
        result.members = std::move(members[clusterId]);
        clusters.push_back(std::move(result));
    }
    return clusters;
}

}  // namespace

std::vector<cluster> clusterByCompleteLinkage(const std::vector<pairRecord>& pairs, std::size_t photoCount) {
    if (!pairCountMatches(photoCount, pairs.size())) {
        throw std::invalid_argument("照片对数量与照片数不匹配: photoCount=" + std::to_string(photoCount) +
                                    ", pairs=" + std::to_string(pairs.size()));
    }
    linkageGraph graph;
    graph.score.assign(photoCount * photoCount, 0.0);
    graph.linkable.assign(photoCount * photoCount, 0);
    for (std::size_t first = 0; first < photoCount; ++first) {
        for (std::size_t second = first + 1; second < photoCount; ++second) {
            const pairDecision& decision = pairs[pairIndex(first, second, photoCount)].decision;
            const std::size_t cell = first * photoCount + second;
            graph.score[cell] = decision.score;
            graph.linkable[cell] = decision.verdict == pairVerdict::similar ? 1 : 0;
        }
    }
    return clusterFromGraph(std::move(graph), photoCount);
}

std::vector<cluster> clusterByCompleteLinkageSparse(const std::vector<pairRecord>& pairs, const std::vector<std::size_t>& pairSlots,
                                                    std::size_t photoCount) {
    if (pairSlots.size() != pairs.size()) {
        throw std::invalid_argument("稀疏照片对记录与下标表长度不一致: pairs=" + std::to_string(pairs.size()) +
                                    ", slots=" + std::to_string(pairSlots.size()));
    }
    const std::size_t total = totalPairCount(photoCount, "照片数导致照片对数量溢出");
    std::size_t previous = 0;
    bool hasPrevious = false;
    linkageGraph graph;
    graph.score.assign(photoCount * photoCount, 0.0);
    graph.linkable.assign(photoCount * photoCount, 0);
    for (std::size_t index = 0; index < pairs.size(); ++index) {
        const std::size_t slot = pairSlots[index];
        if (slot >= total) {
            throw std::invalid_argument("稀疏照片对下标越界: slot=" + std::to_string(slot));
        }
        if (hasPrevious && slot <= previous) {
            throw std::invalid_argument("稀疏照片对下标未严格递增: slot=" + std::to_string(slot));
        }
        hasPrevious = true;
        previous = slot;
        const auto [first, second] = indicesOfSlot(slot, photoCount);
        const pairDecision& decision = pairs[index].decision;
        const std::size_t cell = first * photoCount + second;
        graph.score[cell] = decision.score;
        graph.linkable[cell] = decision.verdict == pairVerdict::similar ? 1 : 0;
    }
    return clusterFromGraph(std::move(graph), photoCount);
}

}  // namespace pickpick::similarity
