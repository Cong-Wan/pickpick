// version: 1.0
// author: wilbur
// decription: 逻辑照片、源文件与拍摄时间的数据契约

#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace pickpick::similarity {

using PhotoId = std::string;

// 图像来源：JPG、RAW 内嵌预览、RAW 解码
enum class sourceKind : std::uint8_t { jpeg, rawPreview, rawDecode };

// 拍摄时间的取值来源，按可靠性从高到低排列
enum class timeSource : std::uint8_t { rawCapture, jpegCapture, otherMetadata, fileModified, missing };

struct sourceFile {
    std::string path;
    bool raw = false;
    std::uint64_t byteSize = 0;
    // 平台提供的内容版本，文件内容变化时改变；用于特征缓存键
    std::uint64_t contentVersion = 0;
    // 逐字节摘要；非空且相同表示两个文件逐字节确认相同
    std::string contentDigest;
    // 方向校正前的像素尺寸，0 表示未知
    int pixelWidth = 0;
    int pixelHeight = 0;
    // EXIF 方向，1 到 8；0 表示未知
    int exifOrientation = 1;
};

// 年月日时分秒为拍摄地墙上时间。hasUtcOffset 为真时，墙上时间与偏移一致。
struct captureTime {
    timeSource source = timeSource::missing;
    int year = 0;
    int month = 0;
    int day = 0;
    int hour = 0;
    int minute = 0;
    int second = 0;
    int nanosecond = 0;
    bool hasUtcOffset = false;
    int utcOffsetMinutes = 0;

    bool hasDate() const { return year > 0 && month > 0 && day > 0; }
};

// 一张逻辑照片。同一文件夹内配对的 JPG 与 RAW 共用一个 ID。
struct photoAsset {
    PhotoId id;
    // 图库标识，参与分组 ID 的生成
    std::string libraryId;
    std::vector<sourceFile> files;
    captureTime captured;
};

}  // namespace pickpick::similarity
