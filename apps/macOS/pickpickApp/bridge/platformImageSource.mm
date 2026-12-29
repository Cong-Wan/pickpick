// version: 1.0
// author: wilbur
// decription: 相似度核心的平台图像来源：已验证句柄读取、容器内嵌预览、RAW 解码与独立 sRGB RGBX 位图交付

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include "platformImageSource.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace pickpick::bridge {
namespace {

using pickpick::similarity::photoAsset;
using pickpick::similarity::pixelBuffer;
using pickpick::similarity::pixelFormat;
using pickpick::similarity::sourceError;
using pickpick::similarity::sourceFile;
using pickpick::similarity::sourceKind;

constexpr int kInputChanged = 3;
constexpr int kResourceFailure = 4;
constexpr int kUnconfirmedIo = 6;

constexpr std::uint32_t kMaxDirectoryEntries = 512;
constexpr std::uint64_t kMaxDirectoryDepth = 8;
constexpr std::uint64_t kMaxPixelCount = 1ull << 34;
constexpr std::uint64_t kMaxReserveBytes = 1ull << 44;

const uint32_t kBitmapInfo = static_cast<uint32_t>(kCGImageAlphaNoneSkipLast) | static_cast<uint32_t>(kCGBitmapByteOrder32Big);

NSString* toNSString(const std::string& text) {
    NSString* value = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return value != nil ? value : @"";
}

class fatalFailure : public std::runtime_error {
public:
    fatalFailure(int code, const std::string& message, std::string changedPath, bool reported)
        : std::runtime_error(message), code_(code), changedPath_(std::move(changedPath)), reported_(reported) {}

    int code() const noexcept { return code_; }
    const std::string& changedPath() const noexcept { return changedPath_; }
    bool reported() const noexcept { return reported_; }

private:
    int code_;
    std::string changedPath_;
    bool reported_;
};

enum class checkStatus { ok, changed, resource, other, cancelled };

struct checkOutcome {
    checkStatus status = checkStatus::ok;
    std::string message;
};

checkStatus classifyErrno(int error) {
    switch (error) {
        case ENOENT:
        case ENOTDIR:
        case EACCES:
        case EPERM:
        case ELOOP:
            return checkStatus::changed;
        case EMFILE:
        case ENFILE:
        case ENOMEM:
        case ENOBUFS:
            return checkStatus::resource;
        default:
            return checkStatus::other;
    }
}

int codeFor(checkStatus status) {
    return status == checkStatus::resource ? kResourceFailure : kUnconfirmedIo;
}

std::string errnoText(int error) {
    return std::string(std::strerror(error)) + " (errno " + std::to_string(error) + ")";
}

enum class queryResult { ok, cancelled, failed };

queryResult lstatRetry(const std::string& path, struct stat& info, const std::function<bool()>& cancelled, int& error) {
    for (;;) {
        if (::lstat(path.c_str(), &info) == 0) {
            return queryResult::ok;
        }
        error = errno;
        if (error != EINTR) {
            return queryResult::failed;
        }
        if (cancelled && cancelled()) {
            return queryResult::cancelled;
        }
    }
}

queryResult fstatRetry(int fd, struct stat& info, const std::function<bool()>& cancelled, int& error) {
    for (;;) {
        if (::fstat(fd, &info) == 0) {
            return queryResult::ok;
        }
        error = errno;
        if (error != EINTR) {
            return queryResult::failed;
        }
        if (cancelled && cancelled()) {
            return queryResult::cancelled;
        }
    }
}

queryResult openRetry(const std::string& path, const std::function<bool()>& cancelled, int& fd, int& error) {
    for (;;) {
        fd = ::open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
        if (fd >= 0) {
            return queryResult::ok;
        }
        error = errno;
        if (error != EINTR) {
            return queryResult::failed;
        }
        if (cancelled && cancelled()) {
            return queryResult::cancelled;
        }
    }
}

struct fileReadFailure { int code; };

enum class readResult { ok, cancelled };

readResult readExactly(int fd, std::uint64_t offset, std::uint8_t* buffer, std::size_t length, const std::function<bool()>& cancelled) {
    std::size_t total = 0;
    while (total < length) {
        const ssize_t got = ::pread(fd, buffer + total, length - total, static_cast<off_t>(offset + total));
        if (got < 0) {
            if (errno == EINTR) {
                if (cancelled && cancelled()) {
                    return readResult::cancelled;
                }
                continue;
            }
            throw fileReadFailure{errno};
        }
        if (got == 0) {
            throw fileReadFailure{EIO};
        }
        total += static_cast<std::size_t>(got);
    }
    return readResult::ok;
}

bool sameInstant(const struct timespec& value, const fileInstant& recorded) {
    return static_cast<std::int64_t>(value.tv_sec) == recorded.seconds && static_cast<int>(value.tv_nsec) == recorded.nanoseconds;
}

bool matchesStamp(const struct stat& info, const fileStamp& stamp) {
    if (static_cast<std::uint64_t>(info.st_dev) != stamp.device) {
        return false;
    }
    if (static_cast<std::uint64_t>(info.st_ino) != stamp.inode) {
        return false;
    }
    if (static_cast<std::uint32_t>(info.st_mode & S_IFMT) != stamp.fileType) {
        return false;
    }
    if (static_cast<std::uint64_t>(info.st_size) != stamp.byteSize) {
        return false;
    }
    if (stamp.modified.has_value() && !sameInstant(info.st_mtimespec, *stamp.modified)) {
        return false;
    }
    if (stamp.changed.has_value() && !sameInstant(info.st_ctimespec, *stamp.changed)) {
        return false;
    }
    return true;
}

bool checkedMultiply(std::uint64_t left, std::uint64_t right, std::uint64_t limit, std::uint64_t& product) {
    if (left == 0 || right == 0) {
        product = 0;
        return true;
    }
    if (left > limit / right) {
        return false;
    }
    product = left * right;
    return product <= limit;
}

bool checkedAdd(std::uint64_t left, std::uint64_t right, std::uint64_t limit, std::uint64_t& sum) {
    if (left > limit - right) {
        return false;
    }
    sum = left + right;
    return true;
}

// 停止读取后必须等待在途回调结束，句柄才允许关闭。
struct fileWindow {
    int fd = -1;
    std::uint64_t base = 0;
    std::uint64_t length = 0;
    const std::function<bool()>* cancelled = nullptr;
    std::mutex mutex;
    std::condition_variable idle;
    int active = 0;
    int readError = 0;
    bool stopped = false;
};

size_t windowBytesAtPosition(void* info, void* buffer, off_t position, size_t count) {
    auto* holder = static_cast<std::shared_ptr<fileWindow>*>(info);
    fileWindow* window = holder != nullptr ? holder->get() : nullptr;
    if (window == nullptr || position < 0 || static_cast<std::uint64_t>(position) >= window->length) {
        return 0;
    }
    int readError = 0;
    std::unique_lock<std::mutex> lock(window->mutex);
    if (window->stopped) {
        return 0;
    }
    ++window->active;
    lock.unlock();

    const std::uint64_t limit = window->base + window->length;
    std::size_t total = 0;
    while (total < count) {
        const std::uint64_t absolute = window->base + static_cast<std::uint64_t>(position) + total;
        if (absolute >= limit) {
            break;
        }
        const std::size_t want = static_cast<std::size_t>(std::min<std::uint64_t>(count - total, limit - absolute));
        const ssize_t got = ::pread(window->fd, static_cast<char*>(buffer) + total, want, static_cast<off_t>(absolute));
        if (got < 0) {
            if (errno == EINTR) {
                if (window->cancelled != nullptr && (*window->cancelled)()) {
                    break;
                }
                continue;
            }
            readError = errno;
            break;
        }
        if (got == 0) {
            readError = EIO;
            break;
        }
        total += static_cast<std::size_t>(got);
    }

    lock.lock();
    if (window->readError == 0) { window->readError = readError; }
    --window->active;
    if (window->active == 0) {
        window->idle.notify_all();
    }
    return total;
}

void windowRelease(void* info) {
    delete static_cast<std::shared_ptr<fileWindow>*>(info);
}

void stopWindowReads(fileWindow& window) {
    std::unique_lock<std::mutex> lock(window.mutex);
    window.stopped = true;
    window.idle.wait(lock, [&window] { return window.active == 0; });
}

class sourceHandle {
public:
    sourceHandle() = default;
    sourceHandle(const sourceHandle&) = delete;
    sourceHandle& operator=(const sourceHandle&) = delete;
    ~sourceHandle() { release(); }

