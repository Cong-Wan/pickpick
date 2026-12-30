// version: 1.3
// author: wilbur
// decription: neighborMatcher 的 CUDA 距离矩阵、双向 top9、显存工作区复用、取消处理与稳定 UTF-8 诊断

#include "cuda_neighbor_matcher.h"
#include "utf8Prefix.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <cuda_runtime.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <limits>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "similarityCore/similarityAnalyzer.h"

// nvcc 13.5 按系统代码页解释普通窄字面量与 u8 通用字符名；实测 u8 通用字符名会
// 二次编码，中文字符串继续使用显式 UTF-8 字节并附原文注释，确保字节稳定且可维护。

namespace {

constexpr int kColumns = 128;
constexpr int kKept = 8;
constexpr int kRanked = 9;
constexpr int kQueueDepth = 2;
constexpr std::size_t kMinimumFreeBytes = 32ull * 1024ull * 1024ull;
constexpr std::size_t kMaximumWorkspaceBytes = 64ull * 1024ull * 1024ull;
constexpr int kTileRows = 8;
constexpr int kTileColumns = 32;
constexpr int kSelectionThreads = 128;
constexpr int kWarpSize = 32;

// 每条常量末尾/分段注释给出原文，便于核对显式 UTF-8 字节。
constexpr char kUtf8NoNvidiaDriver[] = "\xe6\xb2\xa1\xe6\x9c\x89 NVIDIA \xe9\xa9\xb1\xe5\x8a\xa8";  // 没有 NVIDIA 驱动
constexpr char kUtf8DeviceSelectFailed[] = "CUDA \xe8\xae\xbe\xe5\xa4\x87\xe6\x97\xa0\xe6\xb3\x95\xe9\x80\x89\xe4\xb8\xad";  // CUDA 设备无法选中
constexpr char kUtf8StreamCreateFailed[] = "CUDA \xe6\xb5\x81\xe5\x88\x9b\xe5\xbb\xba\xe5\xa4\xb1\xe8\xb4\xa5";  // CUDA 流创建失败
constexpr char kUtf8MinimalKernelFailed[] = "CUDA \xe6\x9c\x80\xe5\xb0\x8f\xe5\x86\x85\xe6\xa0\xb8\xe5\xa4\xb1\xe8\xb4\xa5";  // CUDA 最小内核失败
constexpr char kUtf8MinimalKernelFailedDetail[] = "CUDA \xe6\x9c\x80\xe5\xb0\x8f\xe5\x86\x85\xe6\xa0\xb8\xe5\xa4\xb1\xe8\xb4\xa5: ";  // CUDA 最小内核失败:（含冒号空格）
constexpr char kUtf8NoUsableDevice[] =
    "\xe6\xb2\xa1\xe6\x9c\x89"  // 没有
    "\xe5\x8f\xaf\xe7\x94\xa8\xe7\x9a\x84 NVIDIA "  // 可用的 NVIDIA（末尾空格）
    "\xe8\xae\xbe\xe5\xa4\x87";  // 设备
constexpr char kUtf8DeviceEnumerationFailed[] = "CUDA \xe8\xae\xbe\xe5\xa4\x87\xe6\x9e\x9a\xe4\xb8\xbe\xe5\xa4\xb1\xe8\xb4\xa5: ";  // CUDA 设备枚举失败:（含冒号空格）
constexpr char kUtf8NoCapableDevice[] =
    "\xe6\xb2\xa1\xe6\x9c\x89"  // 没有
    "\xe8\xae\xa1\xe7\xae\x97\xe8\x83\xbd\xe5\x8a\x9b"  // 计算能力
    "\xe4\xb8\x8d\xe4\xbd\x8e\xe4\xba\x8e 6.1 "  // 不低于 6.1（末尾空格）
    "\xe7\x9a\x84 NVIDIA "  // 的 NVIDIA（末尾空格）
    "\xe8\xae\xbe\xe5\xa4\x87";  // 设备
constexpr char kUtf8NeighborPrefix[] = "CUDA \xe8\xbf\x91\xe9\x82\xbb";  // CUDA 近邻
constexpr char kUtf8FailureSuffix[] = "\xe5\xa4\xb1\xe8\xb4\xa5: ";  // 失败:（含冒号空格）
constexpr char kUtf8InvalidDescriptor[] =
    "CUDA "
    "\xe8\xbf\x91\xe9\x82\xbb"  // 近邻
    "\xe8\xbe\x93\xe5\x85\xa5"  // 输入
    "\xe6\x8f\x8f\xe8\xbf\xb0\xe5\xad\x90"  // 描述子
    "\xe6\x97\xa0\xe6\x95\x88";  // 无效
constexpr char kUtf8InvalidOrOverLimit[] =
    "CUDA "
    "\xe8\xbf\x91\xe9\x82\xbb"  // 近邻
    "\xe8\xbe\x93\xe5\x85\xa5"  // 输入
    "\xe6\x97\xa0\xe6\x95\x88"  // 无效
    "\xe6\x88\x96"  // 或
    "\xe8\xb6\x85\xe8\xbf\x87"  // 超过
    "\xe6\x98\xbe\xe5\xad\x98"  // 显存
    "\xe9\xa2\x9d\xe5\xba\xa6";  // 额度
constexpr char kUtf8InvalidDescriptorOrStride[] =
    "CUDA "
    "\xe8\xbf\x91\xe9\x82\xbb"  // 近邻
    "\xe8\xbe\x93\xe5\x85\xa5"  // 输入
    "\xe6\x8f\x8f\xe8\xbf\xb0\xe5\xad\x90"  // 描述子
    "\xe6\x88\x96"  // 或
    "\xe8\xa1\x8c\xe6\xad\xa5\xe9\x95\xbf"  // 行步长
    "\xe6\x97\xa0\xe6\x95\x88";  // 无效
constexpr char kUtf8NeighborClosed[] = "CUDA \xe8\xbf\x91\xe9\x82\xbb\xe5\xb7\xb2\xe5\x85\xb3\xe9\x97\xad";  // CUDA 近邻已关闭
constexpr char kUtf8StageAllocate[] = "\xe5\x88\x86\xe9\x85\x8d";  // 分配
constexpr char kUtf8StageUpload[] = "\xe4\xb8\x8a\xe4\xbc\xa0";  // 上传
constexpr char kUtf8StageExecute[] = "\xe6\x89\xa7\xe8\xa1\x8c";  // 执行
constexpr char kUtf8StageReadback[] = "\xe5\x9b\x9e\xe8\xaf\xbb";  // 回读
constexpr char kUtf8ProbeFailed[] = "CUDA \xe8\xbf\x91\xe9\x82\xbb\xe6\x8e\xa2\xe6\xb5\x8b\xe5\xa4\xb1\xe8\xb4\xa5";  // CUDA 近邻探测失败
constexpr char kUtf8InitFailed[] = "CUDA \xe8\xbf\x91\xe9\x82\xbb\xe5\x88\x9d\xe5\xa7\x8b\xe5\x8c\x96\xe5\xa4\xb1\xe8\xb4\xa5";  // CUDA 近邻初始化失败

struct rankedCandidate {
    int index;
    float distance;
};

// Each thread computes one matrix entry. Descriptor tiles are loaded once
// per block into padded shared arrays, with adjacent threads reading adjacent
// training rows. Preserve the original eight ordered float accumulators.
__global__ void distanceMatrix(const float* first, int firstRows, const float* second, int secondRows, float* matrix) {
    __shared__ float firstTile[kColumns][kTileRows + 1];
    __shared__ float secondTile[kColumns][kTileColumns + 1];
    const int firstBase = static_cast<int>(blockIdx.y) * kTileRows;
    const int secondBase = static_cast<int>(blockIdx.x) * kTileColumns;
    const int thread = static_cast<int>(threadIdx.y) * kTileColumns + static_cast<int>(threadIdx.x);
    constexpr int threads = kTileRows * kTileColumns;
    for (int item = thread; item < kTileRows * kColumns; item += threads) {
        const int row = item / kColumns;
        const int column = item % kColumns;
        firstTile[column][row] = firstBase + row < firstRows ? first[(firstBase + row) * kColumns + column] : 0.0f;
    }
    for (int item = thread; item < kTileColumns * kColumns; item += threads) {
        const int row = item / kColumns;
        const int column = item % kColumns;
        secondTile[column][row] = secondBase + row < secondRows ? second[(secondBase + row) * kColumns + column] : 0.0f;
    }
    __syncthreads();
    const int row = firstBase + static_cast<int>(threadIdx.y);
    const int col = secondBase + static_cast<int>(threadIdx.x);
    if (row >= firstRows || col >= secondRows) {
        return;
    }
    float sums[8] = {};
#pragma unroll
    for (int offset = 0; offset < kColumns; offset += 8) {
#pragma unroll
        for (int lane = 0; lane < 8; ++lane) {
            const float delta = firstTile[offset + lane][threadIdx.y] - secondTile[offset + lane][threadIdx.x];
            sums[lane] += delta * delta;
        }
    }
    matrix[static_cast<std::size_t>(row) * secondRows + col] =
        ((sums[0] + sums[1]) + (sums[2] + sums[3])) + ((sums[4] + sums[5]) + (sums[6] + sums[7]));
}

__device__ bool rankedBefore(const rankedCandidate& left, const rankedCandidate& right) {
    return left.index >= 0 && (right.index < 0 || left.distance < right.distance ||
                              (left.distance == right.distance && left.index < right.index));
}

// A warp owns a query in either direction. Each lane maintains its local
// top nine, then the warp merges the lists with the same tie-breaking rule.
__global__ void selectTop9(const float* matrix, int firstRows, int secondRows, rankedCandidate* output) {
    const int row = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x) / kWarpSize;
    if (row >= firstRows + secondRows) {
        return;
    }
    const int lane = static_cast<int>(threadIdx.x) % kWarpSize;
    const bool forward = row < firstRows;
    const int query = forward ? row : row - firstRows;
    const int trainRows = forward ? secondRows : firstRows;
    rankedCandidate best[kRanked];
#pragma unroll
    for (int slot = 0; slot < kRanked; ++slot) {
        best[slot] = {-1, INFINITY};
    }
    for (int train = lane; train < trainRows; train += kWarpSize) {
        const std::size_t offset = forward ? static_cast<std::size_t>(query) * secondRows + train :
                                             static_cast<std::size_t>(train) * secondRows + query;
        rankedCandidate next = {train, matrix[offset]};
        if (!isfinite(next.distance) || !rankedBefore(next, best[kRanked - 1])) {
            continue;
        }
#pragma unroll
        for (int slot = 0; slot < kRanked; ++slot) {
            if (rankedBefore(next, best[slot])) {
                const rankedCandidate previous = best[slot];
                best[slot] = next;
                next = previous;
            }
        }
    }
    constexpr unsigned mask = 0xffffffffu;
#pragma unroll
    for (int slot = 0; slot < kRanked; ++slot) {
        rankedCandidate winner = best[0];
#pragma unroll
        for (int offset = kWarpSize / 2; offset > 0; offset /= 2) {
            const rankedCandidate other = {__shfl_down_sync(mask, winner.index, offset),
                                           __shfl_down_sync(mask, winner.distance, offset)};
            if (rankedBefore(other, winner)) {
                winner = other;
            }
        }
        const int winningIndex = __shfl_sync(mask, winner.index, 0);
        if (lane == 0) {
            output[static_cast<std::size_t>(row) * kRanked + slot] = winner;
        }
        if (winningIndex >= 0 && best[0].index == winningIndex) {
#pragma unroll
            for (int next = 0; next < kRanked - 1; ++next) {
                best[next] = best[next + 1];
            }
            best[kRanked - 1] = {-1, INFINITY};
        }
    }
}

