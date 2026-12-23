// version: 1.0
// author: wilbur
// decription: 重复检测的入口接口、进度与取消

#pragma once

#include <atomic>
#include <cstddef>
#include <functional>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#include "similarityCore/analysisConfig.h"
#include "similarityCore/dayResult.h"
#include "similarityCore/imageSource.h"
#include "similarityCore/pairRecord.h"
#include "similarityCore/photoAsset.h"

namespace pickpick::similarity {

struct analysisProgress {
    std::size_t daysTotal = 0;
    std::size_t daysDone = 0;
    std::size_t photosTotal = 0;
    std::size_t photosDone = 0;
    std::size_t pairsTotal = 0;
    std::size_t pairsDone = 0;
};

using progressCallback = std::function<void(const analysisProgress&)>;

// 取消信号。取消后 analyze 抛出 analysisCancelled，不返回部分结果。
class cancelToken {
public:
    void cancel() noexcept { flag_.store(true, std::memory_order_relaxed); }
    bool cancelled() const noexcept { return flag_.load(std::memory_order_relaxed); }

private:
    std::atomic<bool> flag_{false};
};

class analysisCancelled : public std::runtime_error {
public:
    explicit analysisCancelled(const std::string& message) : std::runtime_error(message) {}
};

struct analysisRequest {
    std::vector<photoAsset> photos;
    analysisConfig config;
    std::shared_ptr<imageSource> source;
    // 可为空；在线程池的工作线程中调用
    progressCallback progress;
    // 可为空
    cancelToken* cancel = nullptr;
};

struct analysisResult {
    // 按日期升序排列，日期未知排在最后
    std::vector<dayResult> days;
    std::string algorithmVersion;
    std::string featureFingerprint;
    std::string evidenceFingerprint;
    std::string configFingerprint;
};

// 对整批照片按拍摄日分析并分组。
// 抛出 std::invalid_argument（配置或照片清单不合法）与 analysisCancelled。
analysisResult analyze(const analysisRequest& request);

// 仅凭照片清单与已有照片对记录重新评分和聚类，不访问图像。
// 记录缺失的照片对按 unavailable 处理。
std::vector<dayResult> rescore(const std::vector<photoAsset>& photos, const std::vector<pairRecord>& records, const analysisConfig& config);

}  // namespace pickpick::similarity