    CGImageSourceRef source() const { return source_; }

    bool open(const std::shared_ptr<fileWindow>& window) {
        if (window == nullptr || window->length == 0 || window->fd < 0) {
            return false;
        }
        auto* shared = new std::shared_ptr<fileWindow>(window);
        CGDataProviderDirectCallbacks callbacks = {0, nullptr, nullptr, windowBytesAtPosition, windowRelease};
        provider_ = CGDataProviderCreateDirect(shared, static_cast<off_t>(window->length), &callbacks);
        if (provider_ == nullptr) {
            delete shared;
            return false;
        }
        window_ = window;
        source_ = CGImageSourceCreateWithDataProvider(provider_, nullptr);
        return source_ != nullptr;
    }

    void release() {
        if (source_ != nullptr) {
            CFRelease(source_);
            source_ = nullptr;
        }
        if (provider_ != nullptr) {
            CFRelease(provider_);
            provider_ = nullptr;
        }
        if (window_ != nullptr) {
            stopWindowReads(*window_);
            window_.reset();
        }
    }

private:
    CGImageSourceRef source_ = nullptr;
    CGDataProviderRef provider_ = nullptr;
    std::shared_ptr<fileWindow> window_;
};

class leaseGuard {
public:
    leaseGuard(id<similarityBridgeResources> resources, NSUUID* leaseId) : resources_(resources), leaseId_(leaseId) {}
    leaseGuard(const leaseGuard&) = delete;
    leaseGuard& operator=(const leaseGuard&) = delete;
    ~leaseGuard() { release(); }

    NSUUID* leaseId() const { return leaseId_; }

    void release() {
        if (leaseId_ != nil) {
            [resources_ releaseLease:leaseId_];
            leaseId_ = nil;
        }
    }

    void handOver() { leaseId_ = nil; }

private:
    id<similarityBridgeResources> resources_;
    NSUUID* leaseId_;
};

struct ifdEntry {
    std::uint16_t tag = 0;
    std::uint16_t type = 0;
    std::uint32_t count = 0;
    std::uint8_t value[4] = {0, 0, 0, 0};
};

struct ifdDirectory {
    std::vector<ifdEntry> entries;
    std::uint64_t nextOffset = 0;
};

std::uint16_t readU16(const std::uint8_t* bytes, bool bigEndian) {
    return bigEndian ? static_cast<std::uint16_t>((bytes[0] << 8) | bytes[1])
                     : static_cast<std::uint16_t>((bytes[1] << 8) | bytes[0]);
}

std::uint32_t readU32(const std::uint8_t* bytes, bool bigEndian) {
    return bigEndian ? (static_cast<std::uint32_t>(bytes[0]) << 24) | (static_cast<std::uint32_t>(bytes[1]) << 16) |
                           (static_cast<std::uint32_t>(bytes[2]) << 8) | bytes[3]
                     : (static_cast<std::uint32_t>(bytes[3]) << 24) | (static_cast<std::uint32_t>(bytes[2]) << 16) |
                           (static_cast<std::uint32_t>(bytes[1]) << 8) | bytes[0];
}

std::uint32_t typeSize(std::uint16_t type) {
    switch (type) {
        case 1:
        case 2:
        case 6:
        case 7:
            return 1;
        case 3:
        case 8:
            return 2;
        case 4:
        case 9:
        case 11:
            return 4;
        case 5:
        case 10:
        case 12:
            return 8;
        default:
            return 0;
    }
}

bool entryValue(const ifdEntry& entry, bool bigEndian, std::uint64_t& value) {
    const std::uint32_t size = typeSize(entry.type);
    if (size == 0 || entry.count != 1 || size > 4) {
        return false;
    }
    value = size == 2 ? readU16(entry.value, bigEndian) : readU32(entry.value, bigEndian);
    return true;
}

const ifdEntry* findEntry(const ifdDirectory& directory, std::uint16_t tag) {
    for (const ifdEntry& entry : directory.entries) {
        if (entry.tag == tag) {
            return &entry;
        }
    }
    return nullptr;
}

struct containerPreview {
    bool found = false;
    std::uint64_t offset = 0;
    std::uint64_t length = 0;
    int orientation = 0;
    std::string kind;
    std::string message;
};

struct jpegScan {
    bool valid = false;
    std::uint64_t width = 0;
    std::uint64_t height = 0;
    std::string message;
};

struct decodePlan {
    std::uint64_t nativeWidth = 0;
    std::uint64_t nativeHeight = 0;
    std::uint64_t bytesPerPixel = 4;
    int orientation = 1;
    std::uint64_t correctedWidth = 0;
    std::uint64_t correctedHeight = 0;
    int targetWidth = 0;
    int targetHeight = 0;
    std::uint64_t inputBytes = 0;
    std::uint64_t reserveBytes = 0;
    std::uint64_t grantedBytes = 0;
};

struct sourceProperties {
    std::uint64_t width = 0;
    std::uint64_t height = 0;
    std::uint64_t depth = 8;
    int orientation = 0;
    bool hasOrientation = false;
};

bool computeTarget(std::uint64_t correctedWidth, std::uint64_t correctedHeight, int maxLongEdge, int& targetWidth, int& targetHeight) {
    if (correctedWidth == 0 || correctedHeight == 0 || maxLongEdge <= 0) {
        return false;
    }
    const std::uint64_t longEdge = std::max(correctedWidth, correctedHeight);
    const std::uint64_t targetLong = std::min<std::uint64_t>(longEdge, static_cast<std::uint64_t>(maxLongEdge));
    std::uint64_t width = targetLong;
    std::uint64_t height = targetLong;
    if (correctedWidth >= correctedHeight) {
        height = std::max<std::uint64_t>(1, (correctedHeight * targetLong + longEdge / 2) / longEdge);
        height = std::min(height, correctedHeight);
    } else {
        width = std::max<std::uint64_t>(1, (correctedWidth * targetLong + longEdge / 2) / longEdge);
        width = std::min(width, correctedWidth);
    }
    if (width == 0 || height == 0 || width > static_cast<std::uint64_t>(std::numeric_limits<int>::max()) ||
        height > static_cast<std::uint64_t>(std::numeric_limits<int>::max())) {
        return false;
    }
    targetWidth = static_cast<int>(width);
    targetHeight = static_cast<int>(height);
    return true;
}

bool swapAxes(int orientation) {
    return orientation >= 5 && orientation <= 8;
}

CGAffineTransform orientationTransform(int orientation, std::uint64_t nativeWidth, std::uint64_t nativeHeight) {
    const CGFloat width = static_cast<CGFloat>(nativeWidth);
    const CGFloat height = static_cast<CGFloat>(nativeHeight);
    switch (orientation) {
        case 2:
            return CGAffineTransformMake(-1, 0, 0, 1, width, 0);
        case 3:
            return CGAffineTransformMake(-1, 0, 0, -1, width, height);
        case 4:
            return CGAffineTransformMake(1, 0, 0, -1, 0, height);
        case 5:
            return CGAffineTransformMake(0, -1, -1, 0, height, width);
        case 6:
            return CGAffineTransformMake(0, -1, 1, 0, 0, width);
        case 7:
            return CGAffineTransformMake(0, 1, 1, 0, 0, 0);
        case 8:
            return CGAffineTransformMake(0, 1, -1, 0, height, 0);
        default:
            return CGAffineTransformIdentity;
    }
}

template <typename Work>
void runPooled(Work&& work) {
    std::exception_ptr pending;
    @autoreleasepool {
        try {
            work();
        } catch (...) {
            pending = std::current_exception();
        }
    }
    if (pending != nullptr) {
        std::rethrow_exception(pending);
    }
}

const char* kindName(sourceKind kind) {
    switch (kind) {
        case sourceKind::jpeg:
            return "jpeg";
        case sourceKind::rawPreview:
            return "rawPreview";
        case sourceKind::rawDecode:
            return "rawDecode";
    }
    return "unknown";
}

const char* resourceName(similarityBridgeResource resource) {
    switch (resource) {
        case batchVerification:
            return "batchVerification";
        case imageDecode:
            return "imageDecode";
        case rawFullDecode:
            return "rawFullDecode";
    }
    return "unknown";
}

using ownedImage = std::unique_ptr<CGImage, decltype(&CGImageRelease)>;

#if defined(appFlowCheck)
struct verificationStats {
    std::atomic<unsigned long long> calls{0};
    std::atomic<unsigned long long> sources{0};
    std::atomic<unsigned long long> nanoseconds{0};
};

struct verificationTimer {
    verificationStats& stats;
    std::chrono::steady_clock::time_point start;

