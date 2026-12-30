// version: 1.3
// author: wilbur
// decription: Windows JPEG 解码与方向缩放、RAW 内嵌预览与 pickpick-raw-cuda-v1，校验损坏扫描警告、CR2 预览帧与读头后峰值预算

#include "win_image_source.h"

#include "decode_permit.h"
#include "jpeg_decode_budget.h"
#include "jpeg_orientation.h"
#include "jpeg_warning.h"
#include "raw_develop.h"

#include <stdio.h>
#include <jpeglib.h>

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <utility>
#include <vector>

extern "C" int pickpick_wic_decode(const std::uint8_t* data, std::size_t size, std::uint8_t** outRgb, int* outWidth, int* outHeight,
                               int* outAlpha);
extern "C" void pickpick_wic_free(std::uint8_t* rgb);

namespace pickpick::win {
namespace {

struct jpegFailure : jpeg_error_mgr {
    jmp_buf jump;
    void (*previousEmit)(j_common_ptr, int);
    int damaged;
};

void jpegExit(j_common_ptr info) {
    auto* failure = reinterpret_cast<jpegFailure*>(info->err);
    longjmp(failure->jump, 1);
}

void jpegMessage(j_common_ptr info, int msgLevel) {
    auto* failure = reinterpret_cast<jpegFailure*>(info->err);
    const auto* decompress = reinterpret_cast<j_decompress_ptr>(info);
    if (msgLevel < 0 &&
        jpegWarningDamagesPixels(info->err->msg_code, decompress->input_scan_number > 0 ? 1 : 0)) {
        failure->damaged = 1;
    }
    if (failure->previousEmit != nullptr) {
        failure->previousEmit(info, msgLevel);
    }
}

std::unique_ptr<FILE, int (*)(FILE*)> openSource(const std::string& path) {
    if (path.empty()) {
        throw similarity::sourceError("无法读取此文件");
    }
    const int wideCount = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.data(), static_cast<int>(path.size()), nullptr, 0);
    if (wideCount <= 0) {
        throw similarity::sourceError("无法读取此文件");
    }
    std::wstring wide(static_cast<std::size_t>(wideCount), L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.data(), static_cast<int>(path.size()), wide.data(), wideCount);
    FILE* file = _wfopen(wide.c_str(), L"rb");
    if (file == nullptr) {
        throw similarity::sourceError("无法读取此文件");
    }
    return {file, std::fclose};
}

class sourceReader {
public:
    explicit sourceReader(const std::string& path) : file_(openSource(path)) {
        if (std::fseek(file_.get(), 0, SEEK_END) != 0) throw similarity::sourceError("无法读取此文件");
        const long length = std::ftell(file_.get());
        if (length < 0 || static_cast<std::uint64_t>(length) > decodeLimit) throw similarity::sourceError("无法读取此文件");
        size = static_cast<std::size_t>(length);
    }
    std::vector<std::uint8_t> read(std::uint64_t offset, std::size_t count) const {
        if (offset > size || count > size - offset || std::fseek(file_.get(), static_cast<long>(offset), SEEK_SET) != 0) {
            throw similarity::sourceError("无法读取此文件");
        }
        std::vector<std::uint8_t> bytes(count);
        if (count && std::fread(bytes.data(), 1, count, file_.get()) != count) throw similarity::sourceError("无法读取此文件");
        return bytes;
    }
    std::size_t size = 0;
private:
    std::unique_ptr<FILE, int (*)(FILE*)> file_;
};

bool endsWithFold(const std::string& path, const char* extension) {
    const std::size_t length = std::strlen(extension);
    if (path.size() < length) {
        return false;
    }
    for (std::size_t index = 0; index < length; ++index) {
        const unsigned char left = static_cast<unsigned char>(path[path.size() - length + index]);
        const unsigned char right = static_cast<unsigned char>(extension[index]);
        const unsigned char folded = left >= 'A' && left <= 'Z' ? static_cast<unsigned char>(left - 'A' + 'a') : left;
        if (folded != right) {
            return false;
        }
    }
    return true;
}

std::uint16_t read16(const std::uint8_t* bytes, bool little) {
    return little ? static_cast<std::uint16_t>(bytes[0] | (bytes[1] << 8))
                  : static_cast<std::uint16_t>((bytes[0] << 8) | bytes[1]);
}

std::uint32_t read32(const std::uint8_t* bytes, bool little) {
    return little ? static_cast<std::uint32_t>(bytes[0] | (bytes[1] << 8) | (bytes[2] << 16) | (bytes[3] << 24))
                  : static_cast<std::uint32_t>((bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3]);
}

struct directoryEntry {
    std::uint16_t tag = 0;
    std::uint16_t type = 0;
    std::uint64_t count = 0;
    std::uint64_t value = 0;
    std::uint64_t next = 0;
    bool hasNext = false;
};

std::optional<std::uint64_t> scalarValue(std::uint16_t type, const std::uint8_t* value, bool little) {
    if (type == 3) {
        return read16(value, little);
    }
    if (type == 4 || type == 7) {
        return read32(value, little);
    }
    return std::nullopt;
}

std::optional<std::vector<directoryEntry>> readDirectory(const sourceReader& file, std::uint64_t directory, bool little, bool needNext) {
    const auto size = file.size;
    if (directory < 8 || directory > size || size - directory < 2) {
        return std::nullopt;
    }
    const int count = read16(file.read(directory, 2).data(), little);
    if (count <= 0 || count > 4096) {
        return std::nullopt;
    }
    const std::size_t body = static_cast<std::size_t>(count) * 12;
    const std::size_t tail = needNext ? 4 : 0;
    if (size - directory < 2 + body + tail) {
        return std::nullopt;
    }
    std::vector<directoryEntry> entries;
    entries.reserve(static_cast<std::size_t>(count));
    const auto bytes = file.read(directory + 2, body + tail);
    const std::uint8_t* cursor = bytes.data();
    for (int index = 0; index < count; ++index) {
        const std::uint8_t* entry = cursor + static_cast<std::size_t>(index) * 12;
        const auto value = scalarValue(read16(entry + 2, little), entry + 8, little);
        if (!value) {
            continue;
        }
        directoryEntry item;
        item.tag = read16(entry, little);
        item.type = read16(entry + 2, little);
        item.count = read32(entry + 4, little);
        item.value = *value;
        entries.push_back(item);
    }
    if (!entries.empty()) {
        entries.front().hasNext = needNext;
        entries.front().next = needNext ? read32(cursor + body, little) : 0;
    } else if (needNext) {
        directoryEntry marker;
        marker.hasNext = true;
        marker.next = read32(cursor + body, little);
        entries.push_back(marker);
    }
    return entries;
}

struct previewSegment {
    std::uint64_t offset = 0;
    std::uint64_t length = 0;
    int orientation = 1;
};

bool inside(std::uint64_t offset, std::uint64_t length, std::size_t size) {
    return length > 0 && offset <= size && length <= size - offset;
}

std::optional<previewSegment> locateRw2(const sourceReader& file, std::uint64_t directory, bool little) {
    const auto entries = readDirectory(file, directory, little, false);
    if (!entries) {
        return std::nullopt;
    }
    std::optional<previewSegment> found;
    int orientation = 1;
    for (const directoryEntry& entry : *entries) {
        if (entry.tag == 0x002E && entry.type == 7 && entry.count > 4) {
            previewSegment segment;
            segment.offset = entry.value;
            segment.length = entry.count;
            found = segment;
        } else if (entry.tag == 0x0112 && entry.type == 3 && entry.count == 1 && entry.value >= 1 && entry.value <= 8) {
            orientation = static_cast<int>(entry.value);
        }
    }
    if (!found || !inside(found->offset, found->length, file.size)) {
        return std::nullopt;
    }
    found->orientation = orientation;
    return found;
}

struct jpegFrameInfo {
    int frameType = 0;
    int precision = 0;
    int width = 0;
    int height = 0;
    int components = 0;
};

bool standardJpegFrame(int marker) {
    return marker == 0xC0 || marker == 0xC1 || marker == 0xC2 || marker == 0xC9 || marker == 0xCA;
}

std::optional<jpegFrameInfo> inspectJpegFrame(const sourceReader& file, std::uint64_t offset, std::uint64_t length) {
    if (!inside(offset, length, file.size) || length < 4) {
        return std::nullopt;
    }
    // 单次读取有界 JPEG 头，避免损坏候选逐字节 fseek/read。
    const std::uint64_t jpegHeaderWindow = 1024ull * 1024;
    const std::uint64_t window = std::min<std::uint64_t>(length, jpegHeaderWindow);
    const auto bytes = file.read(offset, static_cast<std::size_t>(window));
    if (bytes[0] != 0xFF || bytes[1] != 0xD8) {
        return std::nullopt;
    }
    std::size_t cursor = 2;
    for (int step = 0; step < 4096 && cursor < bytes.size(); ++step) {
        if (bytes[cursor] != 0xFF) {
            return std::nullopt;
        }
        ++cursor;
        std::uint8_t marker = 0;
        while (true) {
            if (cursor >= bytes.size()) {
                return std::nullopt;
            }
            marker = bytes[cursor++];
            if (marker != 0xFF) {
                break;
            }
        }
        if (marker == 0xD8) {
            continue;
        }
        if (marker == 0xD9 || marker == 0xDA) {
            return std::nullopt;
        }
        if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
            continue;
        }
        if (cursor + 2 > bytes.size()) {
            return std::nullopt;
        }
        const std::size_t segment = (static_cast<std::size_t>(bytes[cursor]) << 8) | bytes[cursor + 1];
        if (segment < 2 || cursor + segment > bytes.size()) {
            return std::nullopt;
        }
        if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2 || marker == 0xC3 || marker == 0xC5 || marker == 0xC6 ||
            marker == 0xC7 || marker == 0xC9 || marker == 0xCA || marker == 0xCB || marker == 0xCD || marker == 0xCE ||
            marker == 0xCF) {
            if (!standardJpegFrame(marker) || segment < 8) {
                return std::nullopt;
            }
            const int precision = bytes[cursor + 2];
            const int height = (static_cast<int>(bytes[cursor + 3]) << 8) | bytes[cursor + 4];
            const int width = (static_cast<int>(bytes[cursor + 5]) << 8) | bytes[cursor + 6];
            const int components = bytes[cursor + 7];
            if (precision != 8 || width <= 0 || height <= 0 || components <= 0 ||
                segment < static_cast<std::size_t>(8) + static_cast<std::size_t>(components) * 3) {
                return std::nullopt;
            }
            return jpegFrameInfo{marker, precision, width, height, components};
        }
        cursor += segment;
    }
    return std::nullopt;
}

