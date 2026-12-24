// version: 1.2
// author: wilbur
// decription: 拍摄日分组快照的数据契约

#pragma once

#include <cstddef>
#include <string>
#include <vector>

#include "similarityCore/pairRecord.h"
#include "similarityCore/photoAsset.h"

namespace pickpick::similarity {

struct similarGroup {
    // 由图库、拍摄日和排序后的成员 ID 生成
    std::string groupId;
    // 按拍摄时间排列
    std::vector<PhotoId> members;
    double minPairScore = 0;
    // 组内综合分最低的照片对
    PhotoId minPairFirst;
    PhotoId minPairSecond;
};

struct failedPhoto {
    PhotoId photoId;
    std::string reason;
};

struct retrievalDiagnostics {
    std::string mode = "full";
    std::size_t totalPairs = 0;
    std::size_t comparedPairs = 0;
    std::size_t skippedPairs = 0;
    std::size_t candidatePairs = 0;
    std::size_t componentCompletionPairs = 0;
    std::size_t auditPairs = 0;
    std::size_t timePairs = 0;
    std::size_t layoutPairs = 0;
    std::size_t vladPairs = 0;
    std::size_t pHashPairs = 0;
    std::string indexMode = "exact";
    std::string indexVersion = "vlad-exact-v1";
    std::string fallbackReason;
};

struct photoSummary {
    PhotoId photoId;
    bool analyzed = false;
    sourceKind usedSource = sourceKind::jpeg;
    int sourceWidth = 0;
    int sourceHeight = 0;
    int keypoints = 0;
    int weakKeypoints = 0;
    photoQuality quality;
};

// 一个拍摄日的分组快照。每个 photoId 恰好出现一次：相似组成员或正常组成员。
struct dayResult {
    // "YYYY-MM-DD"；空串表示日期未知
    std::string dayKey;
    std::vector<PhotoId> normalMembers;
    std::vector<similarGroup> similarGroups;
    std::vector<failedPhoto> failures;
    // 当日全部照片，按拍摄时间和 ID 排列
    std::vector<photoSummary> photos;
    // 拍摄时间回退到文件修改时间的照片数
    std::size_t timeFallbackCount = 0;
    // 当日已完整比较的照片对记录，按 pairSlots 严格升序排列；跳过对不保存占位记录
    std::vector<pairRecord> pairs;
    // 与 pairs 同长，对应上三角 pairIndex；稀疏记录查找与校验使用
    std::vector<std::size_t> pairSlots;
    retrievalDiagnostics retrieval;
};

}  // namespace pickpick::similarity