__global__ void probeKernel() {}

// 容量包含结尾 NUL；截断时回退到 UTF-8 字符起始边界，避免输出半个多字节字符。
void copyPodText(char* destination, int capacity, const std::string& text) {
    if (destination == nullptr || capacity <= 0) {
        return;
    }
    const auto length = pickpick::win::utf8PrefixLength(text, static_cast<std::size_t>(capacity - 1));
    if (length > 0) {
        std::memcpy(destination, text.data(), length);
    }
    destination[length] = '\0';
}

struct deviceChoice {
    bool usable = false;
    int ordinal = 0;
    int major = 0;
    int minor = 0;
    char name[128] = {};
    std::string failure = kUtf8NoNvidiaDriver;
};

bool launchProbe(int ordinal, std::string& failure) {
    if (cudaSetDevice(ordinal) != cudaSuccess) {
        failure = kUtf8DeviceSelectFailed;
        return false;
    }
    cudaStream_t stream = nullptr;
    if (cudaStreamCreate(&stream) != cudaSuccess) {
        failure = kUtf8StreamCreateFailed;
        return false;
    }
    probeKernel<<<1, 1, 0, stream>>>();
    const cudaError_t launched = cudaGetLastError();
    const cudaError_t synced = launched == cudaSuccess ? cudaStreamSynchronize(stream) : launched;
    cudaStreamDestroy(stream);
    if (synced != cudaSuccess) {
        failure = std::string(kUtf8MinimalKernelFailedDetail) + cudaGetErrorString(synced);
        return false;
    }
    return true;
}