struct locatedPreview {
    previewSegment segment;
    std::uint64_t pixels = 0;
    int longEdge = 0;
};

std::vector<previewSegment> locateCr2(const sourceReader& file, std::uint64_t directory, bool little, std::uint64_t rawIfd) {
    const auto size = file.size;
    std::vector<locatedPreview> candidates;
    std::uint64_t cursor = directory;
    std::uint64_t previous = 0;
    for (int depth = 0; depth < 8 && cursor >= 8 && cursor != previous; ++depth) {
        previous = cursor;
        const auto entries = readDirectory(file, cursor, little, true);
        if (!entries || entries->empty()) {
            break;
        }
        const bool rawDirectory = rawIfd != 0 && cursor == rawIfd;
        if (!rawDirectory) {
            int compression = 0;
            int orientation = 1;
            std::optional<std::uint64_t> interchangeOffset;
            std::optional<std::uint64_t> interchangeLength;
            std::optional<std::uint64_t> stripOffset;
            std::optional<std::uint64_t> stripLength;
            for (const directoryEntry& entry : *entries) {
                if (entry.tag == 0 && entry.hasNext) {
                    continue;
                }
                if (entry.tag == 0x0103 && entry.type == 3 && entry.count == 1) {
                    compression = static_cast<int>(entry.value);
                } else if (entry.tag == 0x0111 && entry.count == 1 && (entry.type == 3 || entry.type == 4)) {
                    stripOffset = entry.value;
                } else if (entry.tag == 0x0117 && entry.count == 1 && (entry.type == 3 || entry.type == 4)) {
                    stripLength = entry.value;
                } else if (entry.tag == 0x0112 && entry.type == 3 && entry.count == 1 && entry.value >= 1 && entry.value <= 8) {
                    orientation = static_cast<int>(entry.value);
                } else if (entry.tag == 0x0201 && entry.type == 4 && entry.count == 1) {
                    interchangeOffset = entry.value;
                } else if (entry.tag == 0x0202 && entry.type == 4 && entry.count == 1) {
                    interchangeLength = entry.value;
                }
            }
            const auto addCandidate = [&](std::uint64_t offset, std::uint64_t length) {
                if (!inside(offset, length, size)) {
                    return;
                }
                const auto frame = inspectJpegFrame(file, offset, length);
                if (!frame) {
                    return;
                }
                for (const locatedPreview& existing : candidates) {
                    if (existing.segment.offset == offset && existing.segment.length == length) {
                        return;
                    }
                }
                const std::uint64_t pixels =
                    static_cast<std::uint64_t>(frame->width) * static_cast<std::uint64_t>(frame->height);
                candidates.push_back(locatedPreview{previewSegment{offset, length, orientation}, pixels,
                                                     std::max(frame->width, frame->height)});
            };
            if (interchangeOffset && interchangeLength) {
                addCandidate(*interchangeOffset, *interchangeLength);
            }
            if ((compression == 6 || compression == 7) && stripOffset && stripLength) {
                addCandidate(*stripOffset, *stripLength);
            }
        }
        cursor = entries->front().hasNext ? entries->front().next : 0;
    }
    std::stable_sort(candidates.begin(), candidates.end(), [](const locatedPreview& left, const locatedPreview& right) {
        if (left.longEdge != right.longEdge) {
            return left.longEdge > right.longEdge;
        }
        if (left.pixels != right.pixels) {
            return left.pixels > right.pixels;
        }
        return left.segment.length > right.segment.length;
    });
    std::vector<previewSegment> result;
    result.reserve(candidates.size());
    for (const locatedPreview& candidate : candidates) {
        result.push_back(candidate.segment);
    }
    return result;
}

