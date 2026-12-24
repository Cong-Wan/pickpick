// version: 1.1
// author: wilbur
// decription: 由簇生成当天的分组快照

#pragma once

#include <vector>

#include "similarityCore/dayResult.h"
#include "similarityCore/pairRecord.h"
#include "dayPartitioner.h"
#include "completeLinkage.h"

namespace pickpick::similarity {

// 包含至少两张照片的簇生成相似组，单张簇汇入正常组。
// 相似组按首张拍摄时间排列，成员按拍摄时间排列。
// 任一 photoId 未恰好出现一次时抛出 std::logic_error。
dayResult assembleDay(const dayBatch& batch, const std::vector<cluster>& clusters, const std::vector<pairRecord>& pairs,
                      const std::vector<photoSummary>& summaries, const std::vector<failedPhoto>& failures);

// 稀疏记录版本：pairs 与 pairSlots 同长且按 pairSlots 严格递增。
dayResult assembleDaySparse(const dayBatch& batch, const std::vector<cluster>& clusters, const std::vector<pairRecord>& pairs,
                            const std::vector<std::size_t>& pairSlots, const std::vector<photoSummary>& summaries,
                            const std::vector<failedPhoto>& failures);

}  // namespace pickpick::similarity
