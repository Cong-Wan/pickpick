// version: 1.3
// author: wilbur
// decription: pickpick-raw-cuda-v1 的 CPU 显影，LibRaw 拆包条带与有效画幅、白平衡校验和错误拒绝

#include "raw_develop.h"

#include "environmentUtf8.h"
#include "similarityCore/imageSource.h"
#include "utf8Prefix.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef LIBRAW_NODLL
#define LIBRAW_NODLL
#endif
#include "libraw/libraw.h"

#include <windows.h>

#include <atomic>
#include <cstring>
#include <iterator>
#include <limits>
#include <mutex>
#include <new>
#include <stdexcept>
#include <utility>

namespace pickpick::win {
namespace {

std::mutex gRawDevelopMutex;
std::atomic<int> gRawGpuDisabled{0};
std::atomic<int> gRawGpuFallbackCount{0};

bool cudaRuntimeLoaded() {
    static HMODULE nvcuda = nullptr;
    static HMODULE cudart = nullptr;
    static int state = 0;
    if (state == 0) {
        nvcuda = LoadLibraryA("nvcuda.dll");
        cudart = LoadLibraryA("cudart64_13.dll");
        state = nvcuda != nullptr && cudart != nullptr ? 1 : -1;
    }
    return state == 1;
}

std::wstring widePath(const std::string& path) {
    if (path.empty()) {
        throw similarity::sourceError("无法读取此 RAW");
    }
    const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.data(), static_cast<int>(path.size()), nullptr, 0);
    if (count <= 0) {
        throw similarity::sourceError("无法读取此 RAW");
    }
    std::wstring wide(static_cast<std::size_t>(count), L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.data(), static_cast<int>(path.size()), wide.data(), count);
    return wide;
}

std::string rawMode() {
    const std::string value = environmentUtf8(L"PICKPICK_RAW");
    if (value.empty()) {
        return "auto";
    }
    return value;
}

constexpr std::size_t rawConfigMessageLimit = 511;

std::string rawModeError(const std::string& mode) {
    if (mode == "auto" || mode == "cpu" || mode == "cuda") {
        return {};
    }
    const std::string prefix = "PICKPICK_RAW 只能是 auto、cpu 或 cuda，实际值“";
    const std::string closing = "”";
    const std::string truncated = "…（已截断）”";
    if (prefix.size() + mode.size() + closing.size() <= rawConfigMessageLimit) {
        return prefix + mode + closing;
    }
    const std::size_t fixed = prefix.size() + truncated.size();
    const std::size_t valueBudget = fixed < rawConfigMessageLimit ? rawConfigMessageLimit - fixed : 0;
    return prefix + utf8Prefix(mode, valueBudget) + truncated;
}

rawDevelopPath choosePath() {
    const std::string mode = rawMode();
    const std::string error = rawModeError(mode);
    if (!error.empty()) {
        throw rawConfigFailure(error);
    }
    if (mode == "cpu" || gRawGpuDisabled.load() != 0) {
        return rawDevelopPath::cpu;
    }
    if (!cudaRuntimeLoaded() || !probeRawCudaDevice()) {
        return rawDevelopPath::cpu;
    }
    return rawDevelopPath::cuda;
}

void developPrepared(const rawStage& stage, const std::uint16_t* samples, int stride, developedImage& image) {
    const std::size_t pixels = static_cast<std::size_t>(stage.width) * static_cast<std::size_t>(stage.height);
    std::vector<float> rgb(pixels * 3);
    for (int row = 0; row < stage.height; ++row) {
        for (int col = 0; col < stage.width; ++col) {
            normalizePixel(stage, samples, stride, rgb.data(), row, col);
        }
    }
    for (int row = 0; row < stage.height; ++row) {
        for (int col = 0; col < stage.width; ++col) {
            borderPixel(stage, rgb.data(), row, col);
        }
    }
    for (int row = 0; row < stage.height; ++row) {
        for (int col = 0; col < stage.width; ++col) {
            ppgGreenPixel(stage, rgb.data(), row, col);
        }
    }
    for (int row = 0; row < stage.height; ++row) {
        for (int col = 0; col < stage.width; ++col) {
            ppgChromaAtGreen(stage, rgb.data(), row, col);
        }
    }
    for (int row = 0; row < stage.height; ++row) {
        for (int col = 0; col < stage.width; ++col) {
            ppgOppositePixel(stage, rgb.data(), row, col);
        }
    }

    std::vector<std::uint8_t> sensor(pixels * 4);
    for (int row = 0; row < stage.height; ++row) {
        for (int col = 0; col < stage.width; ++col) {
            encodePixel(stage, rgb.data(), sensor.data(), row, col);
        }
    }

    int orientedWidth = 0;
    int orientedHeight = 0;
    orientedSize(stage.flip, stage.width, stage.height, orientedWidth, orientedHeight);
    std::vector<std::uint8_t> oriented(static_cast<std::size_t>(orientedWidth) * static_cast<std::size_t>(orientedHeight) * 4);
    for (int row = 0; row < orientedHeight; ++row) {
        for (int col = 0; col < orientedWidth; ++col) {
            orientPixel(stage.flip, stage.width, stage.height, sensor.data(), oriented.data(), row, col);
        }
    }

    int dstWidth = 0;
    int dstHeight = 0;
    targetSize(orientedWidth, orientedHeight, stage.maxLongEdge, dstWidth, dstHeight);
    image.rgba.assign(static_cast<std::size_t>(dstWidth) * static_cast<std::size_t>(dstHeight) * 4, 0);
    for (int row = 0; row < dstHeight; ++row) {
        for (int col = 0; col < dstWidth; ++col) {
            scalePixel(oriented.data(), orientedWidth, orientedHeight, image.rgba.data(), dstWidth, dstHeight, col, row);
        }
    }
    image.width = dstWidth;
    image.height = dstHeight;
    image.sourceWidth = orientedWidth;
    image.sourceHeight = orientedHeight;
    image.path = rawDevelopPath::cpu;
}

void checkRawStatus(int status, const char* message) {
    if (status == LIBRAW_UNSUFFICIENT_MEMORY) {
        throw std::bad_alloc();
    }
    if (status == LIBRAW_TOO_BIG) {
        throw similarity::sourceError("RAW 超过解包或显影额度");
    }
    if (status != LIBRAW_SUCCESS) {
        throw similarity::sourceError(std::string(message) + ": " + libraw_strerror(status));
    }
}

// The CFA is an eight-row, two-column pattern. The black pattern also uses
// coordinates local to the active rectangle; retain both phases when cropping.
bool preservesRawPhase(const libraw_data_t& data, int dx, int dy) {
    for (int row = 0; row < 8; ++row) {
        for (int col = 0; col < 2; ++col) {
            if (rawColorIndex(row, col, data.idata.filters) != rawColorIndex(row + dy, col + dx, data.idata.filters)) {
                return false;
            }
        }
    }
    const unsigned rows = data.color.cblack[4];
    const unsigned cols = data.color.cblack[5];
    if (rows == 0 && cols == 0) {
        return true;
    }
    return rows > 0 && cols > 0 && rows <= 4098u && cols <= 4098u && rows * cols <= 4098u &&
           static_cast<unsigned>(dy) % rows == 0 && static_cast<unsigned>(dx) % cols == 0;
}

// LibRaw 只核对宽度总和，重叠和缺口可能相互抵消。
bool pana8StripsCoverFrame(const pana8_tags_t& tags, int rawWidth, int rawHeight) {
    const int count = static_cast<int>(tags.stripe_count);
    if (count <= 0 || count > static_cast<int>(std::size(tags.stripe_left)) || rawWidth <= 0 || rawHeight <= 0) {
        return false;
    }
    int covered = 0;
    for (int index = 0; index < count; ++index) {
        const int width = static_cast<int>(tags.stripe_width[index]);
        const int height = static_cast<int>(tags.stripe_height[index]);
        const int start = static_cast<int>(tags.stripe_left[index]);
        if (width <= 0 || height != rawHeight || start >= rawWidth || width > rawWidth - start) {
            return false;
        }
        const int end = start + width;
        for (int other = 0; other < index; ++other) {
            const int otherStart = tags.stripe_left[other];
            if (start < otherStart + tags.stripe_width[other] && otherStart < end) {
                return false;
            }
        }
        covered += width;
    }
    return covered == rawWidth;
}

// 保留 65:24 等相机画幅，狭长或过小的可选裁切回退到活动区。
bool credibleInsetCrop(const libraw_data_t& data, int left, int top, int width, int height) {
    const auto& crop = data.sizes.raw_inset_crops[0];
    const int dx = static_cast<int>(crop.cleft) - left;
    const int dy = static_cast<int>(crop.ctop) - top;
    if (crop.cwidth < 3 || crop.cheight < 3 || dx < 0 || dy < 0 || crop.cwidth > width || crop.cheight > height ||
        dx > width - crop.cwidth || dy > height - crop.cheight) {
        return false;
    }
    const int cropWidth = static_cast<int>(crop.cwidth);
    const int cropHeight = static_cast<int>(crop.cheight);
    if (cropWidth * 4 < width || cropHeight * 4 < height) {
        return false;
    }
    const int longEdge = cropWidth >= cropHeight ? cropWidth : cropHeight;
    const int shortEdge = cropWidth >= cropHeight ? cropHeight : cropWidth;
    if (longEdge > shortEdge * 3) {
        return false;
    }
    return preservesRawPhase(data, dx, dy);
}

bayerFrame unpackRaw(const std::wstring& path, std::vector<std::uint16_t>& samples, std::vector<float>& pattern) {
    LibRaw raw;
    raw.imgdata.params.output_color = 1;
    raw.imgdata.params.highlight = 0;
    raw.imgdata.params.no_auto_bright = 1;
    raw.imgdata.params.use_camera_wb = 1;
    raw.imgdata.params.use_auto_wb = 0;
    int opened = 0;
    try {
        opened = raw.open_file(path.c_str());
    } catch (const std::bad_alloc&) {
        throw;
    } catch (...) {
        throw similarity::sourceError("无法读取此 RAW");
    }
    checkRawStatus(opened, "无法读取此 RAW");
    const char* decoder = raw.unpack_function_name();
    const int identifiedErrors = raw.error_count();
    if (identifiedErrors != 0) {
        throw similarity::sourceError("RAW 识别数据错误: " + std::to_string(identifiedErrors));
    }
    const auto pixels = static_cast<std::uint64_t>(raw.imgdata.sizes.raw_width) * raw.imgdata.sizes.raw_height;
    WIN32_FILE_ATTRIBUTE_DATA attributes{};
    if (!GetFileAttributesExW(path.c_str(), GetFileExInfoStandard, &attributes)) {
        throw similarity::sourceError("无法核对 RAW 文件大小");
    }
    constexpr std::uint64_t memoryLimit = 1280ull << 20;
    if (attributes.nFileSizeHigh != 0 || pixels * 24 + attributes.nFileSizeLow > memoryLimit) {
        throw similarity::sourceError("RAW 显影超过 1280 MiB 在途额度");
    }
    if (pixels == 0) {
        throw similarity::sourceError("无法显影此 RAW 原图");
    }
    if (decoder && std::strcmp(decoder, "panasonicC8_load_raw()") == 0) {
        const libraw_internal_data_t* internal = raw.get_internal_data_pointer();
        if (internal == nullptr ||
            !pana8StripsCoverFrame(internal->unpacker_data.pana8, raw.imgdata.sizes.raw_width, raw.imgdata.sizes.raw_height)) {
            throw similarity::sourceError("RAW 条带数据无效: 条带重叠或未覆盖整幅画面");
        }
    }
    int unpacked = 0;
    try {
        unpacked = raw.unpack();
    } catch (const std::bad_alloc&) {
        throw;
    } catch (...) {
        throw similarity::sourceError("无法解包此 RAW");
    }
    checkRawStatus(unpacked, "无法解包此 RAW");
    if (raw.error_count() != identifiedErrors) {
        throw similarity::sourceError(std::string("RAW 解包数据错误 (") + (decoder ? decoder : "unknown") + "): " +
                                      std::to_string(raw.error_count()));
    }

    const libraw_data_t& data = raw.imgdata;
    const unsigned short* bayer = data.rawdata.raw_image;
    if (bayer == nullptr || data.idata.filters <= 1000 || data.idata.colors < 3 || data.idata.is_foveon != 0) {
        throw similarity::sourceError("无法显影此 RAW 原图");
    }
    if (!rawCameraWhiteBalanceValid(data.color.cam_mul)) {
        throw similarity::sourceError("RAW 相机白平衡系数无效");
    }
    int width = data.sizes.width;
    int height = data.sizes.height;
    int left = data.sizes.left_margin;
    int top = data.sizes.top_margin;
    const int rawWidth = data.sizes.raw_width;
    const int rawHeight = data.sizes.raw_height;
    if (width <= 0 || height <= 0 || left < 0 || top < 0 || width > rawWidth || height > rawHeight || left > rawWidth - width ||
        top > rawHeight - height) {
        throw similarity::sourceError("无法显影此 RAW 原图");
    }
    int stride = rawWidth;
    if (data.sizes.raw_pitch != 0) {
        if (data.sizes.raw_pitch % sizeof(std::uint16_t) != 0 ||
            data.sizes.raw_pitch / sizeof(std::uint16_t) < static_cast<unsigned>(rawWidth) ||
            data.sizes.raw_pitch / sizeof(std::uint16_t) > static_cast<unsigned>(std::numeric_limits<int>::max())) {
            throw similarity::sourceError("RAW Bayer 行距无效");
        }
        stride = static_cast<int>(data.sizes.raw_pitch / sizeof(std::uint16_t));
    }
    if (static_cast<std::uint64_t>(stride) * rawHeight * 24 + attributes.nFileSizeLow > memoryLimit) {
        throw similarity::sourceError("RAW 显影超过 1280 MiB 在途额度");
    }

    // Panasonic encoding 8 supplies the manufacturer's active rectangle in
    // sensor coordinates. Preserve the verified original rectangle if it is
    // out of bounds, too narrow or otherwise not credible.
    if (decoder && std::strcmp(decoder, "panasonicC8_load_raw()") == 0 && credibleInsetCrop(data, left, top, width, height)) {
        const auto& crop = data.sizes.raw_inset_crops[0];
        left = crop.cleft;
        top = crop.ctop;
        width = crop.cwidth;
        height = crop.cheight;
    }

    samples.resize(static_cast<std::size_t>(width) * static_cast<std::size_t>(height));
    for (int row = 0; row < height; ++row) {
        const unsigned short* from = bayer + static_cast<std::size_t>(top + row) * static_cast<std::size_t>(stride) + static_cast<std::size_t>(left);
        std::memcpy(samples.data() + static_cast<std::size_t>(row) * static_cast<std::size_t>(width), from,
                    static_cast<std::size_t>(width) * sizeof(std::uint16_t));
    }

    bayerFrame frame;
    frame.samples = samples.data();
    frame.stride = width;
    frame.width = width;
    frame.height = height;
    frame.filters = data.idata.filters;
    frame.black = static_cast<float>(data.color.black);
    for (int channel = 0; channel < 4; ++channel) {
        frame.channelBlack[channel] = static_cast<float>(data.color.cblack[channel]);
    }
    const unsigned patternRows = data.color.cblack[4];
    const unsigned patternCols = data.color.cblack[5];
    if (patternRows > 0 && patternCols > 0 && patternRows <= 4098u && patternCols <= 4098u && patternRows * patternCols <= 4098u) {
        pattern.resize(static_cast<std::size_t>(patternRows) * static_cast<std::size_t>(patternCols));
        for (std::size_t index = 0; index < pattern.size(); ++index) {
            pattern[index] = static_cast<float>(data.color.cblack[6 + index]);
        }
        frame.blackRows = static_cast<int>(patternRows);
        frame.blackCols = static_cast<int>(patternCols);
        frame.blackPattern = pattern.data();
    }
    frame.white = data.color.maximum > 0 ? static_cast<float>(data.color.maximum) : data.color.fmaximum;
    for (int channel = 0; channel < 4; ++channel) {
        frame.camMul[channel] = data.color.cam_mul[channel];
    }
    for (int row = 0; row < 3; ++row) {
        for (int col = 0; col < 4; ++col) {
            frame.rgbCam[row][col] = data.color.rgb_cam[row][col];
        }
    }
    frame.flip = data.sizes.flip;
    rawStage stage;
    if (!prepareStage(frame, stage)) {
        throw similarity::sourceError("无法显影此 RAW 原图");
    }
    return frame;
}

}  // namespace