std::vector<previewSegment> locateRawPreviews(const sourceReader& file) {
    if (file.size < 16) {
        return {};
    }
    const auto bytes = file.read(0, 16);
    const bool little = bytes[0] == 0x49 && bytes[1] == 0x49;
    const bool big = bytes[0] == 0x4D && bytes[1] == 0x4D;
    if (!little && !big) {
        return {};
    }
    const std::uint16_t magic = read16(bytes.data() + 2, little);
    const std::uint64_t directory = read32(bytes.data() + 4, little);
    if (magic == 0x0055) {
        const auto rw2 = locateRw2(file, directory, little);
        if (!rw2) {
            return {};
        }
        return std::vector<previewSegment>{*rw2};
    }
    if (magic == 42 && bytes[8] == 0x43 && bytes[9] == 0x52 && bytes[10] == 0x02) {
        const std::uint64_t rawIfd = read32(bytes.data() + 12, little);
        return locateCr2(file, directory, little, rawIfd);
    }
    return {};
}

std::optional<int> jpegOrientation(const std::uint8_t* data, std::size_t size) {
    if (size < 4 || data[0] != 0xFF || data[1] != 0xD8) {
        return std::nullopt;
    }
    std::size_t cursor = 2;
    while (cursor + 4 < size) {
        if (data[cursor] != 0xFF) {
            break;
        }
        while (cursor < size && data[cursor] == 0xFF) {
            ++cursor;
        }
        if (cursor >= size) {
            return std::nullopt;
        }
        const std::uint8_t marker = data[cursor++];
        if (marker == 0xD8 || marker == 0xD9) {
            continue;
        }
        if (cursor + 1 >= size) {
            return std::nullopt;
        }
        const std::size_t segment = (static_cast<std::size_t>(data[cursor]) << 8) | data[cursor + 1];
        if (segment < 2 || cursor + segment > size) {
            return std::nullopt;
        }
        if (marker == 0xE1 && segment > 14 && std::memcmp(data + cursor + 2, "Exif\0\0", 6) == 0) {
            const std::uint8_t* tiff = data + cursor + 8;
            const std::size_t tiffSize = segment - 8;
            const bool little = tiffSize >= 8 && tiff[0] == 0x49 && tiff[1] == 0x49;
            const bool big = tiffSize >= 8 && tiff[0] == 0x4D && tiff[1] == 0x4D;
            if (!little && !big) {
                return std::nullopt;
            }
            const std::uint32_t offset = read32(tiff + 4, little);
            if (offset + 2 > tiffSize) {
                return std::nullopt;
            }
            const int count = read16(tiff + offset, little);
            if (count <= 0 || offset + 2 + static_cast<std::size_t>(count) * 12 > tiffSize) {
                return std::nullopt;
            }
            for (int index = 0; index < count; ++index) {
                const std::uint8_t* entry = tiff + offset + 2 + static_cast<std::size_t>(index) * 12;
                if (read16(entry, little) == 0x0112 && read16(entry + 2, little) == 3 && read32(entry + 4, little) == 1) {
                    const int orientation = read16(entry + 8, little);
                    return orientation >= 1 && orientation <= 8 ? std::optional<int>(orientation) : std::nullopt;
                }
            }
            return std::nullopt;
        }
        if (marker == 0xDA) {
            return std::nullopt;
        }
        cursor += segment;
    }
    return std::nullopt;
}

