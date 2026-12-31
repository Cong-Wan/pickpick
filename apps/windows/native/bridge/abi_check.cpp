// version: 1.2
// author: wilbur
// decription: C ABI 分组对照检查，覆盖进度接口、CUDA 非法视图与 UTF-8 诊断

#include "c_api.h"
#include "cuda_neighbor_matcher.h"
#include "win_image_source.h"

#include "similarityCore/similarityAnalyzer.h"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <limits>
#include <mutex>
#include <random>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {

int gFailures = 0;

void fail(const std::string& message) {
    static std::mutex mutex;
    std::lock_guard<std::mutex> lock(mutex);
    std::cerr << message << '\n';
    gFailures += 1;
}

std::string utf8Path(const std::filesystem::path& path) {
    const auto bytes = path.u8string();
    return std::string(bytes.begin(), bytes.end());
}

void writeBytes(const std::filesystem::path& path, const std::vector<std::uint8_t>& bytes) {
    const HANDLE output = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (output == INVALID_HANDLE_VALUE) {
        throw std::runtime_error("Cannot create fixture " + utf8Path(path));
    }
    DWORD written = 0;
    const bool ok = WriteFile(output, bytes.data(), static_cast<DWORD>(bytes.size()), &written, nullptr);
    CloseHandle(output);
    if (!ok || written != bytes.size()) {
        throw std::runtime_error("Cannot write fixture " + utf8Path(path));
    }
}

std::vector<std::uint8_t> pattern(int width, int height, int seed) {
    std::vector<std::uint8_t> rgb(static_cast<std::size_t>(width) * static_cast<std::size_t>(height) * 3);
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            const std::size_t index = (static_cast<std::size_t>(y) * static_cast<std::size_t>(width) + static_cast<std::size_t>(x)) * 3;
            const bool block = x > width / 5 && x < width / 3 + seed && y > height / 6 && y < height / 2;
            rgb[index] = block ? 220 : static_cast<std::uint8_t>((x * 3 + seed) & 255);
            rgb[index + 1] = block ? 30 : static_cast<std::uint8_t>((y * 5) & 255);
            rgb[index + 2] = block ? 40 : static_cast<std::uint8_t>(((x / 8) * 40 + y / 12) & 255);
        }
    }
    return rgb;
}

class byteWriter {
public:
    void u32(std::uint32_t value) { write(value); }
    void u64(std::uint64_t value) { write(value); }
    void i32(std::int32_t value) { write(static_cast<std::uint32_t>(value)); }
    void text(const std::string& value) {
        u32(static_cast<std::uint32_t>(value.size()));
        bytes_.insert(bytes_.end(), value.begin(), value.end());
    }
    const std::vector<std::uint8_t>& bytes() const { return bytes_; }

private:
    template <typename T>
    void write(T value) {
        const std::size_t offset = bytes_.size();
        bytes_.resize(offset + sizeof(T));
        std::memcpy(bytes_.data() + offset, &value, sizeof(T));
    }

    std::vector<std::uint8_t> bytes_;
};

struct checkFile {
    std::string path;
    bool raw = false;
};

struct checkPhoto {
    std::string id;
    std::vector<checkFile> files;
    int year = 2024;
    int month = 6;
    int day = 18;
};

std::vector<std::uint8_t> photoList(const std::vector<checkPhoto>& photos) {
    byteWriter writer;
    writer.u32(0x3150504Bu);
    writer.u32(1);
    writer.u32(static_cast<std::uint32_t>(photos.size()));
    for (const checkPhoto& photo : photos) {
        writer.text(photo.id);
        writer.i32(photo.year);
        writer.i32(photo.month);
        writer.i32(photo.day);
        writer.i32(12);
        writer.i32(0);
        writer.i32(0);
        writer.i32(0);
        writer.i32(0);
        writer.i32(0);
        writer.u32(1);
        writer.u32(static_cast<std::uint32_t>(photo.files.size()));
        for (const checkFile& file : photo.files) {
            writer.text(file.path);
            writer.u32(file.raw ? 1u : 0u);
            writer.u64(0);
            writer.u64(1);
            writer.i32(0);
            writer.i32(0);
            writer.i32(1);
        }
    }
    return writer.bytes();
}