deviceChoice chooseDevice() {
    deviceChoice choice;
    HMODULE driver = LoadLibraryA("nvcuda.dll");
    if (driver == nullptr) {
        choice.failure = kUtf8NoNvidiaDriver;
        return choice;
    }
    int count = 0;
    const cudaError_t counted = cudaGetDeviceCount(&count);
    if (counted != cudaSuccess || count <= 0) {
        choice.failure = counted == cudaSuccess ? std::string(kUtf8NoUsableDevice) :
                                                   std::string(kUtf8DeviceEnumerationFailed) + cudaGetErrorString(counted);
        return choice;
    }
    struct candidate {
        int ordinal = 0;
        int major = 0;
        int minor = 0;
        std::size_t freeBytes = 0;
        char name[128] = {};
    };
    std::vector<candidate> candidates;
    for (int ordinal = 0; ordinal < count; ++ordinal) {
        cudaDeviceProp properties{};
        if (cudaGetDeviceProperties(&properties, ordinal) != cudaSuccess) {
            continue;
        }
        if (properties.major < 6 || (properties.major == 6 && properties.minor < 1)) {
            continue;
        }
        if (cudaSetDevice(ordinal) != cudaSuccess) {
            continue;
        }
        std::size_t freeBytes = 0;
        std::size_t totalBytes = 0;
        if (cudaMemGetInfo(&freeBytes, &totalBytes) != cudaSuccess || freeBytes < kMinimumFreeBytes) {
            continue;
        }
        candidate item;
        item.ordinal = ordinal;
        item.major = properties.major;
        item.minor = properties.minor;
        item.freeBytes = freeBytes;
        std::snprintf(item.name, sizeof(item.name), "%s", properties.name);
        candidates.push_back(item);
    }
    std::sort(candidates.begin(), candidates.end(), [](const candidate& left, const candidate& right) {
        if (left.freeBytes != right.freeBytes) {
            return left.freeBytes > right.freeBytes;
        }
        return left.ordinal < right.ordinal;
    });
    if (candidates.empty()) {
        choice.failure = kUtf8NoCapableDevice;
        return choice;
    }
    std::string probeFailure;
    for (const candidate& item : candidates) {
        if (!launchProbe(item.ordinal, probeFailure)) {
            continue;
        }
        choice.usable = true;
        choice.ordinal = item.ordinal;
        choice.major = item.major;
        choice.minor = item.minor;
        std::memcpy(choice.name, item.name, sizeof(choice.name));
        choice.failure.clear();
        return choice;
    }
    choice.failure = probeFailure.empty() ? std::string(kUtf8MinimalKernelFailed) : probeFailure;
    return choice;
}

