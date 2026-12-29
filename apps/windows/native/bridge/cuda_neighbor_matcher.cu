// version: 1.0
// author: wilbur
// decription: neighborMatcher 的 CUDA searchPair，双向平方 L2，前 8 名加第 9 名边界

#include "cuda_neighbor_matcher.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <cuda_runtime.h>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <functional>
#include <limits>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "similarityCore/similarityAnalyzer.h"

// nvcc 13.5 按系统代码页读源文件，中文文案用通用字符名，避免引号被吃掉。

namespace {

constexpr int kColumns = 128;
constexpr int kKept = 8;
constexpr int kRanked = 9;
constexpr int kQueueDepth = 2;
constexpr unsigned long long kMinimumFreeBytes = 32ull * 1024ull * 1024ull;

__host__ __device__ float squaredL2(const float* left, const float* right) {
    float s0 = 0.0f;
    float s1 = 0.0f;
    float s2 = 0.0f;
    float s3 = 0.0f;
    float s4 = 0.0f;
    float s5 = 0.0f;
    float s6 = 0.0f;
    float s7 = 0.0f;
    for (int offset = 0; offset < kColumns; offset += 8) {
        const float d0 = left[offset + 0] - right[offset + 0];
        const float d1 = left[offset + 1] - right[offset + 1];
        const float d2 = left[offset + 2] - right[offset + 2];
        const float d3 = left[offset + 3] - right[offset + 3];
        const float d4 = left[offset + 4] - right[offset + 4];
        const float d5 = left[offset + 5] - right[offset + 5];
        const float d6 = left[offset + 6] - right[offset + 6];
        const float d7 = left[offset + 7] - right[offset + 7];
        s0 += d0 * d0;
        s1 += d1 * d1;
        s2 += d2 * d2;
        s3 += d3 * d3;
        s4 += d4 * d4;
        s5 += d5 * d5;
        s6 += d6 * d6;
        s7 += d7 * d7;
    }
    return ((s0 + s1) + (s2 + s3)) + ((s4 + s5) + (s6 + s7));
}

__global__ void searchTop9(const float* query, int queryRows, const float* train, int trainRows, int* indices, float* distances) {
    const int row = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    if (row >= queryRows) {
        return;
    }
    float bestDistance[kRanked];
    int bestIndex[kRanked];
    for (int slot = 0; slot < kRanked; ++slot) {
        bestDistance[slot] = INFINITY;
        bestIndex[slot] = -1;
    }
    const float* queryRow = query + static_cast<std::size_t>(row) * kColumns;
    for (int trainRow = 0; trainRow < trainRows; ++trainRow) {
        const float distance = squaredL2(queryRow, train + static_cast<std::size_t>(trainRow) * kColumns);
        if (!isfinite(distance)) {
            continue;
        }
        int position = kRanked;
        for (int slot = 0; slot < kRanked; ++slot) {
            if (bestIndex[slot] < 0 || distance < bestDistance[slot] ||
                (distance == bestDistance[slot] && trainRow < bestIndex[slot])) {
                position = slot;
                break;
            }
        }
        if (position < kRanked) {
            for (int slot = kRanked - 1; slot > position; --slot) {
                bestDistance[slot] = bestDistance[slot - 1];
                bestIndex[slot] = bestIndex[slot - 1];
            }
            bestDistance[position] = distance;
            bestIndex[position] = trainRow;
        }
    }
    for (int slot = 0; slot < kRanked; ++slot) {
        const std::size_t offset = static_cast<std::size_t>(row) * kRanked + static_cast<std::size_t>(slot);
        indices[offset] = bestIndex[slot];
        distances[offset] = bestDistance[slot];
    }
}

__global__ void probeKernel() {}

void copyPodText(char* destination, int capacity, const std::string& text) {
    if (destination == nullptr || capacity <= 0) {
        return;
    }
    std::snprintf(destination, static_cast<std::size_t>(capacity), "%s", text.c_str());
}

struct deviceChoice {
    bool usable = false;
    int ordinal = 0;
    int major = 0;
    int minor = 0;
    char name[128] = {};
    std::string failure = "\u6ca1\u6709 NVIDIA \u9a71\u52a8";
};

bool launchProbe(int ordinal, std::string& failure) {
    if (cudaSetDevice(ordinal) != cudaSuccess) {
        failure = "CUDA \u8bbe\u5907\u65e0\u6cd5\u9009\u4e2d";
        return false;
    }
    cudaStream_t stream = nullptr;
    if (cudaStreamCreate(&stream) != cudaSuccess) {
        failure = "CUDA \u6d41\u521b\u5efa\u5931\u8d25";
        return false;
    }
    probeKernel<<<1, 1, 0, stream>>>();
    const cudaError_t launched = cudaGetLastError();
    const cudaError_t synced = launched == cudaSuccess ? cudaStreamSynchronize(stream) : launched;
    cudaStreamDestroy(stream);
    if (synced != cudaSuccess) {
        failure = std::string("CUDA \u6700\u5c0f\u5185\u6838\u5931\u8d25: ") + cudaGetErrorString(synced);
        return false;
    }
    return true;
}

deviceChoice chooseDevice() {
    deviceChoice choice;
    HMODULE driver = LoadLibraryA("nvcuda.dll");
    if (driver == nullptr) {
        choice.failure = "\u6ca1\u6709 NVIDIA \u9a71\u52a8";
        return choice;
    }
    int count = 0;
    const cudaError_t counted = cudaGetDeviceCount(&count);
    if (counted != cudaSuccess || count <= 0) {
        choice.failure = counted == cudaSuccess ? "\u6ca1\u6709\u53ef\u7528\u7684 NVIDIA \u8bbe\u5907" : std::string("CUDA \u8bbe\u5907\u679a\u4e3e\u5931\u8d25: ") + cudaGetErrorString(counted);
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
        choice.failure = "\u6ca1\u6709\u8ba1\u7b97\u80fd\u529b\u4e0d\u4f4e\u4e8e 6.1 \u7684 NVIDIA \u8bbe\u5907";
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
    choice.failure = probeFailure.empty() ? "CUDA \u6700\u5c0f\u5185\u6838\u5931\u8d25" : probeFailure;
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
    error = std::string("CUDA \u8fd1\u90bb") + step + "\u5931\u8d25: " + cudaGetErrorString(status);
    return true;
}

struct deviceMemory {
    void* pointer = nullptr;
    ~deviceMemory() {
        if (pointer != nullptr) {
            cudaFree(pointer);
        }
    }
    deviceMemory() = default;
    deviceMemory(const deviceMemory&) = delete;
    deviceMemory& operator=(const deviceMemory&) = delete;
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

pickpick::similarity::neighborDirectionResult convertDirection(const int* indices, const float* distances, int rows, int trainRows) {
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
                candidate.index = indices[offset];
                candidate.distanceSquared = distances[offset];
            } else {
                candidate.index = -1;
                candidate.distanceSquared = 0.0f;
            }
        }
        direction.boundaryDistanceSquared[static_cast<std::size_t>(row)] =
            hasBoundary ? distances[static_cast<std::size_t>(row) * kRanked + 8] : std::numeric_limits<float>::infinity();
    }
    return direction;
}