std::vector<pickpick::similarity::photoAsset> assets(const std::vector<checkPhoto>& photos) {
    std::vector<pickpick::similarity::photoAsset> result;
    for (const checkPhoto& photo : photos) {
        pickpick::similarity::photoAsset asset;
        asset.id = photo.id;
        asset.libraryId = "abi-check";
        asset.captured.year = photo.year;
        asset.captured.month = photo.month;
        asset.captured.day = photo.day;
        asset.captured.hour = 12;
        asset.captured.source = pickpick::similarity::timeSource::jpegCapture;
        for (const checkFile& file : photo.files) {
            pickpick::similarity::sourceFile source;
            source.path = file.path;
            source.raw = file.raw;
            source.contentVersion = 1;
            source.exifOrientation = 1;
            asset.files.push_back(std::move(source));
        }
        result.push_back(std::move(asset));
    }
    return result;
}

std::string copied(int code, const char* buffer) {
    if (code != 0) {
        return {};
    }
    return buffer;
}

std::string directSummary(const pickpick::similarity::analysisResult& result) {
    std::string text = result.algorithmVersion + "\n" + result.featureFingerprint + "\n" + result.evidenceFingerprint + "\n" +
                       result.configFingerprint + "\n" + result.retrievalFingerprint + "\n";
    for (const pickpick::similarity::dayResult& day : result.days) {
        text += "day " + day.dayKey + "\n";
        for (const std::string& id : day.normalMembers) {
            text += "normal " + id + "\n";
        }
        for (const pickpick::similarity::similarGroup& group : day.similarGroups) {
            text += "similar " + group.groupId;
            for (const std::string& id : group.members) {
                text += " " + id;
            }
            text += "\n";
        }
        for (const pickpick::similarity::failedPhoto& failure : day.failures) {
            text += "fail " + failure.photoId + " " + failure.reason + "\n";
        }
    }
    return text;
}

std::string abiSummary(pickpick_analyze_handle* handle) {
    char buffer[4096];
    std::string text;
    for (int which = 0; which < 5; ++which) {
        const int code = pickpick_result_copy_fingerprint(handle, which, buffer, sizeof(buffer));
        if (code != 0) {
            fail("指纹缓冲不足");
            return {};
        }
        text += buffer;
        text += "\n";
    }
    const int days = pickpick_result_day_count(handle);
    for (int day = 0; day < days; ++day) {
        if (pickpick_result_copy_day_key(handle, day, buffer, sizeof(buffer)) != 0) {
            fail("日期键复制失败");
            return {};
        }
        text += "day ";
        text += buffer;
        text += "\n";
        const int normals = pickpick_result_normal_count(handle, day);
        for (int member = 0; member < normals; ++member) {
            if (pickpick_result_copy_normal_member(handle, day, member, buffer, sizeof(buffer)) != 0) {
                fail("正常组成员复制失败");
                return {};
            }
            text += "normal ";
            text += buffer;
            text += "\n";
        }
        const int groups = pickpick_result_similar_count(handle, day);
        for (int group = 0; group < groups; ++group) {
            if (pickpick_result_copy_similar_id(handle, day, group, buffer, sizeof(buffer)) != 0) {
                fail("相似组 ID 复制失败");
                return {};
            }
            text += "similar ";
            text += buffer;
            const int members = pickpick_result_similar_member_count(handle, day, group);
            for (int member = 0; member < members; ++member) {
                char memberBuffer[256];
                if (pickpick_result_copy_similar_member(handle, day, group, member, memberBuffer, sizeof(memberBuffer)) != 0) {
                    fail("相似组成员复制失败");
                    return {};
                }
                text += " ";
                text += memberBuffer;
            }
            text += "\n";
        }
        const int failures = pickpick_result_failure_count(handle, day);
        for (int index = 0; index < failures; ++index) {
            char reason[1024];
            if (pickpick_result_copy_failure(handle, day, index, buffer, sizeof(buffer), reason, sizeof(reason)) != 0) {
                fail("失败原因复制失败");
                return {};
            }
            text += "fail ";
            text += buffer;
            text += " ";
            text += reason;
            text += "\n";
        }
    }
    return text;
}