    explicit verificationTimer(verificationStats& stats) : stats(stats), start(std::chrono::steady_clock::now()) {
        ++stats.calls;
    }

    ~verificationTimer() {
        stats.nanoseconds += std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - start).count();
    }
};
#endif

class platformSource final : public platformImageSource {
#if defined(appFlowCheck)
    verificationStats batchStats;
    verificationStats beforeStats;
    verificationStats afterStats;
#endif
public:
    platformSource(sourceManifest manifest, NSUUID* requestId, id<similarityBridgeResources> resources, std::function<bool()> cancelled,
                   failureSink reportFailure)
        : manifest_(std::move(manifest)),
          requestId_(requestId),
          resources_(resources),
          cancelled_(std::move(cancelled)),
          reportFailure_(std::move(reportFailure)) {}

#if defined(appFlowCheck)
    ~platformSource() override {
        std::fprintf(stderr, "nativeVerification request=%s batchCalls=%llu batchSources=%llu batchNs=%llu "
                             "beforeCalls=%llu beforeSources=%llu beforeNs=%llu afterCalls=%llu afterSources=%llu afterNs=%llu\n",
                     requestId_.UUIDString.UTF8String, batchStats.calls.load(), batchStats.sources.load(), batchStats.nanoseconds.load(),
                     beforeStats.calls.load(), beforeStats.sources.load(), beforeStats.nanoseconds.load(),
                     afterStats.calls.load(), afterStats.sources.load(), afterStats.nanoseconds.load());
    }
#endif

    bool supports(const photoAsset& asset, sourceKind kind) const override {
        const sourceFile* file = selectFile(asset, kind);
        if (file == nullptr) {
            return false;
        }
        return manifest_.stampsByPath.find(file->path) != manifest_.stampsByPath.end();
    }

    pixelBuffer fetch(const photoAsset& asset, sourceKind kind, int maxLongEdge, int& sourceWidth, int& sourceHeight) override {
        sourceWidth = 0;
        sourceHeight = 0;
        ensureRunning();
        if (maxLongEdge <= 0) {
            throw sourceError("目标长边必须为正");
        }
        const sourceFile* file = selectFile(asset, kind);
        if (file == nullptr) {
            throw sourceError("来源不存在");
        }
        if (manifest_.stampsByPath.find(file->path) == manifest_.stampsByPath.end()) {
            report(kUnconfirmedIo, "清单缺少源文件版本记录: " + file->path, std::string());
            throw sourceError("清单缺少源文件版本记录");
        }

        int fd = -1;
        try {
            verifyPhoto(asset, file->path, &fd);
            pixelBuffer buffer;
            int correctedWidth = 0;
            int correctedHeight = 0;
            const auto window = std::make_shared<fileWindow>();
            std::exception_ptr decodeFailure;
            try {
                runPooled([&] { buffer = decodeAsset(*file, kind, maxLongEdge, fd, correctedWidth, correctedHeight, window); });
            } catch (const fileReadFailure& error) {
                window->readError = error.code;
            } catch (const sourceError&) {
                decodeFailure = std::current_exception();
            }
#if defined(appFlowCheck)
            if (manifest_.observe) { manifest_.observe("afterRead", file->path); }
#endif
            verifyAfterRead(asset, file->path, fd);
            if (window->readError != 0) {
                const checkStatus status = classifyErrno(window->readError);
                const int code = status == checkStatus::changed ? kInputChanged : codeFor(status);
                throw fatalFailure(code, "读取失败: " + file->path + " " + errnoText(window->readError),
                                   status == checkStatus::changed ? file->path : std::string(), false);
            }
            if (decodeFailure) { std::rethrow_exception(decodeFailure); }
            closeHandle(fd);
            ensureRunning();
            sourceWidth = correctedWidth;
            sourceHeight = correctedHeight;
            return buffer;
        } catch (const fatalFailure& failure) {
            closeHandle(fd);
            if (!failure.reported()) {
                report(failure.code(), failure.what(), failure.changedPath());
            }
            throw sourceError(failure.what());
        } catch (const sourceError&) {
            closeHandle(fd);
            throw;
        } catch (const std::bad_alloc&) {
            closeHandle(fd);
            report(kResourceFailure, "图像来源内存不足", std::string());
            throw sourceError("图像来源内存不足");
        } catch (const std::exception& error) {
            closeHandle(fd);
            report(kUnconfirmedIo, std::string("图像来源内部错误: ") + error.what(), std::string());
            throw sourceError(error.what());
        }
    }

