// version: 1.4
// author: wilbur
// decription: 分析请求与结果、当前算法和检索配置指纹、RAW 显影及进度查询

#include "c_api.h"

#include "cuda_neighbor_matcher.h"
#include "decode_permit.h"
#include "environmentUtf8.h"
#include "raw_develop.h"
#include "utf8Prefix.h"
#include "win_image_source.h"

#include "similarityCore/analysisConfig.h"
#include "similarityCore/similarityAnalyzer.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <tuple>
#include <memory>
#include <mutex>
#include <new>
#include <optional>
#include <stdexcept>
#include <string>
#include <system_error>
#include <thread>
#include <utility>
#include <vector>

struct pickpick_analyze_handle {
    mutable std::mutex mutex;
    std::thread worker;
    pickpick::similarity::cancelToken cancel;
    bool finished = false;
    int code = 6;
    int hasInputChanges = 0;
    std::string message;
    pickpick_progress progress{};
    std::uint64_t batches = 0;
    std::uint64_t candidates = 0;
    std::optional<pickpick::similarity::analysisResult> result;
};

namespace {

constexpr std::uint32_t kMagic = 0x3150504Bu;
constexpr std::uint32_t kVersion = 1;

class reader {
public:
    reader(const std::uint8_t* data, std::size_t size) : data_(data), size_(size) {}

    std::uint32_t u32() { return read<std::uint32_t>(); }
    std::uint64_t u64() { return read<std::uint64_t>(); }
    std::int32_t i32() { return static_cast<std::int32_t>(read<std::uint32_t>()); }

    std::string text() {
        const std::uint32_t length = u32();
        if (static_cast<std::size_t>(length) > size_ - cursor_) {
            throw std::invalid_argument("照片清单被截断");
        }
        std::string value(reinterpret_cast<const char*>(data_ + cursor_), length);
        cursor_ += length;
        return value;
    }

private:
    template <typename T>
    T read() {
        if (size_ - cursor_ < sizeof(T)) {
            throw std::invalid_argument("照片清单被截断");
        }
        T value = 0;
        std::memcpy(&value, data_ + cursor_, sizeof(T));
        cursor_ += sizeof(T);
        return value;
    }

