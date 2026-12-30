// version: 1.0
// author: wilbur
// decription: 进程级解码在途额度与唯一许可，JPEG、RAW 分析与 RAW 显示共用

#pragma once

#include "similarityCore/imageSource.h"

#include <condition_variable>
#include <cstdint>
#include <mutex>

namespace pickpick::win {

// 全进程在途解码额度 1280 MiB；普通许可占一半，两路可并行，独占许可占满全部。
inline constexpr std::uint64_t decodeLimit = 1280ull << 20;
inline constexpr std::uint64_t decodeSlots = 2;

struct decodeBudgetPool {
    std::mutex mutex;
    std::condition_variable ready;
    std::uint64_t available = decodeLimit;
};

// inline 函数内的静态局部变量在同一二进制内唯一，c_api.cpp 与 win_image_source.cpp 共用同一份额度。
inline decodeBudgetPool& sharedDecodeBudget() {
    static decodeBudgetPool pool;
    return pool;
}

// RAII 许可：构造时等待并扣除额度，析构时归还并唤醒等待者；构造失败不扣除。
class decodePermit {
public:
    explicit decodePermit(std::uint64_t bytes) : bytes_(bytes) {
        if (bytes_ > decodeLimit) {
            throw similarity::sourceError("解码超过 1280 MiB 在途额度");
        }
        decodeBudgetPool& pool = sharedDecodeBudget();
        std::unique_lock lock(pool.mutex);
        pool.ready.wait(lock, [&] { return pool.available >= bytes_; });
        pool.available -= bytes_;
    }
    decodePermit(const decodePermit&) = delete;
    decodePermit& operator=(const decodePermit&) = delete;
    ~decodePermit() {
        decodeBudgetPool& pool = sharedDecodeBudget();
        {
            std::lock_guard lock(pool.mutex);
            pool.available += bytes_;
        }
        pool.ready.notify_all();
    }

private:
    std::uint64_t bytes_;
};

}  // namespace pickpick::win