    // 整批复核由本方法自行申请并归还 batchVerification 额度，调用方不得重复申请
    void verifyBatch() override {
        if (isCancelled()) {
            return;
        }
        NSUUID* leaseId = [resources_ acquireForRequestId:requestId_ resource:batchVerification decodeKey:nil bytes:0];
        if (leaseId == nil) {
            if (!isCancelled()) {
                report(kResourceFailure, "整批复核额度不足", std::string());
            }
            return;
        }
        leaseGuard guard(resources_, leaseId);
        try {
            verifyEverything();
        } catch (const fatalFailure&) {
        } catch (const sourceError&) {
        } catch (const std::bad_alloc&) {
            report(kResourceFailure, "整批复核内存不足", std::string());
        } catch (const std::exception& error) {
            report(kUnconfirmedIo, std::string("整批复核内部错误: ") + error.what(), std::string());
        }
    }

private:
    bool isCancelled() const { return cancelled_ && cancelled_(); }

    void ensureRunning() {
        if (isCancelled()) {
            throw sourceError("已取消");
        }
        if (stopped_.load(std::memory_order_relaxed)) {
            throw sourceError("已记录致命原因，停止读取");
        }
    }

    void report(int code, const std::string& message, const std::string& changedPath) {
        stopped_.store(true, std::memory_order_relaxed);
        if (reportFailure_) {
            reportFailure_(code, message, changedPath);
        }
#if defined(appFlowCheck)
        if (code == kResourceFailure && manifest_.observe) { manifest_.observe("resourceFailure", changedPath); }
#endif
    }

    static void closeHandle(int& fd) {
        if (fd >= 0) {
            ::close(fd);
            fd = -1;
        }
    }

    static const sourceFile* selectFile(const photoAsset& asset, sourceKind kind) {
        const bool wantRaw = kind != sourceKind::jpeg;
        for (const sourceFile& file : asset.files) {
            if (file.raw == wantRaw) {
                return &file;
            }
        }
        return nullptr;
    }

    checkOutcome checkRoot() {
        checkOutcome outcome;
        struct stat info {};
        int error = 0;
        const queryResult result = lstatRetry(manifest_.rootPath, info, cancelled_, error);
        if (result == queryResult::cancelled) {
            outcome.status = checkStatus::cancelled;
            outcome.message = "已取消";
            return outcome;
        }
        if (result == queryResult::failed) {
            outcome.status = classifyErrno(error);
            outcome.message = "根目录无法检查: " + manifest_.rootPath + " " + errnoText(error);
            return outcome;
        }
        if (!S_ISDIR(info.st_mode)) {
            outcome.status = checkStatus::changed;
            outcome.message = "根目录不再是目录: " + manifest_.rootPath;
            return outcome;
        }
        if (static_cast<std::uint64_t>(info.st_dev) != manifest_.rootDevice ||
            static_cast<std::uint64_t>(info.st_ino) != manifest_.rootInode) {
            outcome.status = checkStatus::changed;
            outcome.message = "根目录身份变化: " + manifest_.rootPath;
            return outcome;
        }
        return outcome;
    }

    checkOutcome checkSource(const std::string& path, const fileStamp& stamp, int* keepFd) {
        checkOutcome outcome;
        struct stat pathInfo {};
        int error = 0;
        queryResult result = lstatRetry(path, pathInfo, cancelled_, error);
        if (result == queryResult::cancelled) {
            outcome.status = checkStatus::cancelled;
            outcome.message = "已取消";
            return outcome;
        }
        if (result == queryResult::failed) {
            outcome.status = classifyErrno(error);
            outcome.message = "源文件无法检查: " + path + " " + errnoText(error);
            return outcome;
        }
        if (!S_ISREG(pathInfo.st_mode)) {
            outcome.status = checkStatus::changed;
            outcome.message = "源文件不再是普通文件: " + path;
            return outcome;
        }
        if (!matchesStamp(pathInfo, stamp)) {
            outcome.status = checkStatus::changed;
            outcome.message = "源文件版本属性变化: " + path;
            return outcome;
        }

        int fd = -1;
#if defined(appFlowCheck)
        if (manifest_.observe) { manifest_.observe(keepFd ? "fetchOpen" : "verifyOpen", path); }
#endif
        result = openRetry(path, cancelled_, fd, error);
        if (result == queryResult::cancelled) {
            outcome.status = checkStatus::cancelled;
            outcome.message = "已取消";
            return outcome;
        }
        if (result == queryResult::failed) {
            outcome.status = classifyErrno(error);
            outcome.message = "源文件无法打开: " + path + " " + errnoText(error);
            return outcome;
        }

        struct stat handleInfo {};
        result = fstatRetry(fd, handleInfo, cancelled_, error);
        if (result == queryResult::cancelled) {
            ::close(fd);
            outcome.status = checkStatus::cancelled;
            outcome.message = "已取消";
            return outcome;
        }
        if (result == queryResult::failed) {
            ::close(fd);
            outcome.status = classifyErrno(error);
            outcome.message = "源文件句柄无法检查: " + path + " " + errnoText(error);
            return outcome;
        }
        if (!S_ISREG(handleInfo.st_mode) || handleInfo.st_dev != pathInfo.st_dev || handleInfo.st_ino != pathInfo.st_ino ||
            !matchesStamp(handleInfo, stamp)) {
            ::close(fd);
            outcome.status = checkStatus::changed;
            outcome.message = "源文件句柄与扫描记录不一致: " + path;
            return outcome;
        }
        if (keepFd != nullptr) {
            *keepFd = fd;
        } else {
            ::close(fd);
        }
        return outcome;
    }

    void applyOutcome(const checkOutcome& outcome, const std::string& changedPath, bool& changed, std::string& firstMessage) {
        if (outcome.status == checkStatus::ok) {
            return;
        }
        if (outcome.status == checkStatus::cancelled) {
            throw sourceError("已取消");
        }
        if (outcome.status == checkStatus::changed) {
#if defined(appFlowCheck)
            if (manifest_.observe) { manifest_.observe("inputChange", changedPath); }
#endif
            report(kInputChanged, outcome.message, changedPath);
            if (!changed) {
                firstMessage = outcome.message;
            }
            changed = true;
            return;
        }
        const int code = codeFor(outcome.status);
        report(code, outcome.message, std::string());
        throw fatalFailure(code, outcome.message, std::string(), true);
    }

    const fileStamp& requireStamp(const std::string& path) {
        const auto stamp = manifest_.stampsByPath.find(path);
        if (stamp == manifest_.stampsByPath.end()) {
            const std::string message = "清单缺少源文件版本记录: " + path;
            report(kUnconfirmedIo, message, std::string());
            throw fatalFailure(kUnconfirmedIo, message, std::string(), true);
        }
        return stamp->second;
    }

    void verifyPhoto(const photoAsset& asset, const std::string& keepPath, int* keepFd) {
#if defined(appFlowCheck)
        verificationTimer timer(beforeStats);
#endif
        bool changed = false;
        std::string firstMessage;
        applyOutcome(checkRoot(), manifest_.rootPath, changed, firstMessage);
        for (const sourceFile& file : asset.files) {
            if (isCancelled()) {
                throw sourceError("已取消");
            }
            const fileStamp& stamp = requireStamp(file.path);
            int* keep = (keepFd != nullptr && file.path == keepPath) ? keepFd : nullptr;
#if defined(appFlowCheck)
            ++beforeStats.sources;
#endif
            applyOutcome(checkSource(file.path, stamp, keep), file.path, changed, firstMessage);
        }
        if (changed) {
            throw fatalFailure(kInputChanged, firstMessage, std::string(), true);
        }
    }

