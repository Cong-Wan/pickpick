// version: 1.0
// author: wilbur
// decription: 可选的近邻搜索后端接口、候选数据契约与匹配诊断计数

#pragma once

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace pickpick::similarity {

class cancelToken;

// 只读 RootSIFT 描述子矩阵视图，行主序；相邻行起点相隔 rowStride 个 float
struct descriptorView {
    const float* data = nullptr;
    int rows = 0;
    int columns = 0;
    std::size_t rowStride = 0;
};

// 单行内按（平方距离，原始索引）升序保留的候选
struct neighborCandidate {
    int index = -1;
    float distanceSquared = 0.0f;
};

// 一个方向的 GPU 候选结果。仅传回前 8 名与第 9 名边界，不传回完整距离矩阵
struct neighborDirectionResult {
    static constexpr int kMaxCandidates = 8;

    int rows = 0;
    int trainRows = 0;
    // 每行实际候选数：min(kMaxCandidates, trainRows)
    int candidateCount = 0;
    // 长度 rows * kMaxCandidates，未使用槽 index = -1
    std::vector<neighborCandidate> candidates;
    // 长度 rows；trainRows > kMaxCandidates 时为第 9 名平方距离，否则为 +inf
    std::vector<float> boundaryDistanceSquared;
};

// 一对描述子的双向候选搜索结果
struct neighborPairResult {
    neighborDirectionResult forward;   // first -> second
    neighborDirectionResult backward;  // second -> first
    std::uint64_t commandBuffers = 0;
    std::uint64_t dispatches = 0;
    bool succeeded = false;
    bool cancelled = false;
    std::string error;
};

// 可选的 C++ 近邻搜索接口；只接收只读描述子与取消信号，输出候选索引和误差判断所需边界
class neighborMatcher {
public:
    virtual ~neighborMatcher() = default;
    virtual std::string backendName() const = 0;
    virtual std::string backendVersion() const = 0;
    virtual std::string shaderSource() const { return {}; }
    virtual std::string deviceName() const { return {}; }
    // 在同一命令缓冲内完成两个方向；取消时 cancelled=true，设备或命令失败时 error 非空
    virtual bool searchPair(const descriptorView& first, const descriptorView& second, const cancelToken* cancel,
                            neighborPairResult& result) = 0;
};

// analysisRequest 携带的后端选择与初始化失败说明；不参与算法与配置指纹
struct neighborMatcherSelection {
    std::shared_ptr<neighborMatcher> matcher;
    std::string requestedBackend = "cpu";
    std::string fallbackReason;
};

// 单次分析的执行后端诊断，独立于算法指纹与选片状态
struct matcherDiagnostics {
    std::string requestedBackend = "cpu";
    std::string backend = "cpu";
    std::string version = "cpu-bfmatcher-v1";
    std::string shaderSource = "none";
    std::string device = "cpu";
    std::string fallbackReason;
    std::uint64_t commandBuffers = 0;
    std::uint64_t dispatches = 0;
    std::uint64_t pairsProcessed = 0;
    std::uint64_t gpuPairs = 0;
    std::uint64_t fallbackPairs = 0;
    std::uint64_t rowsProcessed = 0;
    std::uint64_t gpuRows = 0;
    std::uint64_t verifiedRows = 0;
    std::uint64_t cpuFallbackRows = 0;
    double cpuFallbackRatio = 0.0;
};

}  // namespace pickpick::similarity