int runAbi(const std::vector<checkPhoto>& photos, pickpick_analyze_result& result, std::string& summary) {
    const std::vector<std::uint8_t> list = photoList(photos);
    pickpick_analyze_handle* handle = pickpick_analyze_start(list.data(), list.size(), "abi-check");
    const int code = pickpick_analyze_wait(handle, &result);
    if (code == 0 || code == 5) {
        summary = abiSummary(handle);
    }
    pickpick_analyze_release(handle);
    return code;
}

void expectSame(const std::vector<checkPhoto>& photos, const std::string& label) {
    pickpick::similarity::analysisRequest request;
    request.photos = assets(photos);
    request.config = pickpick::win::coreDefaultConfig();
    request.source = std::make_shared<pickpick::win::winImageSource>();
    const pickpick::similarity::analysisResult direct = pickpick::similarity::analyze(request);
    pickpick_analyze_result abi{};
    std::string summary;
    const int code = runAbi(photos, abi, summary);
    const std::string expected = directSummary(direct);
    const bool failed = expected.find("fail ") != std::string::npos;
    if (failed && code != 5) {
        fail(label + " 失败照片应返回错误码 5，实际 " + std::to_string(code));
    }
    if (!failed && code != 0) {
        fail(label + " 应返回错误码 0，实际 " + std::to_string(code) + " " + abi.message);
    }
    if (summary != expected) {
        fail(label + " 的 ABI 分组与直接 analyze 不一致");
    }
}

void checkCr2(const std::filesystem::path& path) {
    const std::vector<std::uint8_t> jpeg = pickpick::win::encodeRgbJpeg(pattern(40, 20, 4).data(), 40, 20, 90);
    std::vector<std::uint8_t> container(16 + 3 * 30, 0);
    container[0] = 'I';
    container[1] = 'I';
    container[2] = 42;
    container[4] = 16;
    container[8] = 'C';
    container[9] = 'R';
    container[10] = 2;
    const auto appendDirectory = [&](std::uint32_t directory, std::uint32_t next, const std::vector<std::uint8_t>& bytes) {
        std::uint8_t* entry = container.data() + directory;
        entry[0] = 2;
        for (int i = 0; i < 2; ++i) {
            auto* tag = entry + 2 + 12 * i;
            tag[0] = static_cast<std::uint8_t>(1 + i);
            tag[1] = 2;
            tag[2] = 4;
            tag[4] = 1;
            const auto value = static_cast<std::uint32_t>(i == 0 ? container.size() : bytes.size());
            std::memcpy(tag + 8, &value, sizeof(value));
        }
        std::memcpy(entry + 26, &next, sizeof(next));
        container.insert(container.end(), bytes.begin(), bytes.end());
    };
    // 较大预览缺少 EOI，RAW 目录刻意放入完整 JPEG，只有第一个候选可交付。
    container[12] = 76;
    appendDirectory(16, 46, jpeg);
    auto other = pickpick::win::encodeRgbJpeg(pattern(80, 40, 6).data(), 80, 40, 90);
    appendDirectory(76, 0, other);
    other.resize(other.size() - 2);
    appendDirectory(46, 76, other);
    writeBytes(path, container);

    pickpick::similarity::photoAsset asset;
    asset.id = "cr2";
    asset.libraryId = "abi-check";
    pickpick::similarity::sourceFile file;
    file.path = utf8Path(path);
    file.raw = true;
    asset.files.push_back(file);
    pickpick::win::winImageSource source;
    int width = 0;
    int height = 0;
    const pickpick::similarity::pixelBuffer pixels = source.fetch(asset, pickpick::similarity::sourceKind::rawPreview, 0, width, height);
    if (width != 40 || height != 20 || pixels.empty()) {
        fail("CR2 内嵌预览尺寸应为 40x20，实际 " + std::to_string(width) + "x" + std::to_string(height));
    }
}

