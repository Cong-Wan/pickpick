// version: 1.0
// author: wilbur
// decription: 桥接链接检查程序，核对核心版本与配置指纹，并在真实照片上执行一次 analyze

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

#include "similarityCore/analysisConfig.h"
#include "similarityCore/imageSource.h"
#include "similarityCore/photoAsset.h"
#include "similarityCore/similarityAnalyzer.h"
#include "similarityCore/version.h"

namespace {

using pickpick::similarity::analysisConfig;
using pickpick::similarity::analysisProgress;
using pickpick::similarity::analysisRequest;
using pickpick::similarity::analysisResult;
using pickpick::similarity::captureTime;
using pickpick::similarity::imageSource;
using pickpick::similarity::photoAsset;
using pickpick::similarity::pixelBuffer;
using pickpick::similarity::pixelFormat;
using pickpick::similarity::sourceError;
using pickpick::similarity::sourceFile;
using pickpick::similarity::sourceKind;
using pickpick::similarity::timeSource;

class checkReport {
public:
    void fail(const std::string& reason) { reasons_.push_back(reason); }
    bool passed() const { return reasons_.empty(); }
    void print() const {
        for (const std::string& reason : reasons_) {
            std::printf("失败：%s\n", reason.c_str());
        }
    }

private:
    std::vector<std::string> reasons_;
};

struct options {
    std::string inputDirectory;
    std::size_t limit = 8;
};

void printUsage() {
    std::printf("用法：similarityLinkCheck [--input <只读目录>] [--limit <照片数>]\n");
    std::printf("  无 --input 时只核对核心版本、配置校验与指纹\n");
}

bool parseOptions(int argc, const char *argv[], options &parsed, std::string &failure) {
    for (int index = 1; index < argc; ++index) {
        const std::string argument = argv[index];
        if (argument == "--help") {
            printUsage();
            return false;
        }
        if (argument == "--input" && index + 1 < argc) {
            parsed.inputDirectory = argv[++index];
            continue;
        }
        if (argument == "--limit" && index + 1 < argc) {
            const long long value = std::atoll(argv[++index]);
            if (value <= 0) {
                failure = "--limit 需要正整数";
                return false;
            }
            parsed.limit = static_cast<std::size_t>(value);
            continue;
        }
        failure = "未知参数 " + argument;
        return false;
    }
    return true;
}

analysisConfig formalConfig() {
    analysisConfig config;
    config.execution.featureThreads = 2;
    config.execution.pairThreads = 2;
    return config;
}

const sourceFile *plainFile(const photoAsset &asset) {
    for (const sourceFile &file : asset.files) {
        if (!file.raw) {
            return &file;
        }
    }
    return nullptr;
}

class linkCheckImageSource final : public imageSource {
public:
    bool supports(const photoAsset &asset, sourceKind kind) const override {
        return kind == sourceKind::jpeg && plainFile(asset) != nullptr;
    }