    const std::uint8_t* data_;
    std::size_t size_;
    std::size_t cursor_ = 0;
};

pickpick::similarity::timeSource timeSourceFrom(std::uint32_t value) {
    switch (value) {
        case 0:
            return pickpick::similarity::timeSource::rawCapture;
        case 1:
            return pickpick::similarity::timeSource::jpegCapture;
        case 2:
            return pickpick::similarity::timeSource::otherMetadata;
        case 3:
            return pickpick::similarity::timeSource::fileModified;
        case 4:
            return pickpick::similarity::timeSource::missing;
        default:
            throw std::invalid_argument("拍摄时间来源不合法");
    }
}

std::vector<pickpick::similarity::photoAsset> parsePhotos(const std::uint8_t* bytes, std::size_t size, const char* libraryId) {
    if (libraryId == nullptr || libraryId[0] == '\0') {
        throw std::invalid_argument("图库 ID 为空");
    }
    if (bytes == nullptr || size < 12) {
        throw std::invalid_argument("照片清单为空");
    }
    reader input(bytes, size);
    if (input.u32() != kMagic || input.u32() != kVersion) {
        throw std::invalid_argument("照片清单版本不合法");
    }
    const std::uint32_t photoCount = input.u32();
    if (photoCount == 0) {
        throw std::invalid_argument("照片清单为空");
    }
    std::vector<pickpick::similarity::photoAsset> photos;
    constexpr std::uint64_t budget = 1536ull << 20;
    const auto perPhoto = 8192ull + 2ull * std::strlen(libraryId);
    if (photoCount > size / 48 || photoCount > budget / perPhoto) {
        throw std::bad_alloc();
    }
    photos.reserve(photoCount);
    std::uint64_t inputBytes = size * 2 + photoCount * perPhoto;
    for (std::uint32_t index = 0; index < photoCount; ++index) {
        pickpick::similarity::photoAsset photo;
        photo.id = input.text();
        photo.libraryId = libraryId;
        if (photo.id.empty()) {
            throw std::invalid_argument("照片 ID 为空");
        }
        photo.captured.year = input.i32();
        photo.captured.month = input.i32();
        photo.captured.day = input.i32();
        photo.captured.hour = input.i32();
        photo.captured.minute = input.i32();
        photo.captured.second = input.i32();
        photo.captured.nanosecond = input.i32();
        photo.captured.hasUtcOffset = input.i32() != 0;
        photo.captured.utcOffsetMinutes = input.i32();
        photo.captured.source = timeSourceFrom(input.u32());
        const std::uint32_t fileCount = input.u32();
        if (fileCount == 0) {
            throw std::invalid_argument("照片没有源文件");
        }
        inputBytes += static_cast<std::uint64_t>(fileCount) * (sizeof(pickpick::similarity::sourceFile) * 2 + 256);
        if (inputBytes > budget) { throw std::bad_alloc(); }
        for (std::uint32_t fileIndex = 0; fileIndex < fileCount; ++fileIndex) {
            pickpick::similarity::sourceFile file;
            file.path = input.text();
            if (file.path.empty()) {
                throw std::invalid_argument("源文件路径为空");
            }
            file.raw = input.u32() != 0;
            file.byteSize = input.u64();
            file.contentVersion = input.u64();
            file.pixelWidth = input.i32();
            file.pixelHeight = input.i32();
            file.exifOrientation = input.i32();
            photo.files.push_back(std::move(file));
        }
        photos.push_back(std::move(photo));
    }
    return photos;
}

void finish(pickpick_analyze_handle* handle, int code, std::string message, std::optional<pickpick::similarity::analysisResult> result, int inputChanges = 0) {
    std::lock_guard<std::mutex> guard(handle->mutex);
    handle->code = code;
    handle->message = std::move(message);
    handle->hasInputChanges = inputChanges;
    handle->result = std::move(result);
    handle->finished = true;
}

bool listedByteSize(const std::string& path, unsigned long long& size) {
    if (path.empty()) {
        return false;
    }
    const int wideCount = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.data(), static_cast<int>(path.size()), nullptr, 0);
    if (wideCount <= 0) {
        return false;
    }
    std::wstring wide(static_cast<std::size_t>(wideCount), L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.data(), static_cast<int>(path.size()), wide.data(), wideCount);
    const HANDLE file = CreateFileW(wide.c_str(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return false;
    }
    LARGE_INTEGER length;
    const BOOL read = GetFileSizeEx(file, &length);
    CloseHandle(file);
    if (read == FALSE || length.QuadPart < 0) {
        return false;
    }
    size = static_cast<unsigned long long>(length.QuadPart);
    return true;
}

std::string listedInputDrift(const std::vector<pickpick::similarity::photoAsset>& photos) {
    for (const pickpick::similarity::photoAsset& photo : photos) {
        for (const pickpick::similarity::sourceFile& file : photo.files) {
            if (file.byteSize == 0) {
                continue;
            }
            unsigned long long size = 0;
            if (!listedByteSize(file.path, size) || size != file.byteSize) {
                return std::string("输入已变化：") + file.path + " 文件版本属性已变化";
            }
        }
    }
    return {};
}

// Bound the retained results, scratch space and phase-local copies before analyze.
// GPU allocations and full-size source decodes have independent limits.
std::uint64_t analysisPeak(const pickpick::similarity::analysisRequest& request, std::size_t listBytes) {
    using namespace pickpick::similarity;
    constexpr std::uint64_t mib = 1ull << 20;
    const auto& config = request.config;
    const std::uint64_t budget = config.execution.memoryBudgetBytes;
    std::map<std::tuple<int, int, int>, std::uint64_t> days;
    std::uint64_t longestId = 0;
    for (const auto& photo : request.photos) {
        const auto& stamp = photo.captured;
        if (stamp.hasDate()) {
            ++days[{stamp.year, stamp.month, stamp.day}];
        }
        longestId = std::max(longestId, static_cast<std::uint64_t>(photo.id.size()));
    }
    // Copies of the serialized list, parsed input, daily batches and output summaries.
    std::uint64_t retained = 4 * listBytes + request.photos.size() * (8192 + request.photos.front().libraryId.size() * 2);
    for (const auto& photo : request.photos) {
        retained += photo.files.size() * (sizeof(sourceFile) * 2 + 256);
    }
    const std::uint64_t perPair = sizeof(pairRecord) + 2 * (longestId + 32) + evidenceFingerprint(config).size() + 352;
    const std::uint64_t feature = static_cast<std::uint64_t>(config.feature.maxKeypoints) * (128 * sizeof(float) + 32)
        + static_cast<std::uint64_t>(config.preprocess.registerLongEdge) * config.preprocess.registerLongEdge + 96 * 1024;
    std::uint64_t peak = retained;
    for (const auto& [date, count] : days) {
        // All subsequent products fit u64 even with adversarial counts and ID lengths.
        if (count > 65535 || retained > budget) {
            return budget + 1;
        }
        const auto pairs = count * (count - 1) / 2;
        const auto records = pairs * (perPair + 32);
        // Candidate retrieval may switch to full comparison, so keep the full pair bound.
        const auto features = count * feature;
        const auto activeFeatures = std::min(count, static_cast<std::uint64_t>(config.retrieval.featureWindow)) * feature;
        const auto tile = std::min<std::uint64_t>(count, config.execution.tilePhotos);
        const auto workers = std::min<std::uint64_t>(count, config.execution.featureThreads);
        const auto comparisons = std::min<std::uint64_t>(pairs, config.execution.pairThreads);
        const auto featureStage = retained + records + features + activeFeatures + tile * tile * 16 + workers * (32 * mib + 24 * mib)
            + comparisons * 12 * mib + count * (64 * 128 * sizeof(float) + 128);
        const auto clusterStage = retained + records + count * count * (sizeof(double) + sizeof(char)) + count * 64;
        const auto assembleStage = retained + 2 * records;
        peak = std::max({peak, featureStage, clusterStage, assembleStage});
        retained += records;
    }
    const auto conversion = retained + request.photos.size() * 4096;
    peak = std::max(peak, conversion);
    return peak + peak / 8 + 32 * mib;
}

void runAnalysis(pickpick_analyze_handle* handle, std::vector<std::uint8_t> list, std::string libraryId) {
    try {
        pickpick::similarity::analysisRequest request;
        request.config = pickpick::win::coreDefaultConfig();
        request.photos = parsePhotos(list.data(), list.size(), libraryId.c_str());
        const auto estimate = analysisPeak(request, list.size());
        const auto budget = request.config.execution.memoryBudgetBytes;
        if (estimate > budget) {
            finish(handle, 4, "分析预计峰值 " + std::to_string((estimate + (1 << 20) - 1) >> 20) +
                " MiB，超过 1536 MiB 预算，请减少单日照片数量后重试", std::nullopt);
            return;
        }
        auto source = std::make_shared<pickpick::win::winImageSource>();
        request.source = source;
        request.matcher = pickpick::bridge::selectCudaNeighborMatcherFromEnvironment();
        request.cancel = &handle->cancel;
        request.progress = [handle](const pickpick::similarity::analysisProgress& state) {
            std::lock_guard<std::mutex> guard(handle->mutex);
            handle->batches = state.daysTotal;
            handle->candidates = state.comparedPairsTotal;
            handle->progress.days = state.daysDone;
            handle->progress.photos = state.photosDone;
            handle->progress.pairs = state.pairsTotal;
            handle->progress.compared_pairs = state.comparedPairsDone;
            handle->progress.skipped_pairs = state.skippedPairs;
            handle->progress.sequence += 1;
        };
        const std::string drift = listedInputDrift(request.photos);
        if (!drift.empty()) {
            finish(handle, 3, drift, std::nullopt, 1);
            return;
        }
        pickpick::similarity::analysisResult result = pickpick::similarity::analyze(request);
        const std::string configError = source->configError();
        if (!configError.empty()) {
            finish(handle, 2, configError, std::nullopt);
            return;
        }
        std::size_t failed = 0;
        for (const pickpick::similarity::dayResult& day : result.days) {
            failed += day.failures.size();
        }
        if (failed > 0) {
            finish(handle, 5, "相似度计算失败", std::move(result));
        } else {
            finish(handle, 0, "", std::move(result));
        }
    } catch (const std::invalid_argument& error) {
        finish(handle, 2, error.what(), std::nullopt);
    } catch (const std::bad_alloc&) {
        finish(handle, 4, "内存不足", std::nullopt);
    } catch (const pickpick::similarity::analysisCancelled&) {
        finish(handle, 1, "分析已取消", std::nullopt);
    } catch (const std::exception& error) {
        finish(handle, 5, error.what(), std::nullopt);
    } catch (...) {
        finish(handle, 6, "未知异常", std::nullopt);
    }
}

int copyText(const std::string& value, char* buffer, std::size_t capacity) {
    if (buffer == nullptr || capacity == 0) {
        return 2;
    }
    if (value.size() < capacity) {
        std::memcpy(buffer, value.data(), value.size());
        buffer[value.size()] = '\0';
        return 0;
    }
    const std::size_t bytes = pickpick::win::utf8PrefixLength(value, capacity - 1);
    std::memcpy(buffer, value.data(), bytes);
    buffer[bytes] = '\0';
    return 2;
}

const pickpick::similarity::analysisResult* readyResult(const pickpick_analyze_handle* handle) {
    if (handle == nullptr || !handle->finished || !handle->result) {
        return nullptr;
    }
    return &*handle->result;
}

bool isAsciiSpace(unsigned char character) {
    return character == ' ' || character == '\t' || character == '\n' || character == '\r' || character == '\f' ||
           character == '\v';
}

std::string matcherConfigReason(const std::string& requested) {
    const std::string prefix = "不支持的 PICKPICK_MATCHER 值 ";
    const std::string suffix = "，使用 CPU";
    constexpr std::size_t reasonLimit = sizeof(pickpick_matcher_probe_result::failure_reason) - 1;
    if (prefix.size() + requested.size() + suffix.size() <= reasonLimit) {
        return prefix + requested + suffix;
    }
    const std::string ellipsis = "…";
    const std::size_t fixed = prefix.size() + suffix.size() + ellipsis.size();
    const std::size_t budget = fixed < reasonLimit ? reasonLimit - fixed : 0;
    return prefix + pickpick::win::utf8Prefix(requested, budget) + ellipsis + suffix;
}

std::string requestedMatcher() {
    std::string value = pickpick::win::environmentUtf8(L"PICKPICK_MATCHER");
    std::size_t begin = 0;
    while (begin < value.size() && isAsciiSpace(static_cast<unsigned char>(value[begin]))) {
        ++begin;
    }
    std::size_t end = value.size();
    while (end > begin && isAsciiSpace(static_cast<unsigned char>(value[end - 1]))) {
        --end;
    }
    value = value.substr(begin, end - begin);
    for (char& character : value) {
        if (character >= 'A' && character <= 'Z') {
            character = static_cast<char>(character - 'A' + 'a');
        }
    }
    if (value.empty()) {
        return "auto";
    }
    return value;
}

}  // namespace