void checkPreview(const std::filesystem::path& path) {
    const std::vector<std::uint8_t> jpeg = pickpick::win::encodeRgbJpeg(pattern(32, 24, 3).data(), 32, 24, 90);
    std::vector<std::uint8_t> container(8 + 2 + 24);
    container[0] = 'I';
    container[1] = 'I';
    container[2] = 0x55;
    container[4] = 8;
    container[8] = 2;
    container[10] = 0x2E;
    container[12] = 7;
    const std::uint32_t jpegLength = static_cast<std::uint32_t>(jpeg.size());
    std::memcpy(container.data() + 14, &jpegLength, 4);
    const std::uint32_t jpegOffset = static_cast<std::uint32_t>(container.size());
    std::memcpy(container.data() + 18, &jpegOffset, 4);
    container[22] = 0x12;
    container[23] = 0x01;
    container[24] = 3;
    container[26] = 1;
    container[30] = 6;
    container.insert(container.end(), jpeg.begin(), jpeg.end());
    writeBytes(path, container);

    pickpick::similarity::photoAsset asset;
    asset.id = "raw";
    asset.libraryId = "abi-check";
    pickpick::similarity::sourceFile file;
    file.path = utf8Path(path);
    file.raw = true;
    asset.files.push_back(file);
    pickpick::win::winImageSource source;
    if (!source.supports(asset, pickpick::similarity::sourceKind::rawPreview)) {
        fail("合成 RW2 未定位到内嵌预览");
        return;
    }
    int width = 0;
    int height = 0;
    const pickpick::similarity::pixelBuffer pixels = source.fetch(asset, pickpick::similarity::sourceKind::rawPreview, 0, width, height);
    if (width != 24 || height != 32) {
        fail("内嵌预览方向 6 校正后应为 24x32，实际 " + std::to_string(width) + "x" + std::to_string(height));
    }
    if (pixels.empty()) {
        fail("内嵌预览像素为空");
    }
}

constexpr int kColumns = 128;
constexpr int kKept = 8;
constexpr int kRanked = 9;