class cudaNeighborMatcher final : public pickpick::similarity::neighborMatcher {
public:
    explicit cudaNeighborMatcher(std::string& failure) {
        worker_ = std::thread([this]() { threadMain(); });
        std::unique_lock<std::mutex> lock(mutex_);
        ready_.wait(lock, [this]() { return initDone_; });
        if (!initOk_) {
            failure = initReason_.empty() ? "CUDA \u8fd1\u90bb\u641c\u7d22\u540e\u7aef\u4e0d\u53ef\u7528" : initReason_;
        }
    }

    ~cudaNeighborMatcher() override {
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

    std::string backendName() const override { return "cuda"; }
    std::string backendVersion() const override { return "cuda-l2-topk8-v1"; }
    std::string shaderSource() const override { return "nvcc-fatbin"; }
    std::string deviceName() const override { return deviceName_; }

    bool searchPair(const pickpick::similarity::descriptorView& first, const pickpick::similarity::descriptorView& second,
                    const pickpick::similarity::cancelToken* cancel, pickpick::similarity::neighborPairResult& result) override {
        result = pickpick::similarity::neighborPairResult{};
        std::string broken;
        if (isBroken(broken)) {
            result.error = broken;
            return false;
        }
        if (first.rows < 2 || second.rows < 2) {
            if (first.rows < 0 || second.rows < 0) {
                result.error = "CUDA \u8fd1\u90bb\u8f93\u5165\u63cf\u8ff0\u5b50\u65e0\u6548";
                return false;
            }
            fillEmptyDirection(result.forward, first.rows, second.rows);
            fillEmptyDirection(result.backward, second.rows, first.rows);
            result.succeeded = true;
            return true;
        }
        std::string reason;
        if (invalidView(first, reason) || invalidView(second, reason)) {
            result.error = reason;
            return false;
        }
        if (cancel != nullptr && cancel->cancelled()) {
            result.cancelled = true;
            return false;
        }

        auto done = std::make_shared<jobDone>();
        std::vector<float> packedFirst = packDescriptors(first);
        std::vector<float> packedSecond = packDescriptors(second);
        const int firstRows = first.rows;
        const int secondRows = second.rows;
        auto job = [this, done, packedFirst = std::move(packedFirst), packedSecond = std::move(packedSecond), firstRows, secondRows,
                    cancel]() mutable {
            pickpick::similarity::neighborPairResult local;
            try {
                runPair(packedFirst, packedSecond, firstRows, secondRows, cancel, local);
            } catch (const std::exception& error) {
                markBroken(error.what());
                local = pickpick::similarity::neighborPairResult{};
                local.error = error.what();
            } catch (...) {
                markBroken("CUDA \u8fd1\u90bb\u5de5\u4f5c\u7ebf\u7a0b\u5931\u8d25");
                local = pickpick::similarity::neighborPairResult{};
                local.error = "CUDA \u8fd1\u90bb\u5de5\u4f5c\u7ebf\u7a0b\u5931\u8d25";
            }
            {
                std::lock_guard<std::mutex> lock(done->mutex);
                done->value = std::move(local);
                done->ready = true;
            }
            done->condition.notify_one();
        };

        {
            std::unique_lock<std::mutex> lock(mutex_);
            space_.wait(lock, [this]() { return stopping_ || inflight_ < kQueueDepth; });
            if (stopping_) {
                result.error = "CUDA \u8fd1\u90bb\u5df2\u5173\u95ed";
                return false;
            }
            jobs_.push_back(std::move(job));
            inflight_ += 1;
            work_.notify_one();
        }

        {
            std::unique_lock<std::mutex> lock(done->mutex);
            done->condition.wait(lock, [&done]() { return done->ready; });
            result = std::move(done->value);
        }
        return result.succeeded;
    }

private:
    struct jobDone {
        std::mutex mutex;
        std::condition_variable condition;
        bool ready = false;
        pickpick::similarity::neighborPairResult value;
    };

    static bool invalidView(const pickpick::similarity::descriptorView& view, std::string& reason) {
        if (view.data == nullptr || view.rows < 2 || view.columns != kColumns) {
            reason = "CUDA \u8fd1\u90bb\u8f93\u5165\u63cf\u8ff0\u5b50\u65e0\u6548";
            return true;
        }
        if (view.rowStride < static_cast<std::size_t>(kColumns)) {
            reason = "CUDA \u8fd1\u90bb\u8f93\u5165\u884c\u6b65\u957f\u65e0\u6548";
            return true;
        }
        return false;
    }

    bool isBroken(std::string& reason) const {
        if (!broken_.load(std::memory_order_acquire)) {
            return false;
        }
        std::lock_guard<std::mutex> lock(brokenMutex_);
        reason = brokenReason_.empty() ? "CUDA \u8fd1\u90bb\u8bbe\u5907\u5df2\u5931\u8d25\uff0c\u672c\u8bf7\u6c42\u6539\u8d70 CPU" : brokenReason_;
        return true;
    }

    void markBroken(const std::string& reason) {
        {
            std::lock_guard<std::mutex> lock(brokenMutex_);
            if (brokenReason_.empty()) {
                brokenReason_ = reason.empty() ? "CUDA \u8fd1\u90bb\u8bbe\u5907\u5df2\u5931\u8d25\uff0c\u672c\u8bf7\u6c42\u6539\u8d70 CPU" : reason;
            }
        }
        broken_.store(true, std::memory_order_release);
    }

    void threadMain() {
        const deviceChoice choice = chooseDevice();
        if (!choice.usable) {
            publishInit(false, choice.failure);
        } else if (cudaSetDevice(choice.ordinal) != cudaSuccess || cudaStreamCreate(&stream_) != cudaSuccess) {
            publishInit(false, "CUDA \u6d41\u521b\u5efa\u5931\u8d25");
        } else {
            deviceName_ = choice.name;
            ordinal_ = choice.ordinal;
            publishInit(true, {});
        }

        while (true) {
            std::function<void()> job;
            {
                std::unique_lock<std::mutex> lock(mutex_);
                work_.wait(lock, [this]() { return stopping_ || !jobs_.empty(); });
                if (stopping_ && jobs_.empty()) {
                    break;
                }
                job = std::move(jobs_.front());
                jobs_.pop_front();
            }
            try {
                job();
            } catch (const std::exception& error) {
                markBroken(error.what());
            } catch (...) {
                markBroken("CUDA \u8fd1\u90bb\u5de5\u4f5c\u7ebf\u7a0b\u5931\u8d25");
            }
            {
                std::lock_guard<std::mutex> lock(mutex_);
                inflight_ -= 1;
            }
            space_.notify_one();
        }
        if (stream_ != nullptr) {
            cudaStreamDestroy(stream_);
            stream_ = nullptr;
        }
    }

    void publishInit(bool ok, const std::string& reason) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            initOk_ = ok;
            initReason_ = reason;
            initDone_ = true;
        }
        ready_.notify_all();
    }

    bool upload(const std::vector<float>& host, deviceMemory& device, std::string& error) const {
        if (cudaFailed(cudaMalloc(&device.pointer, host.size() * sizeof(float)), "\u5206\u914d", error)) {
            return false;
        }
        if (cudaFailed(cudaMemcpyAsync(device.pointer, host.data(), host.size() * sizeof(float), cudaMemcpyHostToDevice, stream_), "\u4e0a\u4f20",
                       error)) {
            return false;
        }
        return true;
    }

    void runPair(const std::vector<float>& first, const std::vector<float>& second, int firstRows, int secondRows,
                 const pickpick::similarity::cancelToken* cancel, pickpick::similarity::neighborPairResult& result) {
        std::string broken;
        if (isBroken(broken)) {
            result.error = broken;
            return;
        }
        if (cudaSetDevice(ordinal_) != cudaSuccess) {
            markBroken("CUDA \u8bbe\u5907\u65e0\u6cd5\u9009\u4e2d");
            result.error = "CUDA \u8bbe\u5907\u65e0\u6cd5\u9009\u4e2d";
            return;
        }
        if (cancel != nullptr && cancel->cancelled()) {
            result.cancelled = true;
            return;
        }

        deviceMemory firstDevice;
        deviceMemory secondDevice;
        deviceMemory forwardIndex;
        deviceMemory forwardDistance;
        deviceMemory backwardIndex;
        deviceMemory backwardDistance;
        std::string error;
        if (!upload(first, firstDevice, error) || !upload(second, secondDevice, error)) {
            markBroken(error);
            result.error = error;
            return;
        }
        const std::size_t forwardSlots = static_cast<std::size_t>(firstRows) * kRanked;
        const std::size_t backwardSlots = static_cast<std::size_t>(secondRows) * kRanked;
        if (cudaFailed(cudaMalloc(&forwardIndex.pointer, forwardSlots * sizeof(int)), "\u5206\u914d", error) ||
            cudaFailed(cudaMalloc(&forwardDistance.pointer, forwardSlots * sizeof(float)), "\u5206\u914d", error) ||
            cudaFailed(cudaMalloc(&backwardIndex.pointer, backwardSlots * sizeof(int)), "\u5206\u914d", error) ||
            cudaFailed(cudaMalloc(&backwardDistance.pointer, backwardSlots * sizeof(float)), "\u5206\u914d", error)) {
            markBroken(error);
            result.error = error;
            return;
        }
        if (cancel != nullptr && cancel->cancelled()) {
            result.cancelled = true;
            return;
        }

        const int threads = 128;
        const int forwardBlocks = (firstRows + threads - 1) / threads;
        const int backwardBlocks = (secondRows + threads - 1) / threads;
        searchTop9<<<forwardBlocks, threads, 0, stream_>>>(static_cast<const float*>(firstDevice.pointer), firstRows,
                                                           static_cast<const float*>(secondDevice.pointer), secondRows,
                                                           static_cast<int*>(forwardIndex.pointer),
                                                           static_cast<float*>(forwardDistance.pointer));
        searchTop9<<<backwardBlocks, threads, 0, stream_>>>(static_cast<const float*>(secondDevice.pointer), secondRows,
                                                            static_cast<const float*>(firstDevice.pointer), firstRows,
                                                            static_cast<int*>(backwardIndex.pointer),
                                                            static_cast<float*>(backwardDistance.pointer));
        const cudaError_t launched = cudaGetLastError();
        const cudaError_t synced = launched == cudaSuccess ? cudaStreamSynchronize(stream_) : launched;
        result.commandBuffers = 1;
        result.dispatches = 2;
        if (synced != cudaSuccess) {
            error = std::string("CUDA \u8fd1\u90bb\u6267\u884c\u5931\u8d25: ") + cudaGetErrorString(synced);
            markBroken(error);
            result.error = error;
            return;
        }
        if (cancel != nullptr && cancel->cancelled()) {
            result.cancelled = true;
            return;
        }

        std::vector<int> forwardIndices(forwardSlots);
        std::vector<float> forwardDistances(forwardSlots);
        std::vector<int> backwardIndices(backwardSlots);
        std::vector<float> backwardDistances(backwardSlots);
        if (cudaFailed(cudaMemcpy(forwardIndices.data(), forwardIndex.pointer, forwardSlots * sizeof(int), cudaMemcpyDeviceToHost), "\u56de\u8bfb",
                       error) ||
            cudaFailed(cudaMemcpy(forwardDistances.data(), forwardDistance.pointer, forwardSlots * sizeof(float), cudaMemcpyDeviceToHost),
                       "\u56de\u8bfb", error) ||
            cudaFailed(cudaMemcpy(backwardIndices.data(), backwardIndex.pointer, backwardSlots * sizeof(int), cudaMemcpyDeviceToHost), "\u56de\u8bfb",
                       error) ||
            cudaFailed(cudaMemcpy(backwardDistances.data(), backwardDistance.pointer, backwardSlots * sizeof(float), cudaMemcpyDeviceToHost),
                       "\u56de\u8bfb", error)) {
            markBroken(error);
            result.error = error;
            return;
        }
        result.forward = convertDirection(forwardIndices.data(), forwardDistances.data(), firstRows, secondRows);
        result.backward = convertDirection(backwardIndices.data(), backwardDistances.data(), secondRows, firstRows);
        result.succeeded = true;
    }

    std::string deviceName_;
    int ordinal_ = 0;
    cudaStream_t stream_ = nullptr;
    std::atomic<bool> broken_{false};
    mutable std::mutex brokenMutex_;
    std::string brokenReason_;
    std::mutex mutex_;
    std::condition_variable ready_;
    std::condition_variable work_;
    std::condition_variable space_;
    std::deque<std::function<void()>> jobs_;
    int inflight_ = 0;
    bool stopping_ = false;
    bool initDone_ = false;
    bool initOk_ = false;
    std::string initReason_;
    std::thread worker_;
};

}  // namespace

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
            copyPodText(out->failure_reason, static_cast<int>(sizeof(out->failure_reason)), "CUDA \u8fd1\u90bb\u63a2\u6d4b\u5931\u8d25");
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
        copyPodText(failure, failure_capacity, "CUDA \u8fd1\u90bb\u521d\u59cb\u5316\u5931\u8d25");
        return nullptr;
    }
}

extern "C" void pickpick_cuda_destroy_matcher(void* matcher) {
    delete static_cast<cudaNeighborMatcher*>(matcher);
}
