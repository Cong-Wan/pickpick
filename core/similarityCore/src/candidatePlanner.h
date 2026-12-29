// version: 1.1
// author: wilbur
// decription: 日照片候选计划、通道候选生成、连通分量补比与审计抽样

#pragma once

#include <cstddef>
#include <string>
#include <utility>
#include <vector>

#include "similarityCore/analysisConfig.h"
#include "similarityCore/dayResult.h"
#include "similarityCore/pairRecord.h"
#include "dayPartitioner.h"
#include "photoFeatures.h"
#include "retrievalSignature.h"

namespace pickpick::similarity {

struct candidatePlan {
    // 按 pairIndex 升序排列的候选下标对
    std::vector<std::pair<std::size_t, std::size_t>> pairs;
    std::size_t totalPairs = 0;
    std::size_t candidatePairs = 0;
    std::size_t timePairs = 0;
    std::size_t layoutPairs = 0;
    std::size_t vladPairs = 0;
    std::size_t pHashPairs = 0;
    std::string indexMode = "exact";
    std::string indexVersion = "vlad-exact-v1";
    bool fallback = false;
    std::string fallbackReason;
};

candidatePlan buildCandidatePlan(const dayBatch& batch, const std::vector<const photoFeatures*>& features,
                                 const std::vector<const retrievalSignature*>& signatures,
                                 const std::vector<char>& failed, const analysisConfig& config);

struct completionOutcome {
    std::vector<std::pair<std::size_t, std::size_t>> pairs;
    std::size_t added = 0;
    bool budgetExceeded = false;
    std::size_t maxPairs = 0;
};

completionOutcome buildComponentCompletion(std::size_t photoCount, const std::vector<pairRecord>& comparedRecords,
                                           const std::vector<std::pair<std::size_t, std::size_t>>& comparedPairs,
                                           const std::vector<char>& compared, const std::vector<char>& failed,
                                           std::size_t totalPairs, const analysisConfig& config);

std::vector<std::pair<std::size_t, std::size_t>> selectAuditPairs(
    std::size_t photoCount, const std::vector<PhotoId>& orderedIds, const std::vector<char>& compared,
    const analysisConfig& config);

bool isTimeNeighborPair(const dayBatch& batch, std::size_t left, std::size_t right, const analysisConfig& config);

}  // namespace pickpick::similarity