float squaredL2(const float* left, const float* right) {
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

std::vector<int> cpuTopIndices(const float* query, int queryRows, std::size_t queryStride, const float* train, int trainRows,
                               std::size_t trainStride) {
    std::vector<int> indices(static_cast<std::size_t>(queryRows) * kKept, -1);
    for (int row = 0; row < queryRows; ++row) {
        float bestDistance[kRanked];
        int bestIndex[kRanked];
        for (int slot = 0; slot < kRanked; ++slot) {
            bestDistance[slot] = std::numeric_limits<float>::infinity();
            bestIndex[slot] = -1;
        }
        const float* queryRow = query + static_cast<std::size_t>(row) * queryStride;
        for (int trainRow = 0; trainRow < trainRows; ++trainRow) {
            const float distance = squaredL2(queryRow, train + static_cast<std::size_t>(trainRow) * trainStride);
            if (!std::isfinite(distance)) {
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
        const int keep = std::min(kKept, trainRows);
        for (int slot = 0; slot < keep; ++slot) {
            indices[static_cast<std::size_t>(row) * kKept + static_cast<std::size_t>(slot)] = bestIndex[slot];
        }
    }
    return indices;
}

std::vector<float> makeDescriptors(int rows, std::size_t stride, int seed) {
    std::vector<float> data(static_cast<std::size_t>(rows) * stride, 0.0f);
    for (int row = 0; row < rows; ++row) {
        for (int column = 0; column < kColumns; ++column) {
            data[static_cast<std::size_t>(row) * stride + static_cast<std::size_t>(column)] =
                static_cast<float>((row * 17 + column * 3 + seed * 13) % 23);
        }
    }
    return data;
}

void expectIndices(const pickpick::similarity::neighborDirectionResult& direction, const std::vector<int>& cpu, int rows, int trainRows,
                   const std::string& label) {
    const int keep = std::min(kKept, trainRows);
    if (direction.rows != rows || direction.trainRows != trainRows || direction.candidateCount != keep) {
        fail(label + " 的候选元数据不一致");
        return;
    }
    for (int row = 0; row < rows; ++row) {
        for (int slot = 0; slot < kKept; ++slot) {
            const int actual =
                direction.candidates[static_cast<std::size_t>(row) * kKept + static_cast<std::size_t>(slot)].index;
            const int expected = slot < keep ? cpu[static_cast<std::size_t>(row) * kKept + static_cast<std::size_t>(slot)] : -1;
            if (actual != expected) {
                fail(label + " 行 " + std::to_string(row) + " 槽 " + std::to_string(slot) + " 下标 " + std::to_string(actual) +
                     "，CPU 为 " + std::to_string(expected));
                return;
            }
        }
    }
}

bool isValidUtf8(const std::string& text) {
    if (text.empty()) {
        return true;
    }
    return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), nullptr, 0) != 0;
}

void expectRejected(pickpick::similarity::neighborMatcher& matcher, const pickpick::similarity::descriptorView& first,
                    const pickpick::similarity::descriptorView& second, const std::string& label) {
    pickpick::similarity::neighborPairResult result;
    if (matcher.searchPair(first, second, nullptr, result) || result.succeeded || result.error.empty()) {
        fail(label + " 应返回错误");
        return;
    }
    if (result.dispatches != 0 || result.commandBuffers != 0 || result.forward.rows != 0 || result.backward.rows != 0 ||
        !result.forward.candidates.empty() || !result.forward.boundaryDistanceSquared.empty() ||
        !result.backward.candidates.empty() || !result.backward.boundaryDistanceSquared.empty()) {
        fail(label + " 不应发射或分配结果");
    }
    if (!isValidUtf8(result.error)) {
        fail(label + " 的错误不是合法 UTF-8");
    }
}

std::string utf8PrefixText(const std::string& text, std::size_t maxBytes) {
    if (text.size() <= maxBytes) {
        return text;
    }
    std::size_t length = maxBytes;
    while (length > 0 && (static_cast<unsigned char>(text[length]) & 0xc0) == 0x80) {
        --length;
    }
    return text.substr(0, length);
}

void checkFailureReasonCapacities() {
    char fullReason[512] = {};
    void* available = pickpick_cuda_create_matcher(fullReason, static_cast<int>(sizeof(fullReason)));
    if (available != nullptr) {
        pickpick_cuda_destroy_matcher(available);
        return;
    }
    const auto fullTerminator = std::find(fullReason, fullReason + sizeof(fullReason), '\0');
    if (fullTerminator == fullReason + sizeof(fullReason)) {
        fail("512 字节容量缺少结尾 NUL");
        return;
    }
    const std::string expected(fullReason, static_cast<std::size_t>(fullTerminator - fullReason));
    if (expected.empty() || !isValidUtf8(expected)) {
        fail("512 字节容量的失败原因无效");
        return;
    }
    for (int capacity = 1; capacity <= 64; ++capacity) {
        std::vector<char> reason(static_cast<std::size_t>(capacity), '\x7f');
        void* matcher = pickpick_cuda_create_matcher(reason.data(), capacity);
        if (matcher != nullptr) {
            pickpick_cuda_destroy_matcher(matcher);
            fail("容量 " + std::to_string(capacity) + " 应返回创建失败");
            continue;
        }
        const auto terminator = std::find(reason.begin(), reason.end(), '\0');
        if (terminator == reason.end()) {
            fail("容量 " + std::to_string(capacity) + " 缺少结尾 NUL");
            continue;
        }
        const std::string reasonText(reason.data(), static_cast<std::size_t>(terminator - reason.begin()));
        const std::string prefix = utf8PrefixText(expected, static_cast<std::size_t>(capacity - 1));
        if (reasonText != prefix) {
            fail("容量 " + std::to_string(capacity) + " 的失败原因不是完整消息的最长合法前缀");
        } else if (!isValidUtf8(reasonText)) {
            fail("容量 " + std::to_string(capacity) + " 的失败原因不是合法 UTF-8");
        }
    }
}

void checkNeighborIndices(bool cudaSelected) {
    constexpr int kQueryRows = 18;
    constexpr int kTrainRows = 21;
    constexpr std::size_t kQueryStride = 136;
    constexpr std::size_t kTrainStride = 128;
    std::vector<float> query = makeDescriptors(kQueryRows, kQueryStride, 2);
    std::vector<float> train = makeDescriptors(kTrainRows, kTrainStride, 5);
    std::memcpy(train.data() + 3 * kTrainStride, train.data(), kColumns * sizeof(float));
    std::memcpy(query.data(), train.data(), kColumns * sizeof(float));
    const std::vector<int> forwardCpu =
        cpuTopIndices(query.data(), kQueryRows, kQueryStride, train.data(), kTrainRows, kTrainStride);
    const std::vector<int> backwardCpu =
        cpuTopIndices(train.data(), kTrainRows, kTrainStride, query.data(), kQueryRows, kQueryStride);
    const std::vector<int> forwardAgain =
        cpuTopIndices(query.data(), kQueryRows, kQueryStride, train.data(), kTrainRows, kTrainStride);
    if (forwardCpu != forwardAgain) {
        fail("CPU 前 8 名下标不稳定");
        return;
    }
    if (forwardCpu[0] != 0 || forwardCpu[1] != 3) {
        fail("距离并列时应先保留较小下标");
        return;
    }

    const pickpick::similarity::neighborMatcherSelection selection = pickpick::bridge::selectCudaNeighborMatcherFromEnvironment();
    if (!selection.matcher) {
        if (cudaSelected) {
            fail("探针选中 CUDA 但匹配器不可用");
            return;
        }
        std::cout << "近邻检查走 CPU\n";
        std::vector<float> smallQuery = makeDescriptors(4, kColumns, 1);
        std::vector<float> smallTrain = makeDescriptors(6, kColumns, 4);
        const std::vector<int> small =
            cpuTopIndices(smallQuery.data(), 4, kColumns, smallTrain.data(), 6, kColumns);
        if (small.size() != 4u * kKept || small[0] < 0) {
            fail("没有 CUDA 时 CPU 前 8 名应仍可计算");
        }
        return;
    }
    std::cout << "近邻检查走 CUDA " << selection.matcher->deviceName() << '\n';
    if (selection.matcher->backendName() != "cuda") {
        fail("backendName 应为 cuda，实际 " + selection.matcher->backendName());
        return;
    }

    pickpick::similarity::descriptorView queryView;
    queryView.data = query.data();
    queryView.rows = kQueryRows;
    queryView.columns = kColumns;
    queryView.rowStride = kQueryStride;
    pickpick::similarity::descriptorView trainView;
    trainView.data = train.data();
    trainView.rows = kTrainRows;
    trainView.columns = kColumns;
    trainView.rowStride = kTrainStride;
    const auto compareOnce = [&]() {
        pickpick::similarity::neighborPairResult result;
        if (!selection.matcher->searchPair(queryView, trainView, nullptr, result) || !result.succeeded) {
            fail("CUDA searchPair 失败: " + result.error);
            return;
        }
        expectIndices(result.forward, forwardCpu, kQueryRows, kTrainRows, "正向");
        expectIndices(result.backward, backwardCpu, kTrainRows, kQueryRows, "反向");
    };
    compareOnce();
    std::vector<std::thread> workers;
    for (int index = 0; index < 4; ++index) {
        workers.emplace_back(compareOnce);
    }
    for (std::thread& worker : workers) {
        worker.join();
    }

    std::vector<float> shortRow(kColumns, 1.0f);
    pickpick::similarity::descriptorView shortView;
    shortView.data = shortRow.data();
    shortView.rows = 1;
    shortView.columns = kColumns;
    shortView.rowStride = kColumns;
    pickpick::similarity::neighborPairResult shortResult;
    if (!selection.matcher->searchPair(shortView, trainView, nullptr, shortResult) || !shortResult.succeeded ||
        shortResult.dispatches != 0) {
        fail("任一侧少于 2 行时不应启动内核");
    }

    pickpick::similarity::descriptorView emptyView = shortView;
    emptyView.rows = 0;
    pickpick::similarity::neighborPairResult emptyResult;
    if (!selection.matcher->searchPair(emptyView, trainView, nullptr, emptyResult) || !emptyResult.succeeded ||
        emptyResult.dispatches != 0 || emptyResult.forward.rows != 0 || !emptyResult.forward.candidates.empty() ||
        !emptyResult.forward.boundaryDistanceSquared.empty() || emptyResult.backward.rows != kTrainRows ||
        emptyResult.backward.trainRows != 0 || emptyResult.backward.candidateCount != 0 ||
        emptyResult.backward.candidates.size() != static_cast<std::size_t>(kTrainRows) * kKept ||
        emptyResult.backward.boundaryDistanceSquared.size() != static_cast<std::size_t>(kTrainRows)) {
        fail("0 行合法输入应返回空匹配且不发射内核");
    }

    pickpick::similarity::descriptorView badColumns = trainView;
    badColumns.columns = kColumns - 1;
    pickpick::similarity::descriptorView badStride = trainView;
    badStride.rowStride = kColumns - 1;
    pickpick::similarity::descriptorView singleBadStride = shortView;
    singleBadStride.rowStride = kColumns - 1;
    pickpick::similarity::descriptorView singleHugeStride = shortView;
    singleHugeStride.rowStride = std::numeric_limits<std::size_t>::max();
    expectRejected(*selection.matcher, shortView, badColumns, "单行叠加非法列");
    expectRejected(*selection.matcher, badColumns, shortView, "非法列叠加单行");
    expectRejected(*selection.matcher, emptyView, badColumns, "0 行叠加非法列");
    expectRejected(*selection.matcher, shortView, badStride, "单行叠加非法步长");
    expectRejected(*selection.matcher, singleBadStride, trainView, "单行自身非法步长");
    expectRejected(*selection.matcher, singleHugeStride, trainView, "单行步长溢出");
    expectRejected(*selection.matcher, queryView, badColumns, "常规行叠加非法列");

    constexpr int kHugeRows = 120000;
    std::vector<float> hugeRowData(static_cast<std::size_t>(kHugeRows) * kColumns, 1.0f);
    pickpick::similarity::descriptorView hugeView;
    hugeView.data = hugeRowData.data();
    hugeView.rows = kHugeRows;
    hugeView.columns = kColumns;
    hugeView.rowStride = kColumns;
    pickpick::similarity::descriptorView twoRowView = queryView;
    twoRowView.rows = 2;
    expectRejected(*selection.matcher, shortView, hugeView, "单行叠加超容量");
    expectRejected(*selection.matcher, emptyView, hugeView, "0 行叠加超容量");
    expectRejected(*selection.matcher, twoRowView, hugeView, "两行叠加超容量");
    compareOnce();

    pickpick::similarity::cancelToken cancel;
    cancel.cancel();
    pickpick::similarity::neighborPairResult cancelled;
    if (selection.matcher->searchPair(queryView, trainView, &cancel, cancelled) || !cancelled.cancelled) {
        fail("发射前取消应返回 cancelled");
    }
    compareOnce();

    char saved[128];
    const DWORD savedLength = GetEnvironmentVariableA("PICKPICK_MATCHER", saved, static_cast<DWORD>(sizeof(saved)));
    const bool hadMatcher = savedLength > 0 && savedLength < sizeof(saved);
    SetEnvironmentVariableA("PICKPICK_MATCHER", "cpu");
    const pickpick::similarity::neighborMatcherSelection cpuSelection = pickpick::bridge::selectCudaNeighborMatcherFromEnvironment();
    if (cpuSelection.matcher) {
        fail("PICKPICK_MATCHER=cpu 时不应创建 CUDA 匹配器");
    }
    if (hadMatcher) {
        SetEnvironmentVariableA("PICKPICK_MATCHER", saved);
    } else {
        SetEnvironmentVariableA("PICKPICK_MATCHER", nullptr);
    }
}

}  // namespace