    void verifyAfterRead(const photoAsset& asset, const std::string& readPath, int fd) {
#if defined(appFlowCheck)
        verificationTimer timer(afterStats);
#endif
        bool changed = false;
        std::string firstMessage;
        applyOutcome(checkRoot(), manifest_.rootPath, changed, firstMessage);
        for (const sourceFile& file : asset.files) {
            if (isCancelled()) {
                throw sourceError("已取消");
            }
            const fileStamp& stamp = requireStamp(file.path);
#if defined(appFlowCheck)
            ++afterStats.sources;
#endif
            applyOutcome(checkSource(file.path, stamp, nullptr), file.path, changed, firstMessage);
        }
        if (fd >= 0) {
            const fileStamp& stamp = requireStamp(readPath);
            struct stat handleInfo {};
            int error = 0;
            const queryResult result = fstatRetry(fd, handleInfo, cancelled_, error);
            if (result == queryResult::cancelled) {
                throw sourceError("已取消");
            }
            if (result == queryResult::failed) {
                const checkStatus status = classifyErrno(error);
                const std::string message = "读取句柄无法复核: " + readPath + " " + errnoText(error);
                const int code = codeFor(status);
                report(code, message, std::string());
                throw fatalFailure(code, message, std::string(), true);
            }
            if (!S_ISREG(handleInfo.st_mode) || !matchesStamp(handleInfo, stamp)) {
                const std::string message = "读取句柄与扫描记录不一致: " + readPath;
                report(kInputChanged, message, readPath);
                throw fatalFailure(kInputChanged, message, readPath, true);
            }
        }
        if (changed) {
            throw fatalFailure(kInputChanged, firstMessage, std::string(), true);
        }
    }

    void verifyEverything() {
#if defined(appFlowCheck)
        verificationTimer timer(batchStats);
#endif
        bool changed = false;
        std::string firstMessage;
        applyOutcome(checkRoot(), manifest_.rootPath, changed, firstMessage);
        std::vector<std::string> paths;
        paths.reserve(manifest_.stampsByPath.size());
        for (const auto& entry : manifest_.stampsByPath) {
            paths.push_back(entry.first);
        }
        std::sort(paths.begin(), paths.end());
        for (const std::string& path : paths) {
            if (isCancelled()) {
                throw sourceError("已取消");
            }
#if defined(appFlowCheck)
            ++batchStats.sources;
#endif
            applyOutcome(checkSource(path, manifest_.stampsByPath.at(path), nullptr), path, changed, firstMessage);
        }
        if (changed) {
            throw fatalFailure(kInputChanged, firstMessage, std::string(), true);
        }
    }

    NSUUID* acquireLease(similarityBridgeResource resource, NSString* decodeKey, std::uint64_t bytes) {
        NSUUID* leaseId = [resources_ acquireForRequestId:requestId_ resource:resource decodeKey:decodeKey bytes:bytes];
        if (leaseId == nil) {
            if (isCancelled()) {
                throw sourceError("已取消");
            }
            const std::string message = std::string("解码额度不足: ") + resourceName(resource);
            report(kResourceFailure, message, std::string());
            throw fatalFailure(kResourceFailure, message, std::string(), true);
        }
        return leaseId;
    }

    std::string decodeKeyFor(const sourceFile& file, const fileStamp& stamp, sourceKind kind, int targetWidth, int targetHeight,
                             const char* path) const {
        std::string key = file.path;
        key += '|';
        key += std::to_string(stamp.device);
        key += '|';
        key += std::to_string(stamp.inode);
        key += '|';
        key += std::to_string(stamp.byteSize);
        key += '|';
        key += stamp.modified.has_value() ? std::to_string(stamp.modified->seconds) + "." + std::to_string(stamp.modified->nanoseconds)
                                          : std::string("-");
        key += '|';
        key += stamp.changed.has_value() ? std::to_string(stamp.changed->seconds) + "." + std::to_string(stamp.changed->nanoseconds)
                                         : std::string("-");
        key += '|';
        key += kindName(kind);
        key += '|';
        key += std::to_string(targetWidth);
        key += 'x';
        key += std::to_string(targetHeight);
        key += "|rgbx8|";
        key += path;
        return key;
    }

    bool readDirectory(int fd, std::uint64_t fileSize, std::uint64_t offset, bool bigEndian, ifdDirectory& directory,
                       std::string& message) {
        if (offset + 2 > fileSize) {
            message = "容器目录偏移越界";
            return false;
        }
        std::uint8_t countBytes[2] = {0, 0};
        if (readExactly(fd, offset, countBytes, 2, cancelled_) != readResult::ok) {
            message = "容器目录无法读取";
            return false;
        }
        const std::uint32_t count = readU16(countBytes, bigEndian);
        if (count == 0 || count > kMaxDirectoryEntries) {
            message = "容器目录项数无效";
            return false;
        }
        const std::uint64_t bodyBytes = static_cast<std::uint64_t>(count) * 12 + 4;
        if (offset + 2 + bodyBytes > fileSize) {
            message = "容器目录截断";
            return false;
        }
        std::vector<std::uint8_t> body(static_cast<std::size_t>(bodyBytes));
        if (readExactly(fd, offset + 2, body.data(), body.size(), cancelled_) != readResult::ok) {
            message = "容器目录无法读取";
            return false;
        }
        directory.entries.clear();
        directory.entries.reserve(count);
        for (std::uint32_t index = 0; index < count; ++index) {
            const std::uint8_t* raw = body.data() + static_cast<std::size_t>(index) * 12;
            ifdEntry entry;
            entry.tag = readU16(raw, bigEndian);
            entry.type = readU16(raw + 2, bigEndian);
            entry.count = readU32(raw + 4, bigEndian);
            std::memcpy(entry.value, raw + 8, 4);
            directory.entries.push_back(entry);
        }
        directory.nextOffset = readU32(body.data() + static_cast<std::size_t>(count) * 12, bigEndian);
        return true;
    }

    bool readContainerHeader(int fd, std::uint64_t fileSize, bool& bigEndian, std::string& kind, std::uint8_t* header,
                             std::string& message) {
        if (fileSize < 16) {
            message = "RAW 容器过短";
            return false;
        }
        if (readExactly(fd, 0, header, 16, cancelled_) != readResult::ok) {
            message = "RAW 容器头部无法读取";
            return false;
        }
        if (header[0] == 'I' && header[1] == 'I') {
            bigEndian = false;
        } else if (header[0] == 'M' && header[1] == 'M') {
            bigEndian = true;
        } else {
            message = "RAW 容器字节序无效";
            return false;
        }
        const std::uint16_t magic = readU16(header + 2, bigEndian);
        if (magic == 0x0055) {
            kind = "rw2";
            return true;
        }
        if (magic == 42 && header[8] == 'C' && header[9] == 'R') {
            kind = "cr2";
            return true;
        }
        message = "不是已支持的 RAW 容器";
        return false;
    }

