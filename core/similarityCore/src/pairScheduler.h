// version: 1.2
// author: wilbur
// decription: 枚举同日照片对，按内存预算分块，调度比较与结果写入

#pragma once

#include <string>
#include <vector>

#include "similarityCore/analysisConfig.h"
#include "similarityCore/dayResult.h"
#include "similarityCore/imageSource.h"
#include "similarityCore/pairRecord.h"
#include "similarityCore/similarityAnalyzer.h"
#include "dayPartitioner.h"

namespace pickpick::similarity {

class matcherRunState;

struct dayAnalysis {
    // 已完整比较的照片对记录，按 pairSlots 严格升序排列
    std::vector<pairRecord> pairs;
    // 与 pairs 同长的上三角 pairIndex
    std::vector<std::size_t> pairSlots;
    // 与 batch.photos 同序
    std::vector<photoSummary> summaries;
    std::vector<failedPhoto> failures;
    retrievalDiagnostics retrieval;
};

// 提取当日全部单图特征并比较全部照片对。
// progressState 由调用方维护跨日累计，本函数只增加其中的 photosDone 与 pairsDone。
// 取消时抛出 analysisCancelled，此时不返回部分结果。
dayAnalysis analyzeDayPairs(const dayBatch& batch, imageSource& source, const analysisConfig& config, matcherRunState* matcherRuntime,
                            const cancelToken* cancel, const progressCallback& progress, analysisProgress& progressState);

}  // namespace pickpick::similarity