extern "C" int pickpick_cuda_device_usable_fallback(pickpick_cuda_probe_pod* out) {
    if (out != nullptr) {
        *out = {};
        std::snprintf(out->failure_reason, sizeof(out->failure_reason), "%s", "未链接 NVIDIA 驱动");
    }
    return 0;
}

extern "C" void* pickpick_cuda_create_matcher_fallback(char* failure, int failure_capacity) {
    if (failure != nullptr && failure_capacity > 0) {
        std::snprintf(failure, static_cast<std::size_t>(failure_capacity), "%s", "未链接 NVIDIA 驱动");
    }
    return nullptr;
}

extern "C" void pickpick_cuda_destroy_matcher_fallback(void*) {}

#pragma comment(linker, "/alternatename:pickpick_cuda_device_usable=pickpick_cuda_device_usable_fallback")
#pragma comment(linker, "/alternatename:pickpick_cuda_create_matcher=pickpick_cuda_create_matcher_fallback")
#pragma comment(linker, "/alternatename:pickpick_cuda_destroy_matcher=pickpick_cuda_destroy_matcher_fallback")

namespace pickpick::bridge {

similarity::neighborMatcherSelection selectCudaNeighborMatcherFromEnvironment() {
    similarity::neighborMatcherSelection selection;
    const std::string requested = requestedMatcher();
    selection.requestedBackend = requested;
    if (requested == "cpu") {
        return selection;
    }
    if (requested != "auto" && requested != "cuda") {
        selection.fallbackReason = matcherConfigReason(requested);
        selection.requestedBackend = "cpu";
        return selection;
    }
    pickpick_cuda_probe_pod pod{};
    if (pickpick_cuda_device_usable(&pod) == 0) {
        selection.fallbackReason = pod.failure_reason[0] != '\0' ? pod.failure_reason : "CUDA 近邻搜索后端不可用";
        return selection;
    }
    char failure[512] = {};
    void* raw = pickpick_cuda_create_matcher(failure, static_cast<int>(sizeof(failure)));
    if (raw == nullptr) {
        selection.fallbackReason = failure[0] != '\0' ? failure : "CUDA 近邻搜索后端不可用";
        return selection;
    }
    selection.matcher = std::shared_ptr<similarity::neighborMatcher>(static_cast<similarity::neighborMatcher*>(raw), [](similarity::neighborMatcher* pointer) {
        pickpick_cuda_destroy_matcher(pointer);
    });
    return selection;
}

}  // namespace pickpick::bridge