    containerPreview readContainerPreview(int fd, std::uint64_t fileSize) {
        containerPreview preview;
        bool bigEndian = false;
        std::string kind;
        std::uint8_t header[16] = {0};
        if (!readContainerHeader(fd, fileSize, bigEndian, kind, header, preview.message)) {
            return preview;
        }
        preview.kind = kind;

        std::uint64_t ifdOffset = readU32(header + 4, bigEndian);
        if (kind == "rw2") {
            ifdDirectory directory;
            if (!readDirectory(fd, fileSize, ifdOffset, bigEndian, directory, preview.message)) {
                return preview;
            }
            const ifdEntry* jpgFromRaw = findEntry(directory, 0x002E);
            if (jpgFromRaw == nullptr || jpgFromRaw->type != 7 || jpgFromRaw->count <= 4) {
                preview.message = "RW2 缺少 0x002E 内嵌预览";
                return preview;
            }
            preview.offset = readU32(jpgFromRaw->value, bigEndian);
            preview.length = jpgFromRaw->count;
            const ifdEntry* orientation = findEntry(directory, 0x0112);
            std::uint64_t value = 0;
            if (orientation != nullptr && entryValue(*orientation, bigEndian, value) && value >= 1 && value <= 8) {
                preview.orientation = static_cast<int>(value);
            }
            preview.found = true;
            return preview;
        }

        std::vector<std::uint64_t> visited;
        for (std::uint64_t depth = 0; depth < kMaxDirectoryDepth && ifdOffset != 0; ++depth) {
            if (std::find(visited.begin(), visited.end(), ifdOffset) != visited.end()) {
                preview.message = "CR2 目录出现循环";
                return preview;
            }
            visited.push_back(ifdOffset);
            ifdDirectory directory;
            if (!readDirectory(fd, fileSize, ifdOffset, bigEndian, directory, preview.message)) {
                return preview;
            }
            std::uint64_t offset = 0;
            std::uint64_t length = 0;
            bool located = false;
            const ifdEntry* interchange = findEntry(directory, 0x0201);
            const ifdEntry* interchangeLength = findEntry(directory, 0x0202);
            if (interchange != nullptr && interchangeLength != nullptr && entryValue(*interchange, bigEndian, offset) &&
                entryValue(*interchangeLength, bigEndian, length)) {
                located = true;
            } else {
                const ifdEntry* compression = findEntry(directory, 0x0103);
                const ifdEntry* stripOffsets = findEntry(directory, 0x0111);
                const ifdEntry* stripCounts = findEntry(directory, 0x0117);
                std::uint64_t compressionValue = 0;
                if (compression != nullptr && stripOffsets != nullptr && stripCounts != nullptr &&
                    entryValue(*compression, bigEndian, compressionValue) && compressionValue == 6 && stripOffsets->count == 1 &&
                    stripCounts->count == 1 && entryValue(*stripOffsets, bigEndian, offset) &&
                    entryValue(*stripCounts, bigEndian, length)) {
                    located = true;
                }
            }
            if (located && length > 0) {
                preview.offset = offset;
                preview.length = length;
                const ifdEntry* orientation = findEntry(directory, 0x0112);
                std::uint64_t value = 0;
                if (orientation != nullptr && entryValue(*orientation, bigEndian, value) && value >= 1 && value <= 8) {
                    preview.orientation = static_cast<int>(value);
                }
                preview.found = true;
                return preview;
            }
            ifdOffset = directory.nextOffset;
        }
        preview.message = "CR2 缺少明确标示的独立 JPEG 区间";
        return preview;
    }

    jpegScan scanJpegRange(int fd, std::uint64_t offset, std::uint64_t length) {
        jpegScan scan;
        if (length < 4) {
            scan.message = "内嵌 JPEG 区间过短";
            return scan;
        }
        std::uint8_t marker[2] = {0, 0};
        if (readExactly(fd, offset, marker, 2, cancelled_) != readResult::ok) {
            scan.message = "内嵌 JPEG 起始标记无法读取";
            return scan;
        }
        if (marker[0] != 0xFF || marker[1] != 0xD8) {
            scan.message = "内嵌 JPEG 缺少起始标记";
            return scan;
        }
        if (readExactly(fd, offset + length - 2, marker, 2, cancelled_) != readResult::ok) {
            scan.message = "内嵌 JPEG 结束标记无法读取";
            return scan;
        }
        if (marker[0] != 0xFF || marker[1] != 0xD9) {
            scan.message = "内嵌 JPEG 缺少结束标记";
            return scan;
        }

        const std::uint64_t end = offset + length;
        std::uint64_t position = offset + 2;
        for (std::uint32_t visited = 0; visited < 256; ++visited) {
            if (position + 4 > end) {
                scan.message = "内嵌 JPEG 段截断";
                return scan;
            }
            std::uint8_t segment[4] = {0, 0, 0, 0};
            if (readExactly(fd, position, segment, 4, cancelled_) != readResult::ok) {
                scan.message = "内嵌 JPEG 段头无法读取";
                return scan;
            }
            if (segment[0] != 0xFF) {
                scan.message = "内嵌 JPEG 段标记无效";
                return scan;
            }
            const std::uint8_t id = segment[1];
            if (id == 0xD8 || id == 0x01 || (id >= 0xD0 && id <= 0xD7)) {
                position += 2;
                continue;
            }
            const std::uint64_t segmentLength = (static_cast<std::uint64_t>(segment[2]) << 8) | segment[3];
            if (segmentLength < 2 || position + 2 + segmentLength > end) {
                scan.message = "内嵌 JPEG 段长度越界";
                return scan;
            }
            if (id >= 0xC0 && id <= 0xCF && id != 0xC4 && id != 0xC8 && id != 0xCC) {
                std::uint8_t frame[5] = {0, 0, 0, 0, 0};
                if (readExactly(fd, position + 4, frame, 5, cancelled_) != readResult::ok) {
                    scan.message = "内嵌 JPEG 帧头无法读取";
                    return scan;
                }
                scan.height = (static_cast<std::uint64_t>(frame[1]) << 8) | frame[2];
                scan.width = (static_cast<std::uint64_t>(frame[3]) << 8) | frame[4];
                if (scan.width == 0 || scan.height == 0) {
                    scan.message = "内嵌 JPEG 尺寸无效";
                    return scan;
                }
                scan.valid = true;
                return scan;
            }
            if (id == 0xDA) {
                scan.message = "内嵌 JPEG 缺少帧头";
                return scan;
            }
            position += 2 + segmentLength;
        }
        scan.message = "内嵌 JPEG 段数量超限";
        return scan;
    }

    bool readProperties(CGImageSourceRef source, std::size_t index, sourceProperties& properties, std::string& message) {
        NSDictionary* dictionary = (__bridge_transfer NSDictionary*)CGImageSourceCopyPropertiesAtIndex(source, index, nullptr);
        if (dictionary == nil) {
            message = "无法读取图像属性";
            return false;
        }
        id width = dictionary[(__bridge NSString*)kCGImagePropertyPixelWidth];
        id height = dictionary[(__bridge NSString*)kCGImagePropertyPixelHeight];
        if (width == nil || height == nil) {
            message = "图像属性缺少像素尺寸";
            return false;
        }
        const long long widthValue = [width longLongValue];
        const long long heightValue = [height longLongValue];
        if (widthValue <= 0 || heightValue <= 0) {
            message = "图像属性像素尺寸无效";
            return false;
        }
        properties.width = static_cast<std::uint64_t>(widthValue);
        properties.height = static_cast<std::uint64_t>(heightValue);
        id depth = dictionary[(__bridge NSString*)kCGImagePropertyDepth];
        properties.depth = (depth != nil && [depth longLongValue] > 8) ? 16 : 8;
        id orientation = dictionary[(__bridge NSString*)kCGImagePropertyOrientation];
        if (orientation != nil) {
            const long long value = [orientation longLongValue];
            if (value >= 1 && value <= 8) {
                properties.orientation = static_cast<int>(value);
                properties.hasOrientation = true;
            }
        }
        return true;
    }

