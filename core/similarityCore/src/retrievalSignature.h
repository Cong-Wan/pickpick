// version: 1.0
// author: wilbur
// decription: 由单图 RootSIFT 描述子生成版本化 VLAD 向量与感知哈希签名

#pragma once

#include <cstdint>
#include <vector>

#include "similarityCore/analysisConfig.h"
#include "photoFeatures.h"

namespace pickpick::similarity {

struct retrievalSignature {
    // K=64 个中心残差拼接，已做簇内归一化、符号平方根与全局 L2 归一化
    std::vector<float> vlad;
    std::uint64_t pHash = 0;
    std::uint64_t dHash = 0;
    bool weakTextureUsed = false;
    bool hasDescriptors = false;
};

// 签名只依赖已提取的 RootSIFT 描述子与配准灰度视图，不触发解码
retrievalSignature buildRetrievalSignature(const photoFeatures& features);

}  // namespace pickpick::similarity