std::vector<std::uint8_t> orientRgb(std::vector<std::uint8_t> rgb, int& width, int& height, int orientation) {
    if (orientation <= 1 || orientation > 8) {
        return rgb;
    }
    if (jpegOrientationTransposes(orientation)) {
        std::vector<std::uint8_t> swapped(rgb.size());
        cv::Mat source(height, width, CV_8UC3, rgb.data());
        cv::Mat destination(width, height, CV_8UC3, swapped.data());
        cv::transpose(source, destination);
        std::swap(width, height);
        rgb.swap(swapped);
    }
    const bool flipX = jpegOrientationFlipsHorizontally(orientation) != 0;
    const bool flipY = jpegOrientationFlipsVertically(orientation) != 0;
    if (flipX || flipY) {
        cv::Mat pixels(height, width, CV_8UC3, rgb.data());
        const int flipCode = flipX ? (flipY ? -1 : 1) : 0;
        cv::flip(pixels, pixels, flipCode);
    }
    return rgb;
}

struct imageSize {
    int width = 0;
    int height = 0;
};

// 与 deliverRgb 共用同一目标尺寸公式，预算与真实分配保持一致。
imageSize deliverySize(int width, int height, int maxLongEdge) {
    if (maxLongEdge > 0 && std::max(width, height) > maxLongEdge) {
        const double scale = static_cast<double>(maxLongEdge) / static_cast<double>(std::max(width, height));
        return {std::max(1, static_cast<int>(std::lround(width * scale))),
                std::max(1, static_cast<int>(std::lround(height * scale)))};
    }
    return {width, height};
}

