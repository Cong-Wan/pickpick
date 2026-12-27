// version: 1.0
// author: wilbur
// decription: C ABI 分组与直接 analyze 的对照检查

#include "c_api.h"
#include "win_image_source.h"

#include "similarityCore/similarityAnalyzer.h"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

int gFailures = 0;

void fail(const std::string& message) {
    std::cerr << message << '\n';
    gFailures += 1;
}

void writeBytes(const std::filesystem::path& path, const std::vector<std::uint8_t>& bytes) {
    std::ofstream output(path, std::ios::binary);
    output.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    if (!output) {
        throw std::runtime_error("无法写入 " + path.string());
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
    std::vector<std::uint8_t> container(16 + 2 + 24 + 4, 0);
    container[0] = 'I';
    container[1] = 'I';
    container[2] = 42;
    container[4] = 16;
    container[8] = 'C';
    container[9] = 'R';
    container[10] = 2;
    container[16] = 2;
    container[18] = 0x01;
    container[19] = 0x02;
    container[20] = 4;
    container[22] = 1;
    const std::uint32_t jpegOffset = static_cast<std::uint32_t>(container.size());
    std::memcpy(container.data() + 26, &jpegOffset, 4);
    container[30] = 0x02;
    container[31] = 0x02;
    container[32] = 4;
    container[34] = 1;
    const std::uint32_t jpegLength = static_cast<std::uint32_t>(jpeg.size());
    std::memcpy(container.data() + 38, &jpegLength, 4);
    container.insert(container.end(), jpeg.begin(), jpeg.end());
    writeBytes(path, container);

    pickpick::similarity::photoAsset asset;
    asset.id = "cr2";
    asset.libraryId = "abi-check";
    pickpick::similarity::sourceFile file;
    file.path = path.string();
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
    file.path = path.string();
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

}  // namespace

int main() {
    SetEnvironmentVariableA("PICKPICK_CANDIDATE", "hybrid");
    const pickpick_matcher_probe_result probe = pickpick_matcher_probe();
    if (probe.cuda_selected != 0) {
        fail("未链接 CUDA 时探针不应选中 CUDA");
    }
    pickpick_analyze_result empty{};
    if (pickpick_analyze_wait(nullptr, &empty) != 6) {
        fail("空句柄等待应返回 6");
    }

    SetEnvironmentVariableA("PICKPICK_CANDIDATE", "nope");
    const std::filesystem::path root = "C:/Users/wilbur/Documents/third_party/abi-check-work";
    std::filesystem::create_directories(root);
    const std::vector<std::uint8_t> tiny = pickpick::win::encodeRgbJpeg(pattern(8, 8, 1).data(), 8, 8, 80);
    writeBytes(root / "tiny.jpg", tiny);
    checkPhoto invalidPhoto;
    invalidPhoto.id = "tiny";
    invalidPhoto.files.push_back({(root / "tiny.jpg").string(), false});
    pickpick_analyze_result rejected{};
    std::string ignored;
    if (runAbi({invalidPhoto}, rejected, ignored) != 2) {
        fail("非法 PICKPICK_CANDIDATE 应在进入核心前返回 2");
    }
    SetEnvironmentVariableA("PICKPICK_CANDIDATE", "hybrid");

    const std::vector<std::uint8_t> large = pattern(1600, 1200, 2);
    writeBytes(root / "large.jpg", pickpick::win::encodeRgbJpeg(large.data(), 1600, 1200, 90));
    checkPhoto good;
    good.id = "large";
    good.files.push_back({(root / "large.jpg").string(), false});
    expectSame({good}, "合格 JPG");

    checkPhoto shortPhoto;
    shortPhoto.id = "tiny";
    shortPhoto.files.push_back({(root / "tiny.jpg").string(), false});
    expectSame({shortPhoto}, "短边 JPG");

    writeBytes(root / "broken.jpg", {1, 2, 3, 4, 5});
    checkPhoto broken;
    broken.id = "broken";
    broken.files.push_back({(root / "broken.jpg").string(), false});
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

    if (gFailures == 0) {
        std::cout << "全部通过\n";
        return 0;
    }
    std::cerr << gFailures << " 项失败\n";
    return 1;
}