extern "C" {

pickpick_matcher_probe_result pickpick_matcher_probe(void) {
    pickpick_matcher_probe_result result{};
    const std::string requested = requestedMatcher();
    if (requested == "cpu") {
        std::snprintf(result.failure_reason, sizeof(result.failure_reason), "%s", "PICKPICK_MATCHER=cpu");
        return result;
    }
    if (requested != "auto" && requested != "cuda") {
        const std::string reason = matcherConfigReason(requested);
        std::snprintf(result.failure_reason, sizeof(result.failure_reason), "%s", reason.c_str());
        return result;
    }
    pickpick_cuda_probe_pod pod{};
    if (pickpick_cuda_device_usable(&pod) == 0) {
        std::snprintf(result.failure_reason, sizeof(result.failure_reason), "%s",
                      pod.failure_reason[0] != '\0' ? pod.failure_reason : "未链接 NVIDIA 驱动");
        return result;
    }
    result.cuda_selected = 1;
    std::snprintf(result.device_name, sizeof(result.device_name), "%s", pod.device_name);
    result.compute_major = pod.compute_major;
    result.compute_minor = pod.compute_minor;
    return result;
}

pickpick_analyze_handle* pickpick_analyze_start(const std::uint8_t* photo_list, std::size_t photo_list_bytes, const char* library_id) {
    std::unique_ptr<pickpick_analyze_handle> handle(new (std::nothrow) pickpick_analyze_handle());
    if (!handle) {
        return nullptr;
    }
    try {
        std::vector<std::uint8_t> list;
        if (photo_list_bytes > (1536ull << 20) / 4) {
            finish(handle.get(), 4, "分析清单副本超过 1536 MiB 预算", std::nullopt);
            return handle.release();
        }
        if (photo_list != nullptr && photo_list_bytes > 0) {
            list.assign(photo_list, photo_list + photo_list_bytes);
        }
        std::string library = library_id == nullptr ? std::string() : library_id;
        handle->worker = std::thread(runAnalysis, handle.get(), std::move(list), std::move(library));
    } catch (const std::bad_alloc&) {
        return nullptr;
    } catch (const std::system_error&) {
        return nullptr;
    } catch (...) {
        if (handle->worker.joinable()) {
            handle->cancel.cancel();
            handle->worker.join();
        }
        return nullptr;
    }
    return handle.release();
}

void pickpick_analyze_cancel(pickpick_analyze_handle* handle) {
    if (handle == nullptr) {
        return;
    }
    handle->cancel.cancel();
}

int pickpick_analyze_poll(pickpick_analyze_handle* handle, pickpick_progress* out) {
    return pickpickAnalysisProgress(handle, out, nullptr, nullptr);
}

int pickpickAnalysisProgress(pickpick_analyze_handle* handle, pickpick_progress* out, std::uint64_t* batches, std::uint64_t* candidates) {
    if (batches) *batches = 0;
    if (candidates) *candidates = 0;
    if (handle == nullptr) {
        if (out != nullptr) {
            *out = {};
        }
        return 6;
    }
    std::lock_guard<std::mutex> guard(handle->mutex);
    if (batches) *batches = handle->batches;
    if (candidates) *candidates = handle->candidates;
    if (out != nullptr) {
        *out = handle->progress;
    }
    return handle->finished ? handle->code : 0;
}

int pickpick_analyze_wait(pickpick_analyze_handle* handle, pickpick_analyze_result* out) {
    if (handle == nullptr) {
        if (out != nullptr) {
            *out = {};
            out->code = 6;
            std::snprintf(out->message, sizeof(out->message), "%s", "请求内容已释放");
        }
        return 6;
    }
    if (handle->worker.joinable()) {
        handle->worker.join();
    }
    std::lock_guard<std::mutex> guard(handle->mutex);
    if (out == nullptr) {
        return handle->code;
    }
    *out = {};
    out->code = handle->code;
    out->has_input_changes = handle->hasInputChanges;
    if (handle->code == 3 && handle->hasInputChanges == 0) {
        out->code = 6;
        handle->code = 6;
    }
    std::snprintf(out->message, sizeof(out->message), "%s", handle->message.c_str());
    return out->code;
}

void pickpick_analyze_release(pickpick_analyze_handle* handle) {
    if (handle == nullptr) {
        return;
    }
    handle->cancel.cancel();
    if (handle->worker.joinable()) {
        handle->worker.join();
    }
    delete handle;
}

int pickpick_result_day_count(const pickpick_analyze_handle* handle) {
    const auto* result = readyResult(handle);
    return result == nullptr ? 0 : static_cast<int>(result->days.size());
}

int pickpick_result_copy_day_key(const pickpick_analyze_handle* handle, int day, char* buffer, std::size_t capacity) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    return copyText(result->days[static_cast<std::size_t>(day)].dayKey, buffer, capacity);
}