    static bool isJpegType(CGImageSourceRef source) {
        CFStringRef type = CGImageSourceGetType(source);
        if (type == nullptr) {
            return false;
        }
        NSString* identifier = (__bridge NSString*)type;
        return [identifier isEqualToString:@"public.jpeg"] || [identifier isEqualToString:@"public.jpeg-2000"];
    }

    void finalizePlan(decodePlan& plan, int maxLongEdge) {
        plan.correctedWidth = swapAxes(plan.orientation) ? plan.nativeHeight : plan.nativeWidth;
        plan.correctedHeight = swapAxes(plan.orientation) ? plan.nativeWidth : plan.nativeHeight;
        if (!computeTarget(plan.correctedWidth, plan.correctedHeight, maxLongEdge, plan.targetWidth, plan.targetHeight)) {
            throw sourceError("来源尺寸无法换算为目标尺寸");
        }
        std::uint64_t pixels = 0;
        if (!checkedMultiply(plan.nativeWidth, plan.nativeHeight, kMaxPixelCount, pixels)) {
            throw sourceError("来源像素数超出上限");
        }
        std::uint64_t decodeBytes = 0;
        if (!checkedMultiply(pixels, plan.bytesPerPixel, kMaxReserveBytes, decodeBytes)) {
            throw sourceError("来源解码字节超出上限");
        }
        std::uint64_t outputPixels = 0;
        if (!checkedMultiply(static_cast<std::uint64_t>(plan.targetWidth), static_cast<std::uint64_t>(plan.targetHeight),
                             kMaxPixelCount, outputPixels)) {
            throw sourceError("目标像素数超出上限");
        }
        std::uint64_t outputBytes = 0;
        if (!checkedMultiply(outputPixels, 4, kMaxReserveBytes, outputBytes)) {
            throw sourceError("目标位图字节超出上限");
        }
        std::uint64_t reserve = 0;
        if (!checkedAdd(plan.inputBytes, decodeBytes, kMaxReserveBytes, reserve) ||
            !checkedAdd(reserve, outputBytes, kMaxReserveBytes, plan.reserveBytes)) {
            throw sourceError("解码额度估算溢出");
        }
    }

    pixelBuffer renderImage(CGImageRef image, const decodePlan& plan, bool applyOrientation, leaseGuard& guard) {
        const std::size_t width = static_cast<std::size_t>(plan.targetWidth);
        const std::size_t height = static_cast<std::size_t>(plan.targetHeight);
        const std::size_t rowBytes = width * 4;
        std::uint64_t totalBytes = 0;
        if (!checkedMultiply(static_cast<std::uint64_t>(rowBytes), static_cast<std::uint64_t>(height), kMaxReserveBytes, totalBytes)) {
            throw sourceError("目标位图字节超出上限");
        }
        if (totalBytes > plan.grantedBytes) {
            const std::string message = "目标位图超出已授予的解码额度";
            report(kResourceFailure, message, std::string());
            throw fatalFailure(kResourceFailure, message, std::string(), true);
        }
        void* bytes = std::malloc(static_cast<std::size_t>(totalBytes));
        if (bytes == nullptr) {
            const std::string message = "目标位图分配失败";
            report(kResourceFailure, message, std::string());
            throw fatalFailure(kResourceFailure, message, std::string(), true);
        }
        std::memset(bytes, 0, static_cast<std::size_t>(totalBytes));

        CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (colorSpace == nullptr) {
            std::free(bytes);
            throw sourceError("无法创建 sRGB 色彩空间");
        }
        CGContextRef context = CGBitmapContextCreate(bytes, width, height, 8, rowBytes, colorSpace, kBitmapInfo);
        CGColorSpaceRelease(colorSpace);
        if (context == nullptr) {
            std::free(bytes);
            throw sourceError("无法创建位图上下文");
        }
        CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
        if (applyOrientation) {
            const std::uint64_t orientedWidth = swapAxes(plan.orientation) ? plan.nativeHeight : plan.nativeWidth;
            const std::uint64_t orientedHeight = swapAxes(plan.orientation) ? plan.nativeWidth : plan.nativeHeight;
            CGContextSaveGState(context);
            CGContextScaleCTM(context, static_cast<CGFloat>(width) / static_cast<CGFloat>(orientedWidth),
                              static_cast<CGFloat>(height) / static_cast<CGFloat>(orientedHeight));
            CGContextConcatCTM(context, orientationTransform(plan.orientation, plan.nativeWidth, plan.nativeHeight));
            CGContextDrawImage(context,
                               CGRectMake(0, 0, static_cast<CGFloat>(plan.nativeWidth), static_cast<CGFloat>(plan.nativeHeight)),
                               image);
            CGContextRestoreGState(context);
        } else {
            CGContextDrawImage(context, CGRectMake(0, 0, static_cast<CGFloat>(width), static_cast<CGFloat>(height)), image);
        }
        CGContextRelease(context);

        id<similarityBridgeResources> resources = resources_;
        NSUUID* leaseId = guard.leaseId();
        guard.handOver();
        pixelBuffer buffer;
        buffer.storage = std::shared_ptr<const void>(bytes, [resources, leaseId](const void* pointer) {
            std::free(const_cast<void*>(pointer));
            [resources releaseLease:leaseId];
        });
        buffer.data = static_cast<const std::uint8_t*>(bytes);
        buffer.width = static_cast<int>(width);
        buffer.height = static_cast<int>(height);
        buffer.rowBytes = static_cast<int>(rowBytes);
        buffer.format = pixelFormat::rgbx8;
        return buffer;
    }