void fillPod(pickpick_cuda_probe_pod* out, const deviceChoice& choice) {
    if (out == nullptr) {
        return;
    }
    *out = {};
    out->usable = choice.usable ? 1 : 0;
    out->compute_major = choice.major;
    out->compute_minor = choice.minor;
    if (choice.usable) {
        std::snprintf(out->device_name, sizeof(out->device_name), "%s", choice.name);
    } else {
        copyPodText(out->failure_reason, static_cast<int>(sizeof(out->failure_reason)), choice.failure);
    }
}

bool cudaFailed(cudaError_t status, const char* step, std::string& error) {
    if (status == cudaSuccess) {
        return false;
    }
    error = std::string(kUtf8NeighborPrefix) + step + kUtf8FailureSuffix + cudaGetErrorString(status);
    return true;
}

struct workspaceLayout {
    std::size_t firstFloats = 0;
    std::size_t secondFloats = 0;
    std::size_t matrixFloats = 0;
    std::size_t rankCount = 0;

    std::size_t bytes() const {
        return (firstFloats + secondFloats + matrixFloats) * sizeof(float) + rankCount * sizeof(rankedCandidate);
    }
};

bool makeLayout(int firstRows, int secondRows, workspaceLayout& layout) {
    if (firstRows < 0 || secondRows < 0) {
        return false;
    }
    const std::size_t rows = static_cast<std::size_t>(firstRows) + secondRows;
    constexpr std::size_t bytesPerRow = kColumns * sizeof(float) + kRanked * sizeof(rankedCandidate);
    // Bound both factors before multiplying, including the CUDA grid y
    // dimension (firstRows / kTileRows) and int descriptor offsets.
    if (rows > kMaximumWorkspaceBytes / bytesPerRow) {
        return false;
    }
    layout.firstFloats = static_cast<std::size_t>(firstRows) * kColumns;
    layout.secondFloats = static_cast<std::size_t>(secondRows) * kColumns;
    layout.matrixFloats = static_cast<std::size_t>(firstRows) * secondRows;
    layout.rankCount = rows * kRanked;
    return layout.bytes() <= kMaximumWorkspaceBytes;
}

#ifdef PICKPICK_CUDA_NEIGHBOR_CHECK
// Only the separately compiled native check can observe these real stages or
// restrict the workspace. The application build has no test controls.
enum class checkStage { queueFull = 0, uploaded = 1, kernelsSubmitted = 2, readbackSubmitted = 3 };
void (*checkStageHook)(int, const pickpick::similarity::cancelToken*) noexcept = nullptr;
std::size_t checkWorkspaceLimit = kMaximumWorkspaceBytes;
#endif

struct deviceWorkspace {
    void* pointer = nullptr;
    std::size_t capacity = 0;

    ~deviceWorkspace() {
        if (pointer != nullptr) {
            cudaFree(pointer);
        }
    }
    deviceWorkspace() = default;
    deviceWorkspace(const deviceWorkspace&) = delete;
    deviceWorkspace& operator=(const deviceWorkspace&) = delete;

