// version: 1.0
// author: wilbur
// decription: 版本化 VLAD 近邻检索：小规模精确余弦扫描与大规模确定性 HNSW 索引

#pragma once

#include <cstddef>
#include <string>
#include <vector>

namespace pickpick::similarity {

struct vladNeighborSelection {
    // 每行按相似度降序、下标升序排列的邻居下标；不包含自身
    std::vector<std::vector<std::uint32_t>> neighbors;
    std::string indexMode = "exact";
    std::string indexVersion = "vlad-exact-v1";
    bool approximate = false;
};

// vectors 为按行排列的 L2 归一化 VLAD 向量；count 不超过 exactPhotos 时执行精确扫描，
// 超过时构建 M=16、efConstruction=200 的确定性 HNSW 索引并按行查询 topK。
vladNeighborSelection searchVladNeighbors(const float* vectors, std::size_t count, std::size_t dims, int topK,
                                          int exactPhotos);

}  // namespace pickpick::similarity