int pickpick_result_similar_count(const pickpick_analyze_handle* handle, int day) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 0;
    }
    return static_cast<int>(result->days[static_cast<std::size_t>(day)].similarGroups.size());
}

int pickpick_result_copy_similar_id(const pickpick_analyze_handle* handle, int day, int group, char* buffer, std::size_t capacity) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    const auto& groups = result->days[static_cast<std::size_t>(day)].similarGroups;
    if (group < 0 || static_cast<std::size_t>(group) >= groups.size()) {
        return 6;
    }
    return copyText(groups[static_cast<std::size_t>(group)].groupId, buffer, capacity);
}

int pickpick_result_similar_member_count(const pickpick_analyze_handle* handle, int day, int group) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 0;
    }
    const auto& groups = result->days[static_cast<std::size_t>(day)].similarGroups;
    if (group < 0 || static_cast<std::size_t>(group) >= groups.size()) {
        return 0;
    }
    return static_cast<int>(groups[static_cast<std::size_t>(group)].members.size());
}

int pickpick_result_copy_similar_member(const pickpick_analyze_handle* handle, int day, int group, int member, char* buffer,
                                        std::size_t capacity) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    const auto& groups = result->days[static_cast<std::size_t>(day)].similarGroups;
    if (group < 0 || static_cast<std::size_t>(group) >= groups.size()) {
        return 6;
    }
    const auto& members = groups[static_cast<std::size_t>(group)].members;
    if (member < 0 || static_cast<std::size_t>(member) >= members.size()) {
        return 6;
    }
    return copyText(members[static_cast<std::size_t>(member)], buffer, capacity);
}