    cudaError_t reserve(std::size_t bytes) {
#ifdef PICKPICK_CUDA_NEIGHBOR_CHECK
        if (bytes > checkWorkspaceLimit) {
            return cudaErrorMemoryAllocation;
        }
#endif
        if (bytes <= capacity) {
            return cudaSuccess;
        }
        const std::size_t preferred = std::max(bytes, std::min(capacity * 2, kMaximumWorkspaceBytes));
        // The worker has drained its stream. Release the old allocation
        // before growing, so old and new matrices never coexist.
        if (pointer != nullptr) {
            const cudaError_t released = cudaFree(pointer);
            if (released != cudaSuccess) {
                return released;
            }
            pointer = nullptr;
            capacity = 0;
        }
        std::size_t freeBytes = 0;
        std::size_t totalBytes = 0;
        const cudaError_t memory = cudaMemGetInfo(&freeBytes, &totalBytes);
        if (memory != cudaSuccess) {
            return memory;
        }
        if (freeBytes < kMinimumFreeBytes || bytes > freeBytes - kMinimumFreeBytes) {
            return cudaErrorMemoryAllocation;
        }
        const std::size_t allocation = std::min(preferred, freeBytes - kMinimumFreeBytes);
        const cudaError_t allocated = cudaMalloc(&pointer, allocation);
        if (allocated == cudaSuccess) {
            capacity = allocation;
        }
        return allocated;
    }
};

std::vector<float> packDescriptors(const pickpick::similarity::descriptorView& view) {
    std::vector<float> packed(static_cast<std::size_t>(view.rows) * kColumns);
    const std::size_t rowBytes = static_cast<std::size_t>(kColumns) * sizeof(float);
    for (int row = 0; row < view.rows; ++row) {
        const float* source = view.data + static_cast<std::size_t>(row) * view.rowStride;
        std::memcpy(packed.data() + static_cast<std::size_t>(row) * kColumns, source, rowBytes);
    }
    return packed;
}

void fillEmptyDirection(pickpick::similarity::neighborDirectionResult& direction, int rows, int trainRows) {
    const int safeRows = std::max(rows, 0);
    const int safeTrain = std::max(trainRows, 0);
    direction.rows = safeRows;
    direction.trainRows = safeTrain;
    direction.candidateCount = std::min(kKept, safeTrain);
    direction.candidates.assign(static_cast<std::size_t>(safeRows) * kKept, pickpick::similarity::neighborCandidate{});
    for (pickpick::similarity::neighborCandidate& candidate : direction.candidates) {
        candidate.index = -1;
        candidate.distanceSquared = 0.0f;
    }
    direction.boundaryDistanceSquared.assign(static_cast<std::size_t>(safeRows), std::numeric_limits<float>::infinity());
}

pickpick::similarity::neighborDirectionResult convertDirection(const rankedCandidate* ranks, int rows, int trainRows) {
    pickpick::similarity::neighborDirectionResult direction;
    direction.rows = rows;
    direction.trainRows = trainRows;
    direction.candidateCount = std::min(kKept, trainRows);
    direction.candidates.resize(static_cast<std::size_t>(rows) * kKept);
    direction.boundaryDistanceSquared.resize(static_cast<std::size_t>(rows));
    const bool hasBoundary = trainRows > kKept;
    for (int row = 0; row < rows; ++row) {
        for (int slot = 0; slot < kKept; ++slot) {
            pickpick::similarity::neighborCandidate& candidate =
                direction.candidates[static_cast<std::size_t>(row) * kKept + static_cast<std::size_t>(slot)];
            if (slot < direction.candidateCount) {
                const std::size_t offset = static_cast<std::size_t>(row) * kRanked + static_cast<std::size_t>(slot);
                candidate.index = ranks[offset].index;
                candidate.distanceSquared = ranks[offset].distance;
            } else {
                candidate.index = -1;
                candidate.distanceSquared = 0.0f;
            }
        }
        direction.boundaryDistanceSquared[static_cast<std::size_t>(row)] =
            hasBoundary ? ranks[static_cast<std::size_t>(row) * kRanked + kKept].distance : std::numeric_limits<float>::infinity();
    }
    return direction;
}

class cudaNeighborMatcher final : public pickpick::similarity::neighborMatcher {
    using cancelToken = pickpick::similarity::cancelToken;
    using neighborPairResult = pickpick::similarity::neighborPairResult;
    using descriptorView = pickpick::similarity::descriptorView;

public:
    explicit cudaNeighborMatcher(std::string& failure) {
        worker_ = std::thread([this]() { threadMain(); });
        try {
            std::unique_lock<std::mutex> lock(mutex_);
            ready_.wait(lock, [this]() { return initDone_; });
            if (!initOk_) {
                failure = initReason_;
            }
        } catch (...) {
            stopWorker();
            throw;
        }
    }

    ~cudaNeighborMatcher() override { stopWorker(); }