int main() {
    SetEnvironmentVariableA("PICKPICK_CANDIDATE", "hybrid");
    const pickpick_matcher_probe_result probe = pickpick_matcher_probe();
    if (probe.cuda_selected != 0 && (probe.device_name[0] == '\0' || probe.compute_major < 6)) {
        fail("选中 CUDA 时设备信息不完整");
    }
    if (probe.failure_reason[0] != '\0' && !isValidUtf8(probe.failure_reason)) {
        fail("匹配器探测失败原因不是合法 UTF-8");
    }
    if (probe.cuda_selected == 0) {
        checkFailureReasonCapacities();
    }
    checkNeighborIndices(probe.cuda_selected != 0);
    pickpick_analyze_result empty{};
    if (pickpick_analyze_wait(nullptr, &empty) != 6) {
        fail("空句柄等待应返回 6");
    }

    SetEnvironmentVariableA("PICKPICK_CANDIDATE", "nope");
    namespace fs = std::filesystem;
    const fs::path repo = fs::canonical(PICKPICK_REPO_ROOT);
    const auto base = repo / ".tmp";
    fs::create_directory(base);
    if (fs::canonical(base) != base || (GetFileAttributesW(base.c_str()) & FILE_ATTRIBUTE_REPARSE_POINT)) {
        fail("Invalid ABI check directory");
        return 1;
    }
    std::random_device random;
    const auto root = base / ("abiCheck-" + std::to_string(random()) + "-" + std::to_string(random()));
    if (!fs::create_directory(root) || fs::canonical(root) != root) {
        fail("Expected a fresh ABI check directory");
        return 1;
    }
    const HANDLE lock = CreateFileW(root.c_str(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE,
        nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (lock == INVALID_HANDLE_VALUE || (GetFileAttributesW(root.c_str()) & FILE_ATTRIBUTE_REPARSE_POINT)) {
        fail("Cannot lock ABI check directory");
        return 1;
    }
    std::cout << utf8Path(root) << '\n';
    const std::vector<std::uint8_t> tiny = pickpick::win::encodeRgbJpeg(pattern(8, 8, 1).data(), 8, 8, 80);
    writeBytes(root / "tiny.jpg", tiny);
    checkPhoto invalidPhoto;
    invalidPhoto.id = "tiny";
    invalidPhoto.files.push_back({utf8Path(root / "tiny.jpg"), false});
    pickpick_analyze_result rejected{};
    std::string ignored;
    if (runAbi({invalidPhoto}, rejected, ignored) != 2) {
        fail("非法 PICKPICK_CANDIDATE 应在进入核心前返回 2");
    }
    SetEnvironmentVariableA("PICKPICK_CANDIDATE", "hybrid");

    const std::vector<std::uint8_t> large = pattern(1600, 1200, 2);
    auto encoded = pickpick::win::encodeRgbJpeg(large.data(), 1600, 1200, 90);
    writeBytes(root / "large.jpg", encoded);
    checkPhoto good;
    good.id = "large";
    good.files.push_back({utf8Path(root / "large.jpg"), false});
    expectSame({good}, "合格 JPG");
    writeBytes(root / "duplicate.jpg", encoded);
    checkPhoto duplicate;
    duplicate.id = "duplicate";
    duplicate.files.push_back({utf8Path(root / "duplicate.jpg"), false});
    const auto progressList = photoList({good, duplicate});
    auto* job = pickpick_analyze_start(progressList.data(), progressList.size(), "abi-check");
    pickpick_progress legacy{}, current{};
    std::uint64_t batches = 0, candidates = 0;
    if (pickpick_analyze_wait(job, nullptr) != 0 || pickpick_analyze_poll(job, &legacy) != 0 ||
        pickpickAnalysisProgress(job, &current, &batches, &candidates) != 0 ||
        current.sequence != legacy.sequence || current.days != legacy.days || current.photos != legacy.photos ||
        current.pairs != legacy.pairs || current.compared_pairs != legacy.compared_pairs || current.skipped_pairs != legacy.skipped_pairs ||
        batches != 1 || current.days != batches || current.photos != 2 || current.pairs != 1 ||
        candidates != 1 || current.compared_pairs != candidates || current.skipped_pairs != 0) {
        fail("同日两张相同照片的分析进度与分组结果不一致");
    }
    pickpick_analyze_release(job);
    encoded.resize(encoded.size() / 4);
    writeBytes(root / "truncated.jpg", encoded);
    checkPhoto truncated;
    truncated.id = "truncated";
    truncated.files.push_back({utf8Path(root / "truncated.jpg"), false});
    if (runAbi({truncated}, rejected, ignored) != 5) {
        fail("截断 JPEG 单一来源应保留失败记录");
    }

    checkPhoto shortPhoto;
    shortPhoto.id = "tiny";
    shortPhoto.files.push_back({utf8Path(root / "tiny.jpg"), false});
    expectSame({shortPhoto}, "短边 JPG");

    writeBytes(root / "broken.jpg", {1, 2, 3, 4, 5});
    checkPhoto broken;
    broken.id = "broken";
    broken.files.push_back({utf8Path(root / "broken.jpg"), false});
    expectSame({broken}, "坏 JPEG");

    checkPreview(root / "sample.rw2");
    checkCr2(root / "sample.cr2");

    const std::vector<std::uint8_t> list = photoList({good});
    pickpick_analyze_handle* handle = pickpick_analyze_start(list.data(), list.size(), "abi-check");
    pickpick_analyze_cancel(handle);
    pickpick_analyze_result cancelled{};
    const int cancelCode = pickpick_analyze_wait(handle, &cancelled);
    pickpick_analyze_release(handle);
    if (cancelCode != 1) {
        fail("取消后应返回 1，实际 " + std::to_string(cancelCode));
    }

    CloseHandle(lock);
    if (gFailures == 0) {
        std::cout << "全部通过\n";
        return 0;
    }
    std::cerr << gFailures << " 项失败\n";
    return 1;
}
