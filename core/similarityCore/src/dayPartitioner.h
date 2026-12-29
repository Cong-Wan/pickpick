// version: 1.0
// author: wilbur
// decription: 按拍摄日期分区并确定稳定顺序

#pragma once

#include <cstddef>
#include <string>
#include <vector>

#include "similarityCore/photoAsset.h"

namespace pickpick::similarity {

struct dayBatch {
    // "YYYY-MM-DD"；空串表示日期未知
    std::string dayKey;
    // 按拍摄时间和 photoId 排序
    std::vector<photoAsset> photos;
    // 拍摄时间回退到文件修改时间的照片数
    std::size_t timeFallbackCount = 0;
};

// 校验 photoId 唯一；按拍摄地日历日期分区；日期升序，日期未知排在最后。
// photoId 重复时抛出 std::invalid_argument。
std::vector<dayBatch> partitionByDay(const std::vector<photoAsset>& photos);

}  // namespace pickpick::similarity