    pixelBuffer fetch(const photoAsset &asset, sourceKind kind, int maxLongEdge, int &sourceWidth, int &sourceHeight) override {
        if (kind != sourceKind::jpeg) {
            throw sourceError("链接检查只提供普通图像来源");
        }
        const sourceFile *file = plainFile(asset);
        if (file == nullptr) {
            throw sourceError("照片没有普通图像来源");
        }
        if (maxLongEdge <= 0) {
            throw sourceError("目标长边无效");
        }

        pixelBuffer buffer;
        std::string failure;
        if (!decode(file->path, maxLongEdge, buffer, sourceWidth, sourceHeight, failure)) {
            throw sourceError(failure);
        }
        return buffer;
    }

private:
    static bool decode(const std::string &path, int maxLongEdge, pixelBuffer &buffer, int &sourceWidth, int &sourceHeight, std::string &failure) {
        @autoreleasepool {
            NSString *filePath = [NSString stringWithUTF8String:path.c_str()];
            if (filePath == nil) {
                failure = "路径不是合法 UTF-8：" + path;
                return false;
            }
            NSURL *url = [NSURL fileURLWithPath:filePath];
            CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
            if (source == NULL) {
                failure = "无法打开图像源 " + path;
                return false;
            }

            const size_t count = CGImageSourceGetCount(source);
            const size_t index = CGImageSourceGetPrimaryImageIndex(source);
            if (count == 0 || index >= count) {
                CFRelease(source);
                failure = "主图索引越界 " + path;
                return false;
            }

            NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
            const int pixelWidth = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] intValue];
            const int pixelHeight = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] intValue];
            const int orientation = [properties[(__bridge NSString *)kCGImagePropertyOrientation] intValue];
            const bool swapped = orientation >= 5 && orientation <= 8;
            const int effectiveWidth = swapped ? pixelHeight : pixelWidth;
            const int effectiveHeight = swapped ? pixelWidth : pixelHeight;
            if (effectiveWidth <= 0 || effectiveHeight <= 0) {
                CFRelease(source);
                failure = "无法确认有效尺寸 " + path;
                return false;
            }

            NSDictionary *thumbnailOptions = @{
                (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
                (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize : @(maxLongEdge),
                (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform : @YES,
                (__bridge NSString *)kCGImageSourceShouldCacheImmediately : @YES,
            };
            CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, index, (__bridge CFDictionaryRef)thumbnailOptions);
            CFRelease(source);
            if (image == NULL) {
                failure = "无法解码图像 " + path;
                return false;
            }

            const size_t width = CGImageGetWidth(image);
            const size_t height = CGImageGetHeight(image);
            if (width == 0 || height == 0 || width > static_cast<size_t>(maxLongEdge) || height > static_cast<size_t>(maxLongEdge)) {
                CGImageRelease(image);
                failure = "解码尺寸超出目标长边 " + path;
                return false;
            }

            CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            const CGBitmapInfo bitmapInfo = static_cast<CGBitmapInfo>(static_cast<uint32_t>(kCGImageAlphaNoneSkipLast) |
                                                                     static_cast<uint32_t>(kCGBitmapByteOrder32Big));
            CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, colorSpace, bitmapInfo);
            CGColorSpaceRelease(colorSpace);
            if (context == NULL) {
                CGImageRelease(image);
                failure = "无法创建 sRGB 位图上下文 " + path;
                return false;
            }

            const CGRect bounds = CGRectMake(0, 0, static_cast<CGFloat>(width), static_cast<CGFloat>(height));
            CGContextSetRGBFillColor(context, 0, 0, 0, 1);
            CGContextFillRect(context, bounds);
            CGContextDrawImage(context, bounds, image);
            CGImageRelease(image);

            const size_t rowBytes = CGBitmapContextGetBytesPerRow(context);
            const uint8_t *pixels = static_cast<const uint8_t *>(CGBitmapContextGetData(context));
            if (pixels == NULL || rowBytes < width * 4) {
                CGContextRelease(context);
                failure = "位图行字节不足 " + path;
                return false;
            }
            const size_t totalBytes = rowBytes * height;
            std::shared_ptr<void> storage(std::malloc(totalBytes), [](void *pointer) { std::free(pointer); });
            if (!storage) {
                CGContextRelease(context);
                failure = "像素缓冲分配失败 " + path;
                return false;
            }
            std::memcpy(storage.get(), pixels, totalBytes);
            CGContextRelease(context);

            buffer.storage = storage;
            buffer.data = static_cast<const uint8_t *>(storage.get());
            buffer.width = static_cast<int>(width);
            buffer.height = static_cast<int>(height);
            buffer.rowBytes = static_cast<int>(rowBytes);
            buffer.format = pixelFormat::rgbx8;
            sourceWidth = effectiveWidth;
            sourceHeight = effectiveHeight;
            return true;
        }
    }
};

bool parseExifDateTime(NSString *text, captureTime &captured) {
    if (text == nil) {
        return false;
    }
    int year = 0;
    int month = 0;
    int day = 0;
    int hour = 0;
    int minute = 0;
    int second = 0;
    if (std::sscanf(text.UTF8String, "%4d:%2d:%2d %2d:%2d:%2d", &year, &month, &day, &hour, &minute, &second) != 6) {
        return false;
    }
    if (month < 1 || month > 12 || day < 1 || day > 31 || hour < 0 || hour > 23 || minute < 0 || minute > 59 || second < 0 || second > 60) {
        return false;
    }
    captured.year = year;
    captured.month = month;
    captured.day = day;
    captured.hour = hour;
    captured.minute = minute;
    captured.second = second;
    return true;
}

int parseSubsecond(NSString *text) {
    if (text == nil) {
        return 0;
    }
    std::string digits;
    for (const char *cursor = text.UTF8String; *cursor != '\0'; ++cursor) {
        if (*cursor < '0' || *cursor > '9') {
            return 0;
        }
        digits.push_back(*cursor);
    }
    if (digits.empty()) {
        return 0;
    }
    digits.resize(9, '0');
    return std::atoi(digits.c_str());
}