int pickpick_result_normal_count(const pickpick_analyze_handle* handle, int day) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 0;
    }
    return static_cast<int>(result->days[static_cast<std::size_t>(day)].normalMembers.size());
}

int pickpick_result_copy_normal_member(const pickpick_analyze_handle* handle, int day, int member, char* buffer, std::size_t capacity) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    const auto& members = result->days[static_cast<std::size_t>(day)].normalMembers;
    if (member < 0 || static_cast<std::size_t>(member) >= members.size()) {
        return 6;
    }
    return copyText(members[static_cast<std::size_t>(member)], buffer, capacity);
}

int pickpick_result_failure_count(const pickpick_analyze_handle* handle, int day) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 0;
    }
    return static_cast<int>(result->days[static_cast<std::size_t>(day)].failures.size());
}

int pickpick_result_copy_failure(const pickpick_analyze_handle* handle, int day, int index, char* photo_id, std::size_t photo_id_capacity,
                                 char* reason, std::size_t reason_capacity) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    const auto& failures = result->days[static_cast<std::size_t>(day)].failures;
    if (index < 0 || static_cast<std::size_t>(index) >= failures.size()) {
        return 6;
    }
    const int idCode = copyText(failures[static_cast<std::size_t>(index)].photoId, photo_id, photo_id_capacity);
    const int reasonCode = copyText(failures[static_cast<std::size_t>(index)].reason, reason, reason_capacity);
    return idCode != 0 ? idCode : reasonCode;
}