    pixelBuffer decodeAsset(const sourceFile& file, sourceKind kind, int maxLongEdge, int fd, int& correctedWidth,
                            int& correctedHeight, const std::shared_ptr<fileWindow>& window) {
        struct stat handleInfo {};
        int error = 0;
        const auto queried = fstatRetry(fd, handleInfo, cancelled_, error);
        if (queried == queryResult::failed) { throw fileReadFailure{error}; }
        if (queried == queryResult::cancelled) { throw sourceError("已取消"); }
        const std::uint64_t fileSize = static_cast<std::uint64_t>(handleInfo.st_size);
        const fileStamp& stamp = manifest_.stampsByPath.at(file.path);

        decodePlan plan;
        std::optional<leaseGuard> guard;
        sourceHandle handle;
        std::string message;

        if (kind == sourceKind::rawDecode) {
            bool bigEndian = false;
            std::string containerKind;
            std::uint8_t header[16] = {0};
            if (!readContainerHeader(fd, fileSize, bigEndian, containerKind, header, message)) {
                throw sourceError(message);
            }
        }

        containerPreview preview;
        if (kind == sourceKind::rawPreview) {
            preview = readContainerPreview(fd, fileSize);
            if (!preview.found) {
                throw sourceError(preview.message);
            }
            if (preview.offset > fileSize || preview.length == 0 || preview.length > fileSize - preview.offset) {
                throw sourceError("内嵌预览区间越界");
            }
            const jpegScan scan = scanJpegRange(fd, preview.offset, preview.length);
            if (!scan.valid) {
                throw sourceError(scan.message);
            }
            plan.nativeWidth = scan.width;
            plan.nativeHeight = scan.height;
            plan.bytesPerPixel = 4;
            plan.inputBytes = preview.length;
            plan.orientation = 1;
            finalizePlan(plan, maxLongEdge);
        } else {
            plan.inputBytes = fileSize;
        }

        const similarityBridgeResource resource = kind == sourceKind::rawDecode ? rawFullDecode : imageDecode;
        const char* pathName = kind == sourceKind::rawDecode ? "fullDecode" : (kind == sourceKind::rawPreview ? "container" : "thumbnail");

        auto reserveDecode = [&] {
            NSString* decodeKey = toNSString(decodeKeyFor(file, stamp, kind, plan.targetWidth, plan.targetHeight, pathName));
            guard.emplace(resources_, acquireLease(resource, decodeKey, plan.reserveBytes));
            plan.grantedBytes = plan.reserveBytes;
        };
        if (kind == sourceKind::rawPreview) {
            reserveDecode();
        }

        window->fd = fd;
        window->cancelled = &cancelled_;
        window->base = kind == sourceKind::rawPreview ? preview.offset : 0;
        window->length = kind == sourceKind::rawPreview ? preview.length : fileSize;
        if (!handle.open(window)) {
            throw sourceError("无法建立图像来源");
        }
        if (kind == sourceKind::rawPreview && !isJpegType(handle.source())) {
            throw sourceError("内嵌预览不是 JPEG 图像");
        }

        const std::size_t count = CGImageSourceGetCount(handle.source());
        const std::size_t primary = CGImageSourceGetPrimaryImageIndex(handle.source());
        if (count == 0 || primary >= count) {
            throw sourceError("图像来源没有可用主图");
        }

        sourceProperties properties;
        if (!readProperties(handle.source(), primary, properties, message)) {
            throw sourceError(message);
        }
        if (kind == sourceKind::rawPreview) {
            if (properties.width != plan.nativeWidth || properties.height != plan.nativeHeight) {
                throw sourceError("内嵌预览尺寸与帧头不一致");
            }
            if (properties.hasOrientation) {
                plan.orientation = properties.orientation;
            } else if (preview.orientation != 0) {
                plan.orientation = preview.orientation;
            } else {
                throw sourceError("内嵌预览方向无法确认");
            }
        } else {
            plan.nativeWidth = properties.width;
            plan.nativeHeight = properties.height;
            plan.bytesPerPixel = properties.depth > 8 ? 8 : 4;
            plan.orientation = properties.hasOrientation ? properties.orientation : 1;
        }
        finalizePlan(plan, maxLongEdge);

        if (!guard) {
            reserveDecode();
        }
        if (plan.reserveBytes > plan.grantedBytes) {
            const std::string overMessage = "来源尺寸超出已授予的解码额度";
            report(kResourceFailure, overMessage, std::string());
            throw fatalFailure(kResourceFailure, overMessage, std::string(), true);
        }

        if (isCancelled()) {
            throw sourceError("已取消");
        }

        pixelBuffer buffer;
        if (kind == sourceKind::rawDecode) {
            NSDictionary* options = @{(__bridge NSString*)kCGImageSourceShouldCacheImmediately : @YES};
            ownedImage image(CGImageSourceCreateImageAtIndex(handle.source(), primary, (__bridge CFDictionaryRef)options), CGImageRelease);
            if (!image) {
                throw sourceError("RAW 解码失败");
            }
            if (CGImageGetWidth(image.get()) != plan.nativeWidth || CGImageGetHeight(image.get()) != plan.nativeHeight) {
                throw sourceError("RAW 解码尺寸与属性不一致");
            }
            if (properties.depth > 8 && CGImageGetBitsPerComponent(image.get()) <= 8) {
                throw sourceError("RAW 解码结果不是原始位深");
            }
            buffer = renderImage(image.get(), plan, true, *guard);
        } else {
            NSDictionary* options = @{
                (__bridge NSString*)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
                (__bridge NSString*)kCGImageSourceThumbnailMaxPixelSize : @(std::max(plan.targetWidth, plan.targetHeight)),
                (__bridge NSString*)kCGImageSourceCreateThumbnailWithTransform : @YES,
                (__bridge NSString*)kCGImageSourceShouldCacheImmediately : @YES,
            };
            ownedImage image(CGImageSourceCreateThumbnailAtIndex(handle.source(), primary, (__bridge CFDictionaryRef)options), CGImageRelease);
            bool usable = false;
            if (image) {
                const std::uint64_t imageWidth = CGImageGetWidth(image.get());
                const std::uint64_t imageHeight = CGImageGetHeight(image.get());
                const std::uint64_t longEdge = std::max(imageWidth, imageHeight);
                const std::uint64_t targetLong = static_cast<std::uint64_t>(std::max(plan.targetWidth, plan.targetHeight));
                const std::uint64_t cross = imageWidth * static_cast<std::uint64_t>(plan.targetHeight);
                const std::uint64_t expected = imageHeight * static_cast<std::uint64_t>(plan.targetWidth);
                const std::uint64_t tolerance = 2 * std::max<std::uint64_t>(imageWidth, imageHeight);
                usable = longEdge + 1 >= targetLong && longEdge <= targetLong + 1 &&
                         (cross > expected ? cross - expected : expected - cross) <= tolerance;
            }
            if (!usable) {
                image.reset();
                NSDictionary* fullOptions = @{(__bridge NSString*)kCGImageSourceShouldCacheImmediately : @YES};
                image.reset(CGImageSourceCreateImageAtIndex(handle.source(), primary, (__bridge CFDictionaryRef)fullOptions));
                if (!image) {
                    throw sourceError("图像解码失败");
                }
                if (CGImageGetWidth(image.get()) != plan.nativeWidth || CGImageGetHeight(image.get()) != plan.nativeHeight) {
                    throw sourceError("解码尺寸与属性不一致");
                }
            }
            buffer = renderImage(image.get(), plan, !usable, *guard);
        }

        handle.release();
        correctedWidth = static_cast<int>(plan.correctedWidth);
        correctedHeight = static_cast<int>(plan.correctedHeight);
        return buffer;
    }

    sourceManifest manifest_;
    NSUUID* requestId_;
    id<similarityBridgeResources> resources_;
    std::function<bool()> cancelled_;
    failureSink reportFailure_;
    std::atomic<bool> stopped_{false};
};

}  // namespace

std::shared_ptr<platformImageSource> makePlatformSource(sourceManifest manifest, NSUUID* requestId,
                                                        id<similarityBridgeResources> resources, std::function<bool()> cancelled,
                                                        failureSink reportFailure) {
    return std::make_shared<platformSource>(std::move(manifest), requestId, resources, std::move(cancelled), std::move(reportFailure));
}

}  // namespace pickpick::bridge