bool parseOffset(NSString *text, int &minutes) {
    if (text == nil) {
        return false;
    }
    int hours = 0;
    int remainder = 0;
    char sign = '\0';
    if (std::sscanf(text.UTF8String, "%c%2d:%2d", &sign, &hours, &remainder) != 3) {
        return false;
    }
    if ((sign != '+' && sign != '-') || hours < 0 || hours > 14 || remainder < 0 || remainder > 59) {
        return false;
    }
    minutes = hours * 60 + remainder;
    if (sign == '-') {
        minutes = -minutes;
    }
    return true;
}

bool readMetadata(const std::string &path, sourceFile &file, captureTime &captured, std::string &failure) {
    @autoreleasepool {
        NSString *filePath = [NSString stringWithUTF8String:path.c_str()];
        if (filePath == nil) {
            failure = "路径不是合法 UTF-8：" + path;
            return false;
        }
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:filePath], NULL);
        if (source == NULL) {
            failure = "无法打开图像源 " + path;
            return false;
        }
        const size_t count = CGImageSourceGetCount(source);
        const size_t index = CGImageSourceGetPrimaryImageIndex(source);
        if (count == 0 || index >= count) {
            CFRelease(source);
            failure = "主图索引越界 " + path;
            return false;
        }
        NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
        CFRelease(source);

        file.pixelWidth = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] intValue];
        file.pixelHeight = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] intValue];
        file.exifOrientation = [properties[(__bridge NSString *)kCGImagePropertyOrientation] intValue];

        NSDictionary *exif = properties[(__bridge NSString *)kCGImagePropertyExifDictionary];
        captureTime parsed;
        if (parseExifDateTime(exif[(__bridge NSString *)kCGImagePropertyExifDateTimeOriginal], parsed)) {
            parsed.source = timeSource::jpegCapture;
            parsed.nanosecond = parseSubsecond(exif[(__bridge NSString *)kCGImagePropertyExifSubsecTimeOriginal]);
            int offsetMinutes = 0;
            if (parseOffset(exif[(__bridge NSString *)kCGImagePropertyExifOffsetTimeOriginal], offsetMinutes)) {
                parsed.hasUtcOffset = true;
                parsed.utcOffsetMinutes = offsetMinutes;
            }
            captured = parsed;
        } else {
            captured = captureTime{};
        }
        return true;
    }
}

std::string lowercasedExtension(NSString *name) {
    return [name.pathExtension.lowercaseString UTF8String];
}

std::string stemOf(NSString *name) {
    return [name.stringByDeletingPathExtension UTF8String];
}

bool isPlainImageExtension(const std::string &extension) {
    return extension == "jpg" || extension == "jpeg";
}

bool isRawExtension(const std::string &extension) {
    return extension == "rw2" || extension == "cr2";
}