void developBayerCpu(const bayerFrame& frame, developedImage& image) {
    rawStage stage;
    if (!prepareStage(frame, stage)) {
        throw similarity::sourceError("无法显影此 RAW 原图");
    }
    const int stride = frame.stride > 0 ? frame.stride : frame.width;
    try {
        developPrepared(stage, frame.samples, stride, image);
    } catch (const std::bad_alloc&) {
        throw;
    } catch (const similarity::sourceError&) {
        throw;
    } catch (...) {
        throw similarity::sourceError("无法显影此 RAW 原图");
    }
}

developedImage developRawFile(const std::string& utf8Path, int maxLongEdge) {
    std::lock_guard<std::mutex> lock(gRawDevelopMutex);
    const rawDevelopPath path = choosePath();
    std::vector<std::uint16_t> samples;
    std::vector<float> pattern;
    bayerFrame frame = unpackRaw(widePath(utf8Path), samples, pattern);
    frame.maxLongEdge = maxLongEdge;
    if (path == rawDevelopPath::cuda) {
        developedImage image;
        const rawDeviceStatus status = developBayerCuda(frame, image);
        if (status == rawDeviceStatus::ok) {
            return image;
        }
        if (status == rawDeviceStatus::failed) {
            gRawGpuDisabled.store(1);
        }
        gRawGpuFallbackCount.fetch_add(1);
    }
    developedImage image;
    developBayerCpu(frame, image);
    return image;
}

