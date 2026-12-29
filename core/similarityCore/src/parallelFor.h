// version: 1.1
// author: wilbur
// decription: 固定线程数的并行循环，用于特征提取与照片对比较

#pragma once

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <exception>
#include <mutex>
#include <thread>
#include <vector>

namespace pickpick::similarity {

// 配置值为 0 时按硬件并发数确定，预留两个核心给界面与解码
inline unsigned resolveThreads(int configured) {
    if (configured > 0) {
        return static_cast<unsigned>(configured);
    }
    const unsigned hardware = std::thread::hardware_concurrency();
    return hardware > 2 ? hardware - 2 : 1;
}

// 对 [0, count) 的每个下标调用 body(index)。任一调用抛出异常后停止派发新下标，
// 全部工作线程结束后重新抛出第一个异常。
template <class Body>
void parallelFor(std::size_t count, unsigned threads, Body&& body) {
    if (count == 0) {
        return;
    }
    const std::size_t workers = std::min<std::size_t>(std::max(1u, threads), count);
    std::atomic<std::size_t> next{0};
    std::exception_ptr failure;
    std::mutex failureMutex;
    auto run = [&]() {
        for (;;) {
            const std::size_t index = next.fetch_add(1, std::memory_order_relaxed);
            if (index >= count) {
                return;
            }
            try {
                body(index);
            } catch (...) {
                std::lock_guard<std::mutex> lock(failureMutex);
                if (!failure) {
                    failure = std::current_exception();
                }
                next.store(count, std::memory_order_relaxed);
            }
        }
    };
    std::vector<std::thread> pool;
    pool.reserve(workers - 1);
    try {
        for (std::size_t worker = 1; worker < workers; ++worker) {
            pool.emplace_back(run);
        }
    } catch (...) {
        next.store(count, std::memory_order_relaxed);
        for (std::thread& thread : pool) {
            if (thread.joinable()) {
                thread.join();
            }
        }
        throw;
    }
    run();
    for (std::thread& thread : pool) {
        thread.join();
    }
    if (failure) {
        std::rethrow_exception(failure);
    }
}

}  // namespace pickpick::similarity