int pickpickAnalysisFingerprint(char* buffer, std::size_t capacity) {
    try {
        const auto config = pickpick::win::coreDefaultConfig();
        const auto matcher = pickpick::win::environmentUtf8(L"PICKPICK_MATCHER");
        const auto raw = pickpick::win::environmentUtf8(L"PICKPICK_RAW");
        const auto fingerprint = pickpick::similarity::configFingerprint(config) + ":" +
            pickpick::similarity::retrievalFingerprint(config) + ":" +
            (matcher.empty() ? "auto" : matcher) + ":" + (raw.empty() ? "auto" : raw);
        return copyText(fingerprint, buffer, capacity);
    } catch (...) {
        return 6;
    }
}

int pickpick_result_copy_fingerprint(const pickpick_analyze_handle* handle, int which, char* buffer, std::size_t capacity) {
    const auto* result = readyResult(handle);
    if (result == nullptr) {
        return 6;
    }
    const std::string* value = nullptr;
    switch (which) {
        case 0:
            value = &result->algorithmVersion;
            break;
        case 1:
            value = &result->featureFingerprint;
            break;
        case 2:
            value = &result->evidenceFingerprint;
            break;
        case 3:
            value = &result->configFingerprint;
            break;
        case 4:
            value = &result->retrievalFingerprint;
            break;
        default:
            return 6;
    }
    return copyText(*value, buffer, capacity);
}

int pickpick_analyze_finished(const pickpick_analyze_handle* handle) {
    if (handle == nullptr) {
        return 0;
    }
    std::lock_guard<std::mutex> guard(handle->mutex);
    return handle->finished ? 1 : 0;
}

int pickpick_result_time_fallback(const pickpick_analyze_handle* handle, int day) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return -1;
    }
    return static_cast<int>(result->days[static_cast<std::size_t>(day)].timeFallbackCount);
}

int pickpick_result_photo_count(const pickpick_analyze_handle* handle, int day) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return -1;
    }
    return static_cast<int>(result->days[static_cast<std::size_t>(day)].photos.size());
}

int pickpick_result_copy_photo_id(const pickpick_analyze_handle* handle, int day, int index, char* buffer, std::size_t capacity) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    const auto& photos = result->days[static_cast<std::size_t>(day)].photos;
    if (index < 0 || static_cast<std::size_t>(index) >= photos.size()) {
        return 6;
    }
    return copyText(photos[static_cast<std::size_t>(index)].photoId, buffer, capacity);
}

int pickpick_result_copy_photo(const pickpick_analyze_handle* handle, int day, int index, pickpick_photo_summary* out) {
    const auto* result = readyResult(handle);
    if (result == nullptr || out == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    const auto& photos = result->days[static_cast<std::size_t>(day)].photos;
    if (index < 0 || static_cast<std::size_t>(index) >= photos.size()) {
        return 6;
    }
    const auto& photo = photos[static_cast<std::size_t>(index)];
    *out = {};
    out->analyzed = photo.analyzed ? 1 : 0;
    out->used_source = photo.analyzed ? static_cast<int>(photo.usedSource) : -1;
    out->source_width = photo.sourceWidth;
    out->source_height = photo.sourceHeight;
    out->keypoints = photo.keypoints;
    out->weak_keypoints = photo.weakKeypoints;
    out->exposure_good = photo.quality.exposureGood;
    out->median_luma = photo.quality.medianLuma;
    out->active_cells = photo.quality.activeCells;
    out->sharpness = photo.quality.sharpness;
    return 0;
}

int pickpick_result_pair_counts(const pickpick_analyze_handle* handle, int day, std::uint64_t* total, std::uint64_t* compared,
                                std::uint64_t* skipped) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    const auto& retrieval = result->days[static_cast<std::size_t>(day)].retrieval;
    if (total != nullptr) {
        *total = retrieval.totalPairs;
    }
    if (compared != nullptr) {
        *compared = retrieval.comparedPairs;
    }
    if (skipped != nullptr) {
        *skipped = retrieval.skippedPairs;
    }
    return 0;
}