    std::string backendName() const override { return "cuda"; }
    std::string backendVersion() const override { return "cuda-l2-topk8-v2"; }
    std::string shaderSource() const override { return "nvcc-fatbin"; }
    std::string deviceName() const override { return deviceName_; }

    bool searchPair(const descriptorView& first, const descriptorView& second,
                    const cancelToken* cancel, neighborPairResult& result) override {
        result = {};
        if (isCancelled(cancel)) {
            result.cancelled = true;
            return false;
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (unavailableLocked(result)) {
                return false;
            }
        }
        if (first.rows < 0 || second.rows < 0) {
            result.error = kUtf8InvalidDescriptor;
            return false;
        }
        workspaceLayout layout;
        if (!makeLayout(first.rows, second.rows, layout)) {
            result.error = kUtf8InvalidOrOverLimit;
            return false;
        }
        if (!validView(first) || !validView(second)) {
            result.error = kUtf8InvalidDescriptorOrStride;
            return false;
        }
        if (first.rows < 2 || second.rows < 2) {
            try {
                fillEmptyDirection(result.forward, first.rows, second.rows);
                fillEmptyDirection(result.backward, second.rows, first.rows);
            } catch (const std::bad_alloc&) {
                result = {};
                result.error = "CUDA host OOM";
                return false;
            }
            if (isCancelled(cancel)) {
                clearCancelled(result);
                return false;
            }
            result.succeeded = true;
            return true;
        }

        std::shared_ptr<pairJob> job;
        try {
            job = std::make_shared<pairJob>();
            job->first = packDescriptors(first);
            job->second = packDescriptors(second);
            job->firstRows = first.rows;
            job->secondRows = second.rows;
            job->layout = layout;
            job->cancel = cancel;
            std::unique_lock<std::mutex> lock(mutex_);
            while (!stopping_ && !broken_ && inflight_ >= kQueueDepth && !isCancelled(cancel)) {
#ifdef PICKPICK_CUDA_NEIGHBOR_CHECK
                if (checkStageHook) checkStageHook(static_cast<int>(checkStage::queueFull), cancel);
#endif
                space_.wait_for(lock, std::chrono::milliseconds(5));
            }
            if (isCancelled(cancel)) {
                result.cancelled = true;
                return false;
            }
            if (unavailableLocked(result)) {
                return false;
            }
            jobs_.push_back(job);
            ++inflight_;
        } catch (const std::bad_alloc&) {
            // Packing, construction and queue growth all precede acceptance.
            result.error = "CUDA host OOM";
            return false;
        }
        work_.notify_one();

        {
            std::unique_lock<std::mutex> lock(job->mutex);
            job->readyCondition.wait(lock, [&job]() { return job->ready; });
            result = std::move(job->value);
        }
        if (isCancelled(cancel)) {
            clearCancelled(result);
        }
        return result.succeeded;
    }

private:
    struct pairJob {
        std::vector<float> first;
        std::vector<float> second;
        int firstRows = 0;
        int secondRows = 0;
        workspaceLayout layout;
        const cancelToken* cancel = nullptr;
        std::mutex mutex;
        std::condition_variable readyCondition;
        bool ready = false;
        neighborPairResult value;
    };

    static bool isCancelled(const cancelToken* cancel) {
        return cancel != nullptr && cancel->cancelled();
    }

    static void clearCancelled(neighborPairResult& result) {
        result.forward = {};
        result.backward = {};
        result.succeeded = false;
        result.cancelled = true;
        result.error.clear();
    }

    static bool validView(const descriptorView& view) {
        if (view.rows < 0) {
            return false;
        }
        if (view.rows == 0) {
            return true;
        }
        if (view.data == nullptr || view.columns != kColumns || view.rowStride < kColumns) {
            return false;
        }
        const auto maxFloats = static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(float);
        if (view.rows == 1) {
            return view.rowStride <= maxFloats;
        }
        return view.rowStride <= (maxFloats - kColumns) / static_cast<std::size_t>(view.rows - 1);
    }

    // Called with mutex_ held. The first device failure is stable for every
    // waiter and future request to this matcher.
    bool unavailableLocked(neighborPairResult& result) const {
        if (broken_) {
            result.error = brokenReason_;
            return true;
        }
        if (stopping_) {
            result.error = kUtf8NeighborClosed;
            return true;
        }
        return false;
    }