struct jpegDecodeState {
    jpeg_decompress_struct info{};
    jpegFailure failure{};
    std::vector<std::uint8_t> rgb;
    int width = 0;
    int height = 0;

    jpegDecodeState() = default;
    jpegDecodeState(const jpegDecodeState&) = delete;
    jpegDecodeState& operator=(const jpegDecodeState&) = delete;
    ~jpegDecodeState() { jpeg_destroy_decompress(&info); }
};

int decodeJpegCore(jpegDecodeState* state, const std::uint8_t* data, std::size_t size, std::uint64_t reserved,
                   int maxLongEdge, int effectiveOrientation) {
    if (setjmp(state->failure.jump) != 0) {
        return 1;
    }
    jpeg_decompress_struct* info = &state->info;
    jpeg_create_decompress(info);
    jpeg_mem_src(info, const_cast<unsigned char*>(data), static_cast<unsigned long>(size));
    jpeg_read_header(info, TRUE);
    if (state->failure.damaged != 0 || info->image_width == 0 || info->image_height == 0) {
        return 1;
    }
    const int imageWidth = static_cast<int>(info->image_width);
    const int imageHeight = static_cast<int>(info->image_height);
    int orientedWidth = imageWidth;
    int orientedHeight = imageHeight;
    if (jpegOrientationTransposes(effectiveOrientation)) {
        std::swap(orientedWidth, orientedHeight);
    }
    const imageSize target = deliverySize(orientedWidth, orientedHeight, maxLongEdge);
    const auto deliveredBytes = pickpickJpegBudgetMultiply(
        pickpickJpegBudgetMultiply(static_cast<std::uint64_t>(target.width), static_cast<std::uint64_t>(target.height)), 3);
    const auto required = pickpickJpegDecodePeakBytes(info, size, info->image_width, info->image_height, deliveredBytes,
                                                       effectiveOrientation, 0);
    if (required > reserved) {
        return required > decodeLimit ? 3 : 2;
    }
    info->out_color_space = JCS_RGB;
    jpeg_start_decompress(info);
    if (state->failure.damaged != 0) {
        return 1;
    }
    const int width = static_cast<int>(info->output_width);
    const int height = static_cast<int>(info->output_height);
    if (width <= 0 || height <= 0 || info->output_components != 3) {
        return 1;
    }
    state->rgb.resize(static_cast<std::size_t>(width) * static_cast<std::size_t>(height) * 3);
    state->width = width;
    state->height = height;
    while (info->output_scanline < info->output_height) {
        std::uint8_t* row = state->rgb.data() + static_cast<std::size_t>(info->output_scanline) * static_cast<std::size_t>(width) * 3;
        if (jpeg_read_scanlines(info, &row, 1) == 0 || state->failure.damaged != 0) {
            return 1;
        }
    }
    jpeg_finish_decompress(info);
    if (state->failure.damaged != 0) {
        return 1;
    }
    return 0;
}