bool collectPhotos(const options &parsed, std::vector<photoAsset> &photos, std::size_t &undatedCount, std::string &failure) {
    @autoreleasepool {
        NSString *directory = [NSString stringWithUTF8String:parsed.inputDirectory.c_str()];
        if (directory == nil) {
            failure = "输入目录不是合法 UTF-8";
            return false;
        }
        NSFileManager *manager = [NSFileManager defaultManager];
        NSError *error = nil;
        NSArray<NSString *> *names = [manager contentsOfDirectoryAtPath:directory error:&error];
        if (names == nil) {
            failure = std::string("无法列出目录：") + error.localizedDescription.UTF8String;
            return false;
        }
        NSArray<NSString *> *sorted = [names sortedArrayUsingSelector:@selector(localizedStandardCompare:)];

        std::map<std::string, std::string> rawByStem;
        NSMutableArray<NSString *> *plainNames = [NSMutableArray array];
        for (NSString *name in sorted) {
            const std::string extension = lowercasedExtension(name);
            NSString *full = [directory stringByAppendingPathComponent:name];
            BOOL isDirectory = NO;
            if (![manager fileExistsAtPath:full isDirectory:&isDirectory] || isDirectory) {
                continue;
            }
            if (isPlainImageExtension(extension)) {
                [plainNames addObject:name];
            } else if (isRawExtension(extension)) {
                rawByStem[stemOf(name)] = full.UTF8String;
            }
        }

        if (plainNames.count == 0) {
            failure = "目录内没有可用的 JPG/JPEG：" + parsed.inputDirectory;
            return false;
        }

        const std::string libraryId = parsed.inputDirectory;
        for (NSString *name in plainNames) {
            if (photos.size() >= parsed.limit) {
                break;
            }
            NSString *full = [directory stringByAppendingPathComponent:name];
            NSDictionary *attributes = [manager attributesOfItemAtPath:full error:&error];
            if (attributes == nil) {
                failure = std::string("无法读取文件属性：") + error.localizedDescription.UTF8String;
                return false;
            }

            photoAsset photo;
            photo.id = name.UTF8String;
            photo.libraryId = libraryId;

            sourceFile plain;
            plain.path = full.UTF8String;
            plain.raw = false;
            plain.byteSize = [attributes[NSFileSize] unsignedLongLongValue];
            if (!readMetadata(plain.path, plain, photo.captured, failure)) {
                return false;
            }
            photo.files.push_back(plain);
            if (photo.captured.source == timeSource::missing) {
                ++undatedCount;
            }

            const auto raw = rawByStem.find(stemOf(name));
            if (raw != rawByStem.end()) {
                NSDictionary *rawAttributes = [manager attributesOfItemAtPath:[NSString stringWithUTF8String:raw->second.c_str()] error:&error];
                if (rawAttributes == nil) {
                    failure = std::string("无法读取 RAW 文件属性：") + error.localizedDescription.UTF8String;
                    return false;
                }
                sourceFile paired;
                paired.path = raw->second;
                paired.raw = true;
                paired.byteSize = [rawAttributes[NSFileSize] unsignedLongLongValue];
                photo.files.push_back(paired);
            }

            photos.push_back(photo);
        }
        return true;
    }
}

void verifyResult(const analysisResult &result, const analysisConfig &config, const std::vector<photoAsset> &photos,
                  const analysisProgress &lastProgress, bool progressSeen, checkReport &report) {
    if (result.algorithmVersion != pickpick::similarity::kAlgorithmVersion) {
        report.fail("analyze 返回的算法版本 " + result.algorithmVersion + " 与 version.h 不一致");
    }
    if (result.featureFingerprint != pickpick::similarity::featureFingerprint(config)) {
        report.fail("analyze 返回的特征指纹与请求配置不一致");
    }
    if (result.evidenceFingerprint != pickpick::similarity::evidenceFingerprint(config)) {
        report.fail("analyze 返回的证据指纹与请求配置不一致");
    }
    if (result.configFingerprint != pickpick::similarity::configFingerprint(config)) {
        report.fail("analyze 返回的配置指纹与请求配置不一致");
    }
    if (!progressSeen) {
        report.fail("analyze 未回报进度");
    } else if (lastProgress.photosTotal != photos.size()) {
        report.fail("进度分母 " + std::to_string(lastProgress.photosTotal) + " 与提交照片数 " + std::to_string(photos.size()) + " 不一致");
    }

    std::map<std::string, int> memberSeen;
    std::map<std::string, int> summarySeen;
    std::size_t totalPhotos = 0;
    for (const auto &day : result.days) {
        const std::size_t dayPhotos = day.photos.size();
        totalPhotos += dayPhotos;
        if (day.dayKey.empty()) {
            if (!day.pairs.empty()) {
                report.fail("未知日期 " + std::to_string(dayPhotos) + " 张不应有照片对");
            }
        } else {
            const std::size_t expectedPairs = dayPhotos * (dayPhotos > 0 ? dayPhotos - 1 : 0) / 2;
            if (day.pairs.size() != expectedPairs) {
                report.fail("日期 " + day.dayKey + " 的照片对数 " + std::to_string(day.pairs.size()) + " 不等于 " + std::to_string(expectedPairs));
            }
        }
        for (const auto &summary : day.photos) {
            ++summarySeen[summary.photoId];
        }
        for (const auto &group : day.similarGroups) {
            if (group.members.size() < 2) {
                report.fail("相似组 " + group.groupId + " 成员不足两张");
            }
            for (const auto &member : group.members) {
                ++memberSeen[member];
            }
        }
        for (const auto &member : day.normalMembers) {
            ++memberSeen[member];
        }
        std::printf("日期 %s：照片 %zu，照片对 %zu，相似组 %zu，失败 %zu，回退 %zu\n", day.dayKey.c_str(), dayPhotos,
                    day.pairs.size(), day.similarGroups.size(), day.failures.size(), day.timeFallbackCount);
    }
    if (totalPhotos != photos.size()) {
        report.fail("结果照片数 " + std::to_string(totalPhotos) + " 与提交照片数 " + std::to_string(photos.size()) + " 不一致");
    }
    for (const auto &photo : photos) {
        const auto member = memberSeen.find(photo.id);
        if (member == memberSeen.end()) {
            report.fail("结果缺少照片 " + photo.id + " 的组成员归属");
        } else if (member->second != 1) {
            report.fail("照片 " + photo.id + " 在组成员中出现 " + std::to_string(member->second) + " 次");
        }
        const auto summary = summarySeen.find(photo.id);
        if (summary == summarySeen.end()) {
            report.fail("结果缺少照片 " + photo.id + " 的首次摘要");
        } else if (summary->second != 1) {
            report.fail("照片 " + photo.id + " 的首次摘要出现 " + std::to_string(summary->second) + " 次");
        }
    }
}