    void markBroken(const char* reason) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (!broken_) {
                std::snprintf(brokenReason_, sizeof(brokenReason_), "%s", reason && *reason ? reason : "CUDA neighbor failed");
                broken_ = true;
            }
        }
        space_.notify_all();
    }

    void stopWorker() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            stopping_ = true;
        }
        work_.notify_all();
        space_.notify_all();
        if (worker_.joinable()) {
            worker_.join();
        }
    }

    void threadMain() {
        try {
            const deviceChoice choice = chooseDevice();
            if (!choice.usable) {
                publishInit(false, choice.failure.c_str());
                return;
            }
            if (cudaSetDevice(choice.ordinal) != cudaSuccess || cudaStreamCreate(&stream_) != cudaSuccess) {
                publishInit(false, kUtf8StreamCreateFailed);
                return;
            }
            std::memcpy(deviceName_, choice.name, sizeof(deviceName_));
            publishInit(true, "");
        } catch (...) {
            if (stream_ != nullptr) {
                cudaStreamDestroy(stream_);
                stream_ = nullptr;
            }
            publishInit(false, "CUDA neighbor initialization failed");
            return;
        }

        deviceWorkspace workspace;
        while (true) {
            std::shared_ptr<pairJob> job;
            {
                std::unique_lock<std::mutex> lock(mutex_);
                work_.wait(lock, [this]() { return stopping_ || !jobs_.empty(); });
                if (stopping_ && jobs_.empty()) {
                    break;
                }
                job = std::move(jobs_.front());
                jobs_.pop_front();
            }
            processJob(*job, workspace);
        }
        cudaStreamSynchronize(stream_);
        cudaStreamDestroy(stream_);
        stream_ = nullptr;
        // workspace is destroyed here on the worker's selected CUDA device.
    }

    void publishInit(bool ok, const char* reason) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            initOk_ = ok;
            std::snprintf(initReason_, sizeof(initReason_), "%s", reason && *reason ? reason : "CUDA neighbor initialization failed");
            initDone_ = true;
        }
        ready_.notify_all();
    }

    // Every dequeued job reaches this completion path, including host result
    // allocation failures. Error reporting itself must not strand a waiter.
    void processJob(pairJob& job, deviceWorkspace& workspace) {
        neighborPairResult local;
        try {
            runPair(job, workspace, local);
        } catch (const std::exception& error) {
            markBroken(error.what());
        } catch (...) {
            markBroken("CUDA neighbor worker failed");
        }
        if (isCancelled(job.cancel)) {
            clearCancelled(local);
        } else if (!local.succeeded) {
            local.forward = {};
            local.backward = {};
            if (local.error.empty()) {
                try {
                    std::lock_guard<std::mutex> lock(mutex_);
                    local.error = broken_ ? brokenReason_ : "CUDA neighbor failed";
                } catch (const std::bad_alloc&) {
                    local.error = "CUDA host OOM";
                }
            }
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            --inflight_;
        }
        space_.notify_all();
        {
            std::lock_guard<std::mutex> lock(job.mutex);
            job.value = std::move(local);
            job.ready = true;
        }
        job.readyCondition.notify_one();
    }

    // An async submission error may follow an earlier successful submission.
    // Always drain the stream before returning or allocating/reporting errors.
    bool finishPhase(cudaError_t submitted, const char* step, neighborPairResult& result) {
        const cudaError_t synced = cudaStreamSynchronize(stream_);
        if (synced != cudaSuccess) {
            cudaDeviceSynchronize();
        }
        const cudaError_t status = submitted != cudaSuccess ? submitted : synced;
        if (cudaFailed(status, step, result.error)) {
            markBroken(result.error.c_str());
            return false;
        }
        return true;
    }

    void runPair(const pairJob& job, deviceWorkspace& workspace, neighborPairResult& result) {
        if (isCancelled(job.cancel)) {
            result.cancelled = true;
            return;
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (unavailableLocked(result)) {
                return;
            }
        }
        const workspaceLayout& layout = job.layout;
        const cudaError_t reserved = workspace.reserve(layout.bytes());
        if (cudaFailed(reserved, kUtf8StageAllocate, result.error)) {
            markBroken(result.error.c_str());
            return;
        }
        static_assert(alignof(rankedCandidate) <= alignof(float));
        float* first = static_cast<float*>(workspace.pointer);
        float* second = first + layout.firstFloats;
        float* matrix = second + layout.secondFloats;
        auto* ranks = reinterpret_cast<rankedCandidate*>(matrix + layout.matrixFloats);
        std::vector<rankedCandidate> hostRanks(layout.rankCount);
        if (isCancelled(job.cancel)) {
            result.cancelled = true;
            return;
        }

        cudaError_t submitted = cudaMemcpyAsync(first, job.first.data(), layout.firstFloats * sizeof(float), cudaMemcpyHostToDevice, stream_);
        if (submitted == cudaSuccess && !isCancelled(job.cancel)) {
            submitted = cudaMemcpyAsync(second, job.second.data(), layout.secondFloats * sizeof(float), cudaMemcpyHostToDevice, stream_);
        }
        if (!finishPhase(submitted, kUtf8StageUpload, result)) {
            return;
        }
#ifdef PICKPICK_CUDA_NEIGHBOR_CHECK
        if (checkStageHook) checkStageHook(static_cast<int>(checkStage::uploaded), job.cancel);
#endif
        if (isCancelled(job.cancel)) {
            result.cancelled = true;
            return;
        }

        const dim3 threads(kTileColumns, kTileRows);
        const dim3 blocks((job.secondRows + kTileColumns - 1) / kTileColumns, (job.firstRows + kTileRows - 1) / kTileRows);
        distanceMatrix<<<blocks, threads, 0, stream_>>>(first, job.firstRows, second, job.secondRows, matrix);
        submitted = cudaGetLastError();
        if (submitted == cudaSuccess) {
            result.commandBuffers = 1;
            ++result.dispatches;
            if (!isCancelled(job.cancel)) {
                constexpr int rowsPerBlock = kSelectionThreads / kWarpSize;
                const int selectionBlocks = (job.firstRows + job.secondRows + rowsPerBlock - 1) / rowsPerBlock;
                selectTop9<<<selectionBlocks, kSelectionThreads, 0, stream_>>>(matrix, job.firstRows, job.secondRows, ranks);
                submitted = cudaGetLastError();
                if (submitted == cudaSuccess) ++result.dispatches;
            }
        }
#ifdef PICKPICK_CUDA_NEIGHBOR_CHECK
        if (checkStageHook) checkStageHook(static_cast<int>(checkStage::kernelsSubmitted), job.cancel);
#endif
        if (!finishPhase(submitted, kUtf8StageExecute, result)) {
            return;
        }
        if (isCancelled(job.cancel)) {
            result.cancelled = true;
            return;
        }

        submitted = cudaMemcpyAsync(hostRanks.data(), ranks, layout.rankCount * sizeof(rankedCandidate), cudaMemcpyDeviceToHost, stream_);
#ifdef PICKPICK_CUDA_NEIGHBOR_CHECK
        if (checkStageHook) checkStageHook(static_cast<int>(checkStage::readbackSubmitted), job.cancel);
#endif
        if (!finishPhase(submitted, kUtf8StageReadback, result)) {
            return;
        }
        if (isCancelled(job.cancel)) {
            result.cancelled = true;
            return;
        }
        result.forward = convertDirection(hostRanks.data(), job.firstRows, job.secondRows);
        result.backward = convertDirection(hostRanks.data() + static_cast<std::size_t>(job.firstRows) * kRanked, job.secondRows, job.firstRows);
        result.succeeded = true;
    }

    char deviceName_[128] = {};
    cudaStream_t stream_ = nullptr;
    std::mutex mutex_;
    std::condition_variable ready_;
    std::condition_variable work_;
    std::condition_variable space_;
    std::deque<std::shared_ptr<pairJob>> jobs_;
    int inflight_ = 0;
    bool stopping_ = false;
    bool broken_ = false;
    char brokenReason_[512] = {};
    bool initDone_ = false;
    bool initOk_ = false;
    char initReason_[512] = {};
    std::thread worker_;
};

}  // namespace