int rawGpuFallbackCount() { return gRawGpuFallbackCount.load(); }

bool rawCudaRuntimePresent() { return cudaRuntimeLoaded() && probeRawCudaDevice(); }

}  // namespace pickpick::win

#ifdef PICKPICK_RAW_DEVELOP_CHECK

#include <cmath>
#include <cstdlib>
#include <iostream>

namespace {

int gFailures = 0;

void fail(const std::string& message) {
    std::cerr << message << '\n';
    gFailures += 1;
}

int referenceSrgb(float linear) {
    float encoded = linear <= 0.0031308f ? 12.92f * linear : 1.055f * powf(linear, 1.f / 2.4f) - 0.055f;
    int value = static_cast<int>(floorf(encoded * 255.f + 0.5f));
    if (value < 0) {
        return 0;
    }
    if (value > 255) {
        return 255;
    }
    return value;
}

std::vector<std::uint16_t> flatBayer(int width, int height, unsigned filters, int rawR, int rawG, int rawB, int rawG2) {
    std::vector<std::uint16_t> samples(static_cast<std::size_t>(width) * static_cast<std::size_t>(height));
    for (int row = 0; row < height; ++row) {
        for (int col = 0; col < width; ++col) {
            const int color = (filters >> (((((row << 1) & 14) | (col & 1)) << 1))) & 3;
            int value = rawG;
            if (color == 0) {
                value = rawR;
            } else if (color == 2) {
                value = rawB;
            } else if (color == 3) {
                value = rawG2;
            }
            samples[static_cast<std::size_t>(row) * static_cast<std::size_t>(width) + static_cast<std::size_t>(col)] =
                static_cast<std::uint16_t>(value);
        }
    }
    return samples;
}

pickpick::win::bayerFrame makeFrame(const std::vector<std::uint16_t>& samples, int width, int height, unsigned filters, int flip,
                                    int maxLongEdge) {
    pickpick::win::bayerFrame frame;
    frame.samples = samples.data();
    frame.stride = width;
    frame.width = width;
    frame.height = height;
    frame.filters = filters;
    frame.white = 1000.f;
    frame.camMul[0] = 1.f;
    frame.camMul[1] = 1.f;
    frame.camMul[2] = 1.f;
    frame.camMul[3] = 1.f;
    frame.rgbCam[0][0] = 1.f;
    frame.rgbCam[1][1] = 1.f;
    frame.rgbCam[2][2] = 1.f;
    frame.flip = flip;
    frame.maxLongEdge = maxLongEdge;
    return frame;
}

void expectFlat(const pickpick::win::developedImage& image, int red, int green, int blue, const char* name) {
    if (image.rgba.size() != static_cast<std::size_t>(image.width) * static_cast<std::size_t>(image.height) * 4) {
        fail(std::string(name) + " 字节数不对");
        return;
    }
    for (int row = 0; row < image.height; ++row) {
        for (int col = 0; col < image.width; ++col) {
            const std::uint8_t* pixel =
                image.rgba.data() + (static_cast<std::size_t>(row) * static_cast<std::size_t>(image.width) + static_cast<std::size_t>(col)) * 4;
            if (pixel[0] != red || pixel[1] != green || pixel[2] != blue || pixel[3] != 255) {
                fail(std::string(name) + " 像素不是预期的平坦颜色");
                return;
            }
        }
    }
}

int maxAbsDiff(const pickpick::win::developedImage& left, const pickpick::win::developedImage& right) {
    int worst = 0;
    const int width = left.width < right.width ? left.width : right.width;
    const int height = left.height < right.height ? left.height : right.height;
    for (int row = 0; row < height; ++row) {
        for (int col = 0; col < width; ++col) {
            const std::size_t offset = (static_cast<std::size_t>(row) * static_cast<std::size_t>(left.width) + static_cast<std::size_t>(col)) * 4;
            const std::size_t other = (static_cast<std::size_t>(row) * static_cast<std::size_t>(right.width) + static_cast<std::size_t>(col)) * 4;
            for (int channel = 0; channel < 3; ++channel) {
                const int delta = std::abs(static_cast<int>(left.rgba[offset + channel]) - static_cast<int>(right.rgba[other + channel]));
                if (delta > worst) {
                    worst = delta;
                }
            }
        }
    }
    return worst;
}

void checkRawMetadata() {
    using namespace pickpick::win;
    pana8_tags_t strips{};
    strips.stripe_count = 3;
    for (int i = 0; i < 3; ++i) {
        strips.stripe_left[i] = static_cast<std::uint16_t>((2 - i) * 2000);
        strips.stripe_width[i] = 2000;
        strips.stripe_height[i] = 4000;
    }
    if (!pana8StripsCoverFrame(strips, 6000, 4000)) fail("倒序三条带完整覆盖应通过");
    strips.stripe_left[1] = 1999;
    if (pana8StripsCoverFrame(strips, 6000, 4000)) fail("重叠与缺口同时存在应失败");
    strips.stripe_left[1] = 2000;
    strips.stripe_width[1] = 1999;
    if (pana8StripsCoverFrame(strips, 6000, 4000)) fail("条带缺口应失败");

    LibRaw raw;
    raw.imgdata.idata.filters = 0xB4B4B4B4u;
    auto& crop = raw.imgdata.sizes.raw_inset_crops[0];
    crop.cleft = 4;
    crop.ctop = 4;
    crop.cwidth = 6000;
    crop.cheight = 3376;
    if (!credibleInsetCrop(raw.imgdata, 0, 0, 6008, 4008)) fail("相位一致的宽幅裁切应保留");
    crop.cwidth = 4;
    if (credibleInsetCrop(raw.imgdata, 0, 0, 6008, 4008)) fail("异常窄幅应回退");
    crop.cheight = 4;
    if (credibleInsetCrop(raw.imgdata, 0, 0, 6008, 4008)) fail("异常微小裁切应回退");

    float gains[4] = {434.f, 256.f, 573.f, 0.f};
    if (!rawCameraWhiteBalanceValid(gains)) fail("三色 Bayer 可省略第四项");
    for (int channel = 0; channel < 3; ++channel) {
        const float saved = gains[channel];
        for (float invalid : {0.f, -1.f, std::numeric_limits<float>::infinity(), std::numeric_limits<float>::quiet_NaN()}) {
            gains[channel] = invalid;
            if (rawCameraWhiteBalanceValid(gains)) fail("异常白平衡未整组拒绝");
        }
        gains[channel] = saved;
    }
}

}  // namespace

