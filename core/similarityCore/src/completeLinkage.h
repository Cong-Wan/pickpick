// version: 1.1
// author: wilbur
// decription: 完全链接层次聚类，只合并跨簇照片对全部合格的簇

#pragma once

#include <cstddef>
#include <vector>

#include "similarityCore/pairRecord.h"

namespace pickpick::similarity {

struct cluster {
    // 当日排序后的照片下标，升序
    std::vector<std::size_t> members;
};

// 上三角行主序下标：i < j，photoCount 为当日照片数
inline std::size_t pairIndex(std::size_t first, std::size_t second, std::size_t photoCount) {
    return first * photoCount - first * (first + 1) / 2 + (second - first - 1);
}

// 每张照片初始为一个簇。只有两个簇之间的全部照片对都判为 similar 时才允许合并，
// 合并优先级取跨簇最低综合分，分数相同时按最小成员下标确定先后。
// pairs 的长度必须等于 photoCount * (photoCount - 1) / 2，否则抛出 std::invalid_argument。
// 返回值包含全部照片，每个下标恰好出现一次。
std::vector<cluster> clusterByCompleteLinkage(const std::vector<pairRecord>& pairs, std::size_t photoCount);

// 稀疏记录版本：只提供已完整比较记录及其按升序排列的 pairIndex；未出现的照片对按不可合并边处理。
std::vector<cluster> clusterByCompleteLinkageSparse(const std::vector<pairRecord>& pairs, const std::vector<std::size_t>& pairSlots,
                                                     std::size_t photoCount);

}  // namespace pickpick::similarity
