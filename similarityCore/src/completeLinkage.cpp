// version: 1.0
// author: wilbur
// decription: 完全链接层次聚类，只合并跨簇照片对全部合格的簇

#include "completeLinkage.h"

#include <algorithm>
#include <cstddef>
#include <limits>
#include <stdexcept>
#include <string>
#include <vector>

namespace pickpick::similarity {
namespace {

bool pairCountMatches(std::size_t photoCount, std::size_t pairCount) {
    if (photoCount < 2) {
        return pairCount == 0;
    }
    // photoCount 极大时 n * (n - 1) 会溢出，此时照片对数量不可能匹配
    if (photoCount > std::numeric_limits<std::size_t>::max() / (photoCount - 1)) {
        return false;
    }
    return photoCount * (photoCount - 1) / 2 == pairCount;
}

}  // namespace

std::vector<cluster> clusterByCompleteLinkage(const std::vector<pairRecord>& pairs, std::size_t photoCount) {
    if (!pairCountMatches(photoCount, pairs.size())) {
        throw std::invalid_argument("照片对数量与照片数不匹配: photoCount=" + std::to_string(photoCount) +
                                    ", pairs=" + std::to_string(pairs.size()));
    }

    // 簇以其最小成员下标为编号，簇对只使用 first < second 的那一半格子
    std::vector<double> linkScore(photoCount * photoCount, 0.0);
    std::vector<char> linkable(photoCount * photoCount, 0);
    for (std::size_t first = 0; first < photoCount; ++first) {
        for (std::size_t second = first + 1; second < photoCount; ++second) {
            const pairDecision& decision = pairs[pairIndex(first, second, photoCount)].decision;
            const std::size_t cell = first * photoCount + second;
            linkScore[cell] = decision.score;
            linkable[cell] = decision.verdict == pairVerdict::similar ? 1 : 0;
        }
    }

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

}  // namespace pickpick::similarity
