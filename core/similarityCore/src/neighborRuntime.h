// version: 1.0
// author: wilbur
// decription: 单次分析内共享的近邻后端状态、并发计数与回退记录

#pragma once

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <utility>

#include "similarityCore/nearestNeighbor.h"
#include "similarityCore/similarityAnalyzer.h"

namespace pickpick::similarity {

// 在照片对工作线程间共享；等待 GPU 时不持有本类的任何锁
class matcherRunState {
public:
    matcherRunState(const neighborMatcherSelection& selection, const cancelToken* cancel)
        : requestedBackend_(selection.requestedBackend.empty() ? "cpu" : selection.requestedBackend),
          fallbackReason_(selection.fallbackReason),
          cancel_(cancel) {
        if (selection.matcher) {
            matcher_ = selection.matcher;
            backend_ = matcher_->backendName();
            version_ = matcher_->backendVersion();
            shaderSource_ = matcher_->shaderSource();
            device_ = matcher_->deviceName();
            disabled_.store(false, std::memory_order_relaxed);
        } else {
            backend_ = "cpu";
            version_ = "cpu-bfmatcher-v1";
            shaderSource_ = "none";
            device_ = "cpu";
            disabled_.store(true, std::memory_order_relaxed);
            if (requestedBackend_ == "metal" && fallbackReason_.empty()) {
                fallbackReason_ = "Metal 近邻搜索后端不可用";
            }
        }
    }

    matcherRunState(const matcherRunState&) = delete;
    matcherRunState& operator=(const matcherRunState&) = delete;

    neighborMatcher* matcher() const noexcept { return matcher_.get(); }

    const cancelToken* cancel() const noexcept { return cancel_; }

    bool disabled() const noexcept { return disabled_.load(std::memory_order_relaxed); }

    void checkCancelled() const {
        if (cancel_ != nullptr && cancel_->cancelled()) {
            throw analysisCancelled("分析已取消");
        }
    }

    // 设备、命令或结果元数据失败后停用本次请求的 GPU 路径；保留首个原因
    void disable(const std::string& reason) {
        bool expected = false;
        const bool first = disabled_.compare_exchange_strong(expected, true, std::memory_order_relaxed);
        if (!first && expected) {
            return;
        }
        std::lock_guard<std::mutex> lock(reasonMutex_);
        if (fallbackReason_.empty() && !reason.empty()) {
            fallbackReason_ = reason;
        }
    }

    void recordGpuPair() {
        pairsProcessed_.fetch_add(1, std::memory_order_relaxed);
        gpuPairs_.fetch_add(1, std::memory_order_relaxed);
    }

    void recordFallbackPair() {
        pairsProcessed_.fetch_add(1, std::memory_order_relaxed);
        fallbackPairs_.fetch_add(1, std::memory_order_relaxed);
    }

    void recordCommands(std::uint64_t commandBuffers, std::uint64_t dispatches) {
        commandBuffers_.fetch_add(commandBuffers, std::memory_order_relaxed);
        dispatches_.fetch_add(dispatches, std::memory_order_relaxed);
    }

    void recordRows(std::uint64_t rows) { rowsProcessed_.fetch_add(rows, std::memory_order_relaxed); }

    void recordGpuRows(std::uint64_t rows) { gpuRows_.fetch_add(rows, std::memory_order_relaxed); }

    void recordVerifiedRows(std::uint64_t rows) { verifiedRows_.fetch_add(rows, std::memory_order_relaxed); }

    void recordFallbackRows(std::uint64_t rows) { cpuFallbackRows_.fetch_add(rows, std::memory_order_relaxed); }

    matcherDiagnostics snapshot() const {
        matcherDiagnostics diagnostics;
        diagnostics.requestedBackend = requestedBackend_;
        diagnostics.backend = backend_;
        diagnostics.version = version_;
        diagnostics.shaderSource = shaderSource_;
        diagnostics.device = device_;
        {
            std::lock_guard<std::mutex> lock(reasonMutex_);
            diagnostics.fallbackReason = fallbackReason_;
        }
        diagnostics.commandBuffers = commandBuffers_.load(std::memory_order_relaxed);
        diagnostics.dispatches = dispatches_.load(std::memory_order_relaxed);
        diagnostics.pairsProcessed = pairsProcessed_.load(std::memory_order_relaxed);
        diagnostics.gpuPairs = gpuPairs_.load(std::memory_order_relaxed);
        diagnostics.fallbackPairs = fallbackPairs_.load(std::memory_order_relaxed);
        diagnostics.rowsProcessed = rowsProcessed_.load(std::memory_order_relaxed);
        diagnostics.gpuRows = gpuRows_.load(std::memory_order_relaxed);
        diagnostics.verifiedRows = verifiedRows_.load(std::memory_order_relaxed);
        diagnostics.cpuFallbackRows = cpuFallbackRows_.load(std::memory_order_relaxed);
        diagnostics.cpuFallbackRatio =
            diagnostics.rowsProcessed > 0
                ? static_cast<double>(diagnostics.cpuFallbackRows) / static_cast<double>(diagnostics.rowsProcessed)
                : 0.0;
        return diagnostics;
    }

private:
    std::shared_ptr<neighborMatcher> matcher_;
    std::string requestedBackend_;
    std::string backend_;
    std::string version_;
    std::string shaderSource_;
    std::string device_;
    mutable std::mutex reasonMutex_;
    std::string fallbackReason_;
    const cancelToken* cancel_ = nullptr;
    std::atomic<bool> disabled_{true};
    std::atomic<std::uint64_t> commandBuffers_{0};
    std::atomic<std::uint64_t> dispatches_{0};
    std::atomic<std::uint64_t> pairsProcessed_{0};
    std::atomic<std::uint64_t> gpuPairs_{0};
    std::atomic<std::uint64_t> fallbackPairs_{0};
    std::atomic<std::uint64_t> rowsProcessed_{0};
    std::atomic<std::uint64_t> gpuRows_{0};
    std::atomic<std::uint64_t> verifiedRows_{0};
    std::atomic<std::uint64_t> cpuFallbackRows_{0};
};

}  // namespace pickpick::similarity