std::vector<std::uint8_t> decodeJpeg(const std::uint8_t* data, std::size_t size, int& width, int& height,
                                     std::optional<int>& orientation, std::uint64_t reserved, int maxLongEdge,
                                     int fallbackOrientation) {
    if (size < 4 || data[0] != 0xFF || data[1] != 0xD8) {
        throw similarity::sourceError("无法解码 JPEG");
    }
    orientation = jpegOrientation(data, size);
    jpegDecodeState state;
    state.info.err = jpeg_std_error(&state.failure);
    state.failure.error_exit = jpegExit;
    state.failure.previousEmit = state.failure.emit_message;
    state.failure.emit_message = jpegMessage;
    const int status = decodeJpegCore(&state, data, size, reserved, maxLongEdge,
                                      orientation.value_or(fallbackOrientation));
    if (status == 2) {
        return {};
    }
    if (status == 3) {
        throw similarity::sourceError("JPEG 解码超过 1280 MiB 在途额度");
    }
    if (status != 0) {
        throw similarity::sourceError("无法解码 JPEG");
    }
    width = state.width;
    height = state.height;
    return std::move(state.rgb);
}

similarity::pixelBuffer deliverRgb(std::vector<std::uint8_t> rgb, int fullWidth, int fullHeight, int maxLongEdge, int& sourceWidth,
                                   int& sourceHeight) {
    sourceWidth = fullWidth;
    sourceHeight = fullHeight;
    int width = fullWidth;
    int height = fullHeight;
    if (maxLongEdge > 0 && std::max(width, height) > maxLongEdge) {
        const imageSize target = deliverySize(width, height, maxLongEdge);
        const int nextWidth = target.width;
        const int nextHeight = target.height;
        cv::Mat source(height, width, CV_8UC3, rgb.data());
        std::vector<std::uint8_t> resized(static_cast<std::size_t>(nextWidth) * nextHeight * 3);
        cv::Mat scaled(nextHeight, nextWidth, CV_8UC3, resized.data());
        cv::resize(source, scaled, scaled.size(), 0, 0, cv::INTER_AREA);
        rgb = std::move(resized);
        width = nextWidth;
        height = nextHeight;
    }
    auto storage = std::make_shared<std::vector<std::uint8_t>>(std::move(rgb));
    similarity::pixelBuffer buffer;
    buffer.storage = std::shared_ptr<const void>(storage, storage->data());
    buffer.data = storage->data();
    buffer.width = width;
    buffer.height = height;
    buffer.rowBytes = width * 3;
    buffer.format = similarity::pixelFormat::rgb8;
    return buffer;
}

similarity::pixelBuffer fetchJpeg(const sourceReader& input, previewSegment segment, int maxLongEdge,
                                  int& sourceWidth, int& sourceHeight) {
    // 大图先释放普通额度再独占解码，避免多个线程各持有部分额度并相互等待。
    for (const auto reserved : {decodeLimit / decodeSlots, decodeLimit}) {
        if (segment.length > reserved) continue;
        const decodePermit permit(reserved);
        const auto bytes = input.read(segment.offset, segment.length);
        int width = 0;
        int height = 0;
        std::optional<int> orientation;
        auto rgb = decodeJpeg(bytes.data(), bytes.size(), width, height, orientation, reserved, maxLongEdge, segment.orientation);
        if (rgb.empty()) continue;
        rgb = orientRgb(std::move(rgb), width, height, orientation.value_or(segment.orientation));
        return deliverRgb(std::move(rgb), width, height, maxLongEdge, sourceWidth, sourceHeight);
    }
    throw similarity::sourceError("JPEG 解码超过 1280 MiB 在途额度");
}