#ifdef PICKPICK_CUDA_NEIGHBOR_CHECK
extern "C" void pickpick_cuda_check_set_stage_hook(void (*hook)(int, const pickpick::similarity::cancelToken*) noexcept) {
    checkStageHook = hook;
}

extern "C" void pickpick_cuda_check_set_workspace_limit(std::size_t limit) {
    checkWorkspaceLimit = limit;
}
#endif

extern "C" int pickpick_cuda_device_usable(pickpick_cuda_probe_pod* out) {
    try {
        const deviceChoice choice = chooseDevice();
        fillPod(out, choice);
        return choice.usable ? 1 : 0;
    } catch (const std::exception& error) {
        if (out != nullptr) {
            *out = {};
            copyPodText(out->failure_reason, static_cast<int>(sizeof(out->failure_reason)), error.what());
        }
        return 0;
    } catch (...) {
        if (out != nullptr) {
            *out = {};
            copyPodText(out->failure_reason, static_cast<int>(sizeof(out->failure_reason)), kUtf8ProbeFailed);
        }
        return 0;
    }
}

extern "C" void* pickpick_cuda_create_matcher(char* failure, int failure_capacity) {
    try {
        std::string reason;
        auto* matcher = new cudaNeighborMatcher(reason);
        if (!reason.empty()) {
            delete matcher;
            copyPodText(failure, failure_capacity, reason);
            return nullptr;
        }
        return matcher;
    } catch (const std::exception& error) {
        copyPodText(failure, failure_capacity, error.what());
        return nullptr;
    } catch (...) {
        copyPodText(failure, failure_capacity, kUtf8InitFailed);
        return nullptr;
    }
}

extern "C" void pickpick_cuda_destroy_matcher(void* matcher) {
    delete static_cast<cudaNeighborMatcher*>(matcher);
}
