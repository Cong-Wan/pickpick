// version: 1.0
// author: wilbur
// decription: 用 exiv2 读主 IFD 的拍摄时间，丢掉 RAW 预览 JPEG

// 只读主 IFD。RW2 走 Rw2Parser::decode，不调用 Rw2Image::readMetadata。
// 后者会把预览 JPEG 里尚未出现的标签补进主元数据，拍摄时间不能走那条路。
// 缩略图 IFD 的键在 Thumbnail 组，这里不取。

#define NOMINMAX
#include <windows.h>
#include <exiv2/cr2image.hpp>
#include <exiv2/error.hpp>
#include <exiv2/exif.hpp>
#include <exiv2/exv_conf.h>
#include <exiv2/image.hpp>
#include <exiv2/rw2image.hpp>
#include <exiv2/tiffimage.hpp>

#include <cstring>
#include <string>
#include <string_view>

namespace {

#ifndef EXV_HAVE_XMP_TOOLKIT
// 本构建只取 EXIF 时间和尺寸，未链接 XMP 工具包。保留其他格式和文件损坏诊断。
void reportExif(int level, const char* message) {
    if (level == Exiv2::LogMsg::warn && message) {
        const std::string_view text(message);
        if (text == "XMP toolkit support not compiled in.\n" || text == "Failed to decode XMP metadata.\n") return;
    }
    Exiv2::LogMsg::defaultHandler(level, message);
}
#endif

constexpr int kKindJpeg = 1;
constexpr int kKindRaw = 2;

struct ExifText {
    char original[32];
    char originalSub[16];
    char originalOffset[16];
    char digitized[32];
    char digitizedSub[16];
    char digitizedOffset[16];
    char tiff[32];
    char tiffSub[16];
    char tiffOffset[16];
    uint32_t width;
    uint32_t height;
};

void copyText(char* dest, size_t capacity, const std::string& text) {
    if (capacity == 0) {
        return;
    }
    const size_t count = text.size() < capacity ? text.size() : capacity - 1;
    if (count > 0) {
        std::memcpy(dest, text.data(), count);
    }
    dest[count] = '\0';
}

bool lookup(const Exiv2::ExifData& exif, const char* key, std::string& out) {
    try {
        const Exiv2::ExifKey exifKey(key);
        const auto it = exif.findKey(exifKey);
        if (it == exif.end()) {
            return false;
        }
        if (std::string(it->groupName()) == "Thumbnail") {
            return false;
        }
        out = it->toString();
        return !out.empty();
    } catch (...) {
        return false;
    }
}

template <size_t Count>
void firstOf(const Exiv2::ExifData& exif, const char* const (&keys)[Count], char* dest, size_t capacity) {
    std::string value;
    for (const char* key : keys) {
        if (lookup(exif, key, value)) {
            copyText(dest, capacity, value);
            return;
        }
    }
}

void fill(const Exiv2::ExifData& exif, ExifText* out) {
    firstOf(exif, {"Exif.Photo.DateTimeOriginal", "Exif.Image.DateTimeOriginal"}, out->original,
            sizeof(out->original));
    firstOf(exif, {"Exif.Photo.SubSecTimeOriginal"}, out->originalSub, sizeof(out->originalSub));
    firstOf(exif, {"Exif.Photo.OffsetTimeOriginal"}, out->originalOffset, sizeof(out->originalOffset));
    firstOf(exif, {"Exif.Photo.DateTimeDigitized", "Exif.Image.DateTimeDigitized"}, out->digitized,
            sizeof(out->digitized));
    firstOf(exif, {"Exif.Photo.SubSecTimeDigitized"}, out->digitizedSub, sizeof(out->digitizedSub));
    firstOf(exif, {"Exif.Photo.OffsetTimeDigitized"}, out->digitizedOffset, sizeof(out->digitizedOffset));
    firstOf(exif, {"Exif.Image.DateTime"}, out->tiff, sizeof(out->tiff));
    firstOf(exif, {"Exif.Photo.SubSecTime"}, out->tiffSub, sizeof(out->tiffSub));
    firstOf(exif, {"Exif.Photo.OffsetTime"}, out->tiffOffset, sizeof(out->tiffOffset));
}

bool extensionIs(const char* extension, const char* expected) {
    return extension != nullptr && std::strcmp(extension, expected) == 0;
}

bool readExif(const uint8_t* data, size_t size, int kind, const char* extension, Exiv2::ExifData& exif, ExifText* out) {
    Exiv2::IptcData iptc;
    Exiv2::XmpData xmp;
    if (kind == kKindRaw && extensionIs(extension, "rw2")) {
        Exiv2::Rw2Parser::decode(exif, iptc, xmp, data, size);
        return true;
    }
    if (kind == kKindRaw && extensionIs(extension, "cr2")) {
        Exiv2::Cr2Parser::decode(exif, iptc, xmp, data, size);
        return true;
    }
    if (kind == kKindRaw) {
        Exiv2::TiffParser::decode(exif, iptc, xmp, data, size);
        return true;
    }
    auto image = Exiv2::ImageFactory::open(data, size);
    if (!image) {
        return false;
    }
    image->readMetadata();
    out->width = image->pixelWidth();
    out->height = image->pixelHeight();
    exif = image->exifData();
    return true;
}

}  // namespace

extern "C" int pickpick_exif_read(
    const uint8_t* data, size_t size, int kind, const char* extension, ExifText* out) {
    if (data == nullptr || out == nullptr || size == 0) {
        return 0;
    }
#ifndef EXV_HAVE_XMP_TOOLKIT
    static const bool configured = (Exiv2::LogMsg::setHandler(reportExif), true);
    (void)configured;
#endif
    try {
        Exiv2::ExifData exif;
        if (!readExif(data, size, kind, extension, exif, out)) {
            return 0;
        }
        fill(exif, out);
        return 1;
    } catch (const Exiv2::Error&) {
        return 0;
    } catch (...) {
        return 0;
    }
}

extern "C" int pickpick_exif_read_file(
    HANDLE file, size_t size, int kind, const char* extension, ExifText* out) {
    HANDLE mapping = CreateFileMappingW(file, nullptr, PAGE_READONLY, 0, 0, nullptr);
    if (!mapping) return -1;
    const auto* bytes = static_cast<const uint8_t*>(MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, size));
    CloseHandle(mapping);
    if (!bytes) return -1;

    // 移动介质离线可能在访问映射页时出错，回到原句柄的显式读取路径。
    int result = -1;
    __try {
        result = pickpick_exif_read(bytes, size, kind, extension, out);
    } __except (GetExceptionCode() == EXCEPTION_IN_PAGE_ERROR ? EXCEPTION_EXECUTE_HANDLER : EXCEPTION_CONTINUE_SEARCH) {
        result = -1;
    }
    UnmapViewOfFile(bytes);
    return result;
}