bool isStillPath(const std::string& path) {
    return endsWithFold(path, ".png") || endsWithFold(path, ".webp") || endsWithFold(path, ".avif") || endsWithFold(path, ".heic") ||
           endsWithFold(path, ".heif");
}

const similarity::sourceFile* jpegFile(const similarity::photoAsset& asset) {
    for (const similarity::sourceFile& file : asset.files) {
        if (!file.raw && (endsWithFold(file.path, ".jpg") || endsWithFold(file.path, ".jpeg"))) {
            return &file;
        }
    }
    return nullptr;
}

const similarity::sourceFile* stillFile(const similarity::photoAsset& asset) {
    for (const similarity::sourceFile& file : asset.files) {
        if (!file.raw && isStillPath(file.path)) {
            return &file;
        }
    }
    return nullptr;
}

std::vector<std::uint8_t> decodeStill(const std::uint8_t* data, std::size_t size, int& width, int& height) {
    std::uint8_t* rgb = nullptr;
    int alpha = 0;
    const int code = pickpick_wic_decode(data, size, &rgb, &width, &height, &alpha);
    if (code == 2) {
        throw similarity::sourceError("此电脑不能解码这种图片");
    }
    if (code != 0 || rgb == nullptr || width <= 0 || height <= 0) {
        throw similarity::sourceError("无法解码图片");
    }
    std::vector<std::uint8_t> owned(rgb, rgb + static_cast<std::size_t>(width) * static_cast<std::size_t>(height) * 3);
    pickpick_wic_free(rgb);
    return owned;
}

const similarity::sourceFile* rawFile(const similarity::photoAsset& asset) {
    for (const similarity::sourceFile& file : asset.files) {
        if (file.raw && (endsWithFold(file.path, ".rw2") || endsWithFold(file.path, ".cr2"))) {
            return &file;
        }
    }
    return nullptr;
}

std::optional<std::string> candidateMode() {
    const DWORD length = GetEnvironmentVariableA("PICKPICK_CANDIDATE", nullptr, 0);
    if (length == 0) {
        return std::nullopt;
    }
    std::string value(length, '\0');
    GetEnvironmentVariableA("PICKPICK_CANDIDATE", value.data(), length);
    value.resize(length - 1);
    return value;
}

}  // namespace

similarity::analysisConfig coreDefaultConfig() {
    similarity::analysisConfig config;
    config.execution.featureThreads = 8;
    config.execution.pairThreads = 6;
    config.retrieval.mode = similarity::retrievalMode::hybrid;
    const std::optional<std::string> requested = candidateMode();
    if (!requested) {
        return config;
    }
    if (*requested == "full") {
        config.retrieval.mode = similarity::retrievalMode::full;
    } else if (*requested == "timeLayout") {
        config.retrieval.mode = similarity::retrievalMode::timeLayout;
    } else if (*requested == "hybrid") {
        config.retrieval.mode = similarity::retrievalMode::hybrid;
    } else {
        throw std::invalid_argument("PICKPICK_CANDIDATE 只能是 full、timeLayout 或 hybrid");
    }
    return config;
}

std::vector<std::uint8_t> encodeRgbJpeg(const std::uint8_t* rgb, int width, int height, int quality) {
    jpeg_compress_struct info{};
    jpegFailure failure{};
    info.err = jpeg_std_error(&failure);
    failure.error_exit = jpegExit;
    unsigned char* output = nullptr;
    unsigned long outputSize = 0;
    if (setjmp(failure.jump) != 0) {
        if (output != nullptr) {
            free(output);
        }
        jpeg_destroy_compress(&info);
        throw std::runtime_error("无法编码 JPEG");
    }
    jpeg_create_compress(&info);
    jpeg_mem_dest(&info, &output, &outputSize);
    info.image_width = static_cast<JDIMENSION>(width);
    info.image_height = static_cast<JDIMENSION>(height);
    info.input_components = 3;
    info.in_color_space = JCS_RGB;
    jpeg_set_defaults(&info);
    jpeg_set_quality(&info, quality, TRUE);
    jpeg_start_compress(&info, TRUE);
    while (info.next_scanline < info.image_height) {
        JSAMPROW row = const_cast<JSAMPROW>(rgb + static_cast<std::size_t>(info.next_scanline) * static_cast<std::size_t>(width) * 3);
        jpeg_write_scanlines(&info, &row, 1);
    }
    jpeg_finish_compress(&info);
    jpeg_destroy_compress(&info);
    std::vector<std::uint8_t> bytes(output, output + outputSize);
    free(output);
    return bytes;
}