int main() {
    checkRawMetadata();
    std::cout << "LibRaw " << LibRaw::version() << " runtime " << LibRaw::versionNumber() << " headers " << LIBRAW_VERSION << '\n';
    if (LibRaw::versionNumber() != LIBRAW_VERSION) {
        fail("LibRaw 库与头文件的完整版本不一致");
    }
    constexpr unsigned filters = 0xB4B4B4B4u;

    const int redCode = referenceSrgb(1.f);
    const int greenCode = referenceSrgb(0.5f);
    const int blueCode = referenceSrgb(0.25f);
    if (redCode != 255) {
        fail("线性 1 的 sRGB 码值不是 255");
    }
    const auto flat = flatBayer(32, 24, filters, 1000, 500, 250, 500);
    const pickpick::win::bayerFrame flatFrame = makeFrame(flat, 32, 24, filters, 0, 0);
    pickpick::win::developedImage first;
    pickpick::win::developedImage second;
    pickpick::win::developBayerCpu(flatFrame, first);
    pickpick::win::developBayerCpu(flatFrame, second);
    if (first.width != 32 || first.height != 24 || first.sourceWidth != 32 || first.sourceHeight != 24) {
        fail("平坦 Bayer 的尺寸不是 32x24");
    }
    if (first.rgba != second.rgba) {
        fail("CPU 显影两次结果不一致");
    }
    expectFlat(first, redCode, greenCode, blueCode, "平坦 Bayer");

    std::vector<std::uint16_t> varied(static_cast<std::size_t>(48) * 36);
    for (int row = 0; row < 36; ++row) {
        for (int col = 0; col < 48; ++col) {
            varied[static_cast<std::size_t>(row) * 48 + static_cast<std::size_t>(col)] =
                static_cast<std::uint16_t>(80 + ((col * 17 + row * 13) % 800));
        }
    }
    const pickpick::win::bayerFrame turned = makeFrame(varied, 48, 36, filters, 6, 20);
    pickpick::win::developedImage turnedOnce;
    pickpick::win::developedImage turnedTwice;
    pickpick::win::developBayerCpu(turned, turnedOnce);
    pickpick::win::developBayerCpu(turned, turnedTwice);
    if (turnedOnce.sourceWidth != 36 || turnedOnce.sourceHeight != 48) {
        fail("方向 6 没有只交换一次宽高");
    }
    if (turnedOnce.width != 15 || turnedOnce.height != 20) {
        fail("长边 20 的目标尺寸不是 15x20");
    }
    if (turnedOnce.rgba != turnedTwice.rgba) {
        fail("带方向和缩放的 CPU 显影两次结果不一致");
    }

    const pickpick::win::bayerFrame upright = makeFrame(varied, 48, 36, filters, 0, 0);
    pickpick::win::developedImage uprightImage;
    pickpick::win::developBayerCpu(upright, uprightImage);
    pickpick::win::developedImage turnedFull;
    const pickpick::win::bayerFrame turnedFullFrame = makeFrame(varied, 48, 36, filters, 6, 0);
    pickpick::win::developBayerCpu(turnedFullFrame, turnedFull);
    bool orientationMatches = uprightImage.width == 48 && uprightImage.height == 36 && turnedFull.width == 36 && turnedFull.height == 48;
    for (int row = 0; orientationMatches && row < turnedFull.height; ++row) {
        for (int col = 0; col < turnedFull.width; ++col) {
            const int srcCol = row;
            const int srcRow = 36 - 1 - col;
            const std::uint8_t* from = uprightImage.rgba.data() +
                                       (static_cast<std::size_t>(srcRow) * static_cast<std::size_t>(uprightImage.width) + static_cast<std::size_t>(srcCol)) * 4;
            const std::uint8_t* to =
                turnedFull.rgba.data() + (static_cast<std::size_t>(row) * static_cast<std::size_t>(turnedFull.width) + static_cast<std::size_t>(col)) * 4;
            if (from[0] != to[0] || from[1] != to[1] || from[2] != to[2]) {
                orientationMatches = false;
                break;
            }
        }
    }
    if (!orientationMatches) {
        fail("EXIF 方向 6 的像素映射不正确");
    }

    if (pickpick::win::rawCudaRuntimePresent()) {
        pickpick::win::developedImage gpu;
        const pickpick::win::rawDeviceStatus status = pickpick::win::developBayerCuda(turned, gpu);
        if (status != pickpick::win::rawDeviceStatus::ok) {
            fail("CUDA 可用但显影失败");
        } else if (gpu.width != turnedOnce.width || gpu.height != turnedOnce.height) {
            fail("CUDA 与 CPU 的交付尺寸不一致");
        } else {
            const int worst = maxAbsDiff(turnedOnce, gpu);
            std::cout << "CUDA 最大绝对误差 " << worst << '\n';
            if (worst > 1) {
                fail("CUDA 与 CPU 的有效像素最大绝对误差超过 1");
            }
        }
    } else {
        std::cout << "CUDA 不可用，已跳过对照\n";
    }

    if (gFailures != 0) {
        std::cerr << "失败 " << gFailures << " 项\n";
        return 1;
    }
    std::cout << "全部通过\n";
    return 0;
}

#endif