int pickpick_result_compute_failed_count(const pickpick_analyze_handle* handle, int day) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return -1;
    }
    int count = 0;
    for (const pickpick::similarity::pairRecord& pair : result->days[static_cast<std::size_t>(day)].pairs) {
        if (pair.decision.reason == pickpick::similarity::pairReason::computeFailed) {
            count += 1;
        }
    }
    return count;
}

int pickpick_result_copy_similar_pair(const pickpick_analyze_handle* handle, int day, int group, double* score, char* first,
                                      std::size_t firstCapacity, char* second, std::size_t secondCapacity) {
    const auto* result = readyResult(handle);
    if (result == nullptr || day < 0 || static_cast<std::size_t>(day) >= result->days.size()) {
        return 6;
    }
    const auto& groups = result->days[static_cast<std::size_t>(day)].similarGroups;
    if (group < 0 || static_cast<std::size_t>(group) >= groups.size()) {
        return 6;
    }
    const auto& item = groups[static_cast<std::size_t>(group)];
    if (score != nullptr) {
        *score = item.minPairScore;
    }
    const int firstCode = copyText(item.minPairFirst, first, firstCapacity);
    const int secondCode = copyText(item.minPairSecond, second, secondCapacity);
    return firstCode != 0 ? firstCode : secondCode;
}

int pickpick_raw_display_develop(const char* utf8Path, int maxLongEdge, std::uint8_t** outRgba, int* outWidth, int* outHeight,
                                 int* outSourceWidth, int* outSourceHeight, int* outPath, char* error, std::size_t errorCapacity) {
    if (outRgba != nullptr) {
        *outRgba = nullptr;
    }
    if (outWidth != nullptr) {
        *outWidth = 0;
    }
    if (outHeight != nullptr) {
        *outHeight = 0;
    }
    if (outSourceWidth != nullptr) {
        *outSourceWidth = 0;
    }
    if (outSourceHeight != nullptr) {
        *outSourceHeight = 0;
    }
    if (outPath != nullptr) {
        *outPath = -1;
    }
    copyText("", error, errorCapacity);
    if (utf8Path == nullptr || utf8Path[0] == '\0' || outRgba == nullptr || outWidth == nullptr || outHeight == nullptr) {
        copyText("显影参数不合法", error, errorCapacity);
        return 2;
    }
    try {
        // RAW 显示与 JPEG/RAW 分析共用同一进程级许可；在 RAW 互斥锁之前取得，覆盖显影与输出拷贝，失败自动归还。
        const pickpick::win::decodePermit permit(pickpick::win::decodeLimit);
        const pickpick::win::developedImage image = pickpick::win::developRawFile(utf8Path, maxLongEdge);
        if (image.rgba.empty() || image.width <= 0 || image.height <= 0) {
            copyText("无法显影此 RAW 原图", error, errorCapacity);
            return 1;
        }
        const std::size_t bytes = image.rgba.size();
        auto* copy = static_cast<std::uint8_t*>(std::malloc(bytes));
        if (copy == nullptr) {
            copyText("显影结果无法分配", error, errorCapacity);
            return 4;
        }
        std::memcpy(copy, image.rgba.data(), bytes);
        *outRgba = copy;
        *outWidth = image.width;
        *outHeight = image.height;
        if (outSourceWidth != nullptr) {
            *outSourceWidth = image.sourceWidth;
        }
        if (outSourceHeight != nullptr) {
            *outSourceHeight = image.sourceHeight;
        }
        if (outPath != nullptr) {
            *outPath = image.path == pickpick::win::rawDevelopPath::cuda ? 1 : 0;
        }
        return 0;
    } catch (const std::invalid_argument& failure) {
        copyText(failure.what(), error, errorCapacity);
        return 2;
    } catch (const pickpick::similarity::sourceError& failure) {
        copyText(failure.what(), error, errorCapacity);
        return 1;
    } catch (const std::bad_alloc&) {
        copyText("显影内存不足", error, errorCapacity);
        return 4;
    } catch (const std::exception& failure) {
        copyText(failure.what(), error, errorCapacity);
        return 1;
    } catch (...) {
        copyText("无法显影此 RAW 原图", error, errorCapacity);
        return 6;
    }
}

void pickpick_raw_display_free(std::uint8_t* rgba) { std::free(rgba); }

}