std::string winImageSource::configError() const {
    std::lock_guard<std::mutex> lock(configMutex);
    return configErrorText;
}

void winImageSource::recordConfigError(const std::string& message) {
    std::lock_guard<std::mutex> lock(configMutex);
    if (configErrorText.empty()) {
        configErrorText = message;
    }
}

bool winImageSource::supports(const similarity::photoAsset& asset, similarity::sourceKind kind) const {
    if (kind == similarity::sourceKind::jpeg) {
        return jpegFile(asset) != nullptr || stillFile(asset) != nullptr;
    }
    if (kind == similarity::sourceKind::rawPreview) {
        const similarity::sourceFile* file = rawFile(asset);
        if (file == nullptr) {
            return false;
        }
        try {
            return !locateRawPreviews(sourceReader(file->path)).empty();
        } catch (const similarity::sourceError&) {
            return false;
        }
    }
    if (kind == similarity::sourceKind::rawDecode) {
        return rawFile(asset) != nullptr;
    }
    return false;
}

similarity::pixelBuffer winImageSource::fetch(const similarity::photoAsset& asset, similarity::sourceKind kind, int maxLongEdge,
                                              int& sourceWidth, int& sourceHeight) {
    if (kind == similarity::sourceKind::jpeg || kind == similarity::sourceKind::rawPreview) {
        const bool preview = kind == similarity::sourceKind::rawPreview;
        const auto* file = preview ? rawFile(asset) : jpegFile(asset);
        const bool still = !preview && !file;
        if (still) file = stillFile(asset);
        if (!file) throw similarity::sourceError("来源不存在");
        const sourceReader input(file->path);
        int width = 0;
        int height = 0;
        if (still) {
            const decodePermit permit(decodeLimit);
            const auto bytes = input.read(0, input.size);
            auto rgb = decodeStill(bytes.data(), bytes.size(), width, height);
            return deliverRgb(std::move(rgb), width, height, maxLongEdge, sourceWidth, sourceHeight);
        }
        if (preview) {
            const auto embedded = locateRawPreviews(input);
            if (embedded.empty()) {
                throw similarity::sourceError("无法定位 RAW 内嵌预览");
            }
            std::string firstReason;
            for (const previewSegment& candidate : embedded) {
                try {
                    return fetchJpeg(input, candidate, maxLongEdge, sourceWidth, sourceHeight);
                } catch (const similarity::sourceError& error) {
                    if (firstReason.empty()) {
                        firstReason = error.what();
                    }
                }
            }
            throw similarity::sourceError(firstReason.empty() ? "无法解码 JPEG" : firstReason);
        }
        return fetchJpeg(input, previewSegment{0, input.size, 1}, maxLongEdge, sourceWidth, sourceHeight);
    }
    if (kind == similarity::sourceKind::rawDecode) {
        const similarity::sourceFile* file = rawFile(asset);
        if (file == nullptr) {
            throw similarity::sourceError("来源不存在");
        }
        try {
            const decodePermit permit(decodeLimit);
            developedImage developed = developRawFile(file->path, maxLongEdge);
            if (developed.rgba.empty() || developed.width <= 0 || developed.height <= 0) {
                throw similarity::sourceError("无法显影此 RAW 原图");
            }
            sourceWidth = developed.sourceWidth;
            sourceHeight = developed.sourceHeight;
            auto storage = std::make_shared<std::vector<std::uint8_t>>(std::move(developed.rgba));
            similarity::pixelBuffer buffer;
            buffer.storage = std::shared_ptr<const void>(storage, storage->data());
            buffer.data = storage->data();
            buffer.width = developed.width;
            buffer.height = developed.height;
            buffer.rowBytes = developed.width * 4;
            buffer.format = similarity::pixelFormat::rgbx8;
            return buffer;
        } catch (const rawConfigFailure& error) {
            recordConfigError(error.what());
            throw;
        }
    }
    throw similarity::sourceError("来源不存在");
}

}  // namespace pickpick::win