int run(const options &parsed) {
    checkReport report;

    std::printf("核心算法版本 %s，特征版本 %s\n", pickpick::similarity::kAlgorithmVersion, pickpick::similarity::kFeatureVersion);
    if (std::strlen(pickpick::similarity::kAlgorithmVersion) == 0 || std::strlen(pickpick::similarity::kFeatureVersion) == 0) {
        report.fail("version.h 的版本标识为空");
    }

    const analysisConfig config = formalConfig();
    try {
        config.validate();
    } catch (const std::invalid_argument &error) {
        report.fail(std::string("正式配置未通过校验：") + error.what());
    }
    std::printf("配置指纹：feature=%s evidence=%s config=%s\n", pickpick::similarity::featureFingerprint(config).c_str(),
                pickpick::similarity::evidenceFingerprint(config).c_str(), pickpick::similarity::configFingerprint(config).c_str());

    analysisConfig emptySourceOrder = config;
    emptySourceOrder.preprocess.sourceOrder.clear();
    bool rejected = false;
    try {
        emptySourceOrder.validate();
    } catch (const std::invalid_argument &error) {
        rejected = true;
        std::printf("清空 sourceOrder 按 std::invalid_argument 拒绝：%s\n", error.what());
    }
    if (!rejected) {
        report.fail("清空 sourceOrder 未被 validate 拒绝");
    }

    analysisRequest missingSource;
    missingSource.config = config;
    bool missingSourceRejected = false;
    try {
        pickpick::similarity::analyze(missingSource);
    } catch (const std::invalid_argument &error) {
        missingSourceRejected = true;
        std::printf("缺少图像来源按 std::invalid_argument 拒绝：%s\n", error.what());
    }
    if (!missingSourceRejected) {
        report.fail("缺少图像来源未被 analyze 拒绝");
    }

    if (!parsed.inputDirectory.empty()) {
        std::vector<photoAsset> photos;
        std::size_t undatedCount = 0;
        std::string failure;
        if (!collectPhotos(parsed, photos, undatedCount, failure)) {
            report.fail(failure);
        } else {
            std::printf("输入 %s：照片 %zu 张，其中 %zu 张没有 EXIF 拍摄时间\n", parsed.inputDirectory.c_str(), photos.size(), undatedCount);
            analysisRequest request;
            request.photos = photos;
            request.config = config;
            request.source = std::make_shared<linkCheckImageSource>();
            analysisProgress lastProgress;
            bool progressSeen = false;
            request.progress = [&](const analysisProgress &state) {
                progressSeen = true;
                lastProgress = state;
            };
            try {
                const analysisResult result = pickpick::similarity::analyze(request);
                verifyResult(result, config, photos, lastProgress, progressSeen, report);
            } catch (const std::exception &error) {
                report.fail(std::string("analyze 抛出异常：") + error.what());
            }
        }
    }

    if (!report.passed()) {
        report.print();
        return 1;
    }
    std::printf("链接检查通过\n");
    return 0;
}

}  // namespace

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        options parsed;
        std::string failure;
        if (!parseOptions(argc, argv, parsed, failure)) {
            if (!failure.empty()) {
                std::printf("失败：%s\n", failure.c_str());
                return 2;
            }
            return 0;
        }
        try {
            return run(parsed);
        } catch (const std::exception &error) {
            std::printf("失败：%s\n", error.what());
            return 1;
        }
    }
}
