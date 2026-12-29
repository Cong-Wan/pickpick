// version: 1.0
// author: wilbur
// decription: 评估照片对证据的可靠性，输出判定、分数和原因

#pragma once

#include "similarityCore/analysisConfig.h"
#include "similarityCore/pairRecord.h"
#include "similarityCore/photoAsset.h"

namespace pickpick::similarity {

// 两张逻辑照片的源文件集合逐字节确认相同：文件数量相同，且按（种类, 摘要）一一对应。
// 任一文件缺少摘要时返回假。
bool hasIdenticalSource(const photoAsset& first, const photoAsset& second);

// 先检查可用证据和明确冲突，再按自适应融合计算综合分并判定。
pairDecision decidePair(const pairEvidence& evidence, const analysisConfig& config);

}  // namespace pickpick::similarity
