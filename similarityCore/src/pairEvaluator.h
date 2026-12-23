// version: 1.0
// author: wilbur
// decription: 照片对比较：原始构图、局部对应、几何验证与对齐后的结构验证

#pragma once

#include "similarityCore/analysisConfig.h"
#include "similarityCore/pairRecord.h"
#include "photoFeatures.h"

namespace pickpick::similarity {

// 比较两张照片的构图、匹配关键点、验证几何关系并检查对齐后的结构差异。
// first 与 second 按 photoId 字典序传入，结果与传入顺序无关。
// RANSAC 随机种子由两个 photoId 派生，重复调用得到相同结果。
pairEvidence evaluatePair(const photoFeatures& first, const photoFeatures& second, const analysisConfig& config);

}  // namespace pickpick::similarity
