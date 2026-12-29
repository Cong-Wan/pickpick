// version: 1.0
// author: wilbur
// decription: 文件夹扫描、EXIF 拍摄时间解析与文件摘要

#import <CommonCrypto/CommonDigest.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include "folderScanner.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <map>
#include <set>

namespace pickpick::eval {
namespace {

using pickpick::similarity::captureTime;
using pickpick::similarity::photoAsset;
using pickpick::similarity::sourceFile;
using pickpick::similarity::timeSource;

bool isJpegExtension(const std::string& extension) {
    return extension == "jpg" || extension == "jpeg";
}

bool isRawExtension(const std::string& extension) {
    static const std::set<std::string> kRawExtensions = {"rw2", "cr2", "cr3", "nef", "arw", "orf", "dng", "raf", "pef", "srw", "raw"};
    return kRawExtensions.count(extension) > 0;
}

std::string toStd(NSString* text) {
    if (text == nil) {
        return {};
    }
    const char* utf8 = [text UTF8String];
    return utf8 != nullptr ? std::string(utf8) : std::string();
}

std::string lowercasedExtension(NSURL* url) {
    return toStd([[url pathExtension] lowercaseString]);
}

struct exifTime {
    bool valid = false;
    captureTime time;
};

int parseFixedInt(const std::string& text, std::size_t offset, std::size_t length) {
    if (text.size() < offset + length) {
        return -1;
    }
    int value = 0;
    for (std::size_t index = offset; index < offset + length; ++index) {
        const char digit = text[index];
        if (digit < '0' || digit > '9') {
            return -1;
        }
        value = value * 10 + (digit - '0');
    }
    return value;
}

// EXIF 时间格式为 "yyyy:MM:dd HH:mm:ss"
exifTime parseExifTime(NSString* text, NSString* subsecond, NSString* offset) {
    exifTime result;
    const std::string value = toStd(text);
    const int year = parseFixedInt(value, 0, 4);
    const int month = parseFixedInt(value, 5, 2);
    const int day = parseFixedInt(value, 8, 2);
    const int hour = parseFixedInt(value, 11, 2);
    const int minute = parseFixedInt(value, 14, 2);
    const int second = parseFixedInt(value, 17, 2);
    if (year < 0 || month < 1 || month > 12 || day < 1 || day > 31 || hour < 0 || hour > 23 || minute < 0 || minute > 59 || second < 0 || second > 60) {
        return result;
    }
    result.valid = true;
    result.time.year = year;
    result.time.month = month;
    result.time.day = day;
    result.time.hour = hour;
    result.time.minute = minute;
    result.time.second = second;
    const std::string fraction = toStd(subsecond);
    if (!fraction.empty()) {
        int nanosecond = 0;
        for (int index = 0; index < 9; ++index) {
            const char digit = index < static_cast<int>(fraction.size()) ? fraction[static_cast<std::size_t>(index)] : '0';
            if (digit < '0' || digit > '9') {
                break;
            }
            nanosecond = nanosecond * 10 + (digit - '0');
        }
        result.time.nanosecond = nanosecond;
    }
    const std::string zone = toStd(offset);
    if (zone.size() >= 6 && (zone[0] == '+' || zone[0] == '-') && zone[3] == ':') {
        const int zoneHour = parseFixedInt(zone, 1, 2);
        const int zoneMinute = parseFixedInt(zone, 4, 2);
        if (zoneHour >= 0 && zoneMinute >= 0) {
            result.time.hasUtcOffset = true;
            result.time.utcOffsetMinutes = (zoneHour * 60 + zoneMinute) * (zone[0] == '-' ? -1 : 1);
        }
    }
    return result;
}

struct fileMetadata {
    int pixelWidth = 0;
    int pixelHeight = 0;
    int orientation = 1;
    exifTime original;
    exifTime digitized;
};

fileMetadata readMetadata(NSURL* url) {
    fileMetadata metadata;
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (source == NULL) {
        return metadata;
    }
    NSDictionary* properties = (__bridge_transfer NSDictionary*)CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
    CFRelease(source);
    if (properties == nil) {
        return metadata;
    }
    metadata.pixelWidth = [properties[(__bridge NSString*)kCGImagePropertyPixelWidth] intValue];
    metadata.pixelHeight = [properties[(__bridge NSString*)kCGImagePropertyPixelHeight] intValue];
    NSNumber* orientation = properties[(__bridge NSString*)kCGImagePropertyOrientation];
    if (orientation != nil) {
        metadata.orientation = std::clamp([orientation intValue], 1, 8);
    }
    NSDictionary* exif = properties[(__bridge NSString*)kCGImagePropertyExifDictionary];
    if (exif != nil) {
        metadata.original = parseExifTime(exif[(__bridge NSString*)kCGImagePropertyExifDateTimeOriginal],
                                          exif[(__bridge NSString*)kCGImagePropertyExifSubsecTimeOriginal],
                                          exif[(__bridge NSString*)kCGImagePropertyExifOffsetTimeOriginal]);
        metadata.digitized = parseExifTime(exif[(__bridge NSString*)kCGImagePropertyExifDateTimeDigitized],
                                           exif[(__bridge NSString*)kCGImagePropertyExifSubsecTimeDigitized],
                                           exif[(__bridge NSString*)kCGImagePropertyExifOffsetTimeDigitized]);
    }
    return metadata;
}

captureTime fileModifiedTime(NSURL* url) {
    captureTime result;
    NSDate* modified = nil;
    [url getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil];
    if (modified == nil) {
        return result;
    }
    NSCalendar* calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = [NSTimeZone localTimeZone];
    NSDateComponents* components = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitHour |
                                                         NSCalendarUnitMinute | NSCalendarUnitSecond | NSCalendarUnitNanosecond
                                                fromDate:modified];
    result.source = timeSource::fileModified;
    result.year = static_cast<int>(components.year);
    result.month = static_cast<int>(components.month);
    result.day = static_cast<int>(components.day);
    result.hour = static_cast<int>(components.hour);
    result.minute = static_cast<int>(components.minute);
    result.second = static_cast<int>(components.second);
    result.nanosecond = static_cast<int>(components.nanosecond);
    result.hasUtcOffset = true;
    result.utcOffsetMinutes = static_cast<int>([[NSTimeZone localTimeZone] secondsFromGMTForDate:modified] / 60);
    return result;
}

std::uint64_t contentVersion(NSURL* url, std::uint64_t byteSize) {
    NSDate* modified = nil;
    [url getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil];
    if (modified == nil) {
        return byteSize;
    }
    const long long nanoseconds = static_cast<long long>([modified timeIntervalSince1970] * 1e9);
    return static_cast<std::uint64_t>(nanoseconds) ^ (byteSize * 0x9e3779b97f4a7c15ull);
}

std::string sha256Hex(NSURL* url) {
    FILE* file = fopen([[url path] fileSystemRepresentation], "rb");
    if (file == NULL) {
        return {};
    }
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    std::vector<unsigned char> buffer(1 << 20);
    std::size_t read = 0;
    while ((read = fread(buffer.data(), 1, buffer.size(), file)) > 0) {
        CC_SHA256_Update(&context, buffer.data(), static_cast<CC_LONG>(read));
    }
    fclose(file);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    static const char kDigits[] = "0123456789abcdef";
    std::string text;
    text.reserve(CC_SHA256_DIGEST_LENGTH * 2);
    for (unsigned char byte : digest) {
        text.push_back(kDigits[byte >> 4]);
        text.push_back(kDigits[byte & 0xf]);
    }
    return text;
}

struct scannedFile {
    sourceFile file;
    fileMetadata metadata;
    bool raw = false;
};

}  // namespace

scanResult scanFolder(const std::string& folderPath, const scanOptions& options) {
    scanResult result;
    @autoreleasepool {
        NSString* folder = [NSString stringWithUTF8String:folderPath.c_str()];
        if (folder == nil) {
            result.warnings.push_back("文件夹路径无法解析: " + folderPath);
            return result;
        }
        NSURL* folderUrl = [NSURL fileURLWithPath:folder isDirectory:YES];
        NSError* error = nil;
        NSArray<NSURL*>* contents = [[NSFileManager defaultManager]
            contentsOfDirectoryAtURL:folderUrl
          includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey, NSURLContentModificationDateKey]
                             options:NSDirectoryEnumerationSkipsHiddenFiles
                               error:&error];
        if (contents == nil) {
            result.warnings.push_back("文件夹无法读取: " + folderPath + " " + toStd([error localizedDescription]));
            return result;
        }

        std::map<std::string, std::vector<scannedFile>> grouped;
        for (NSURL* url in contents) {
            NSNumber* isRegular = nil;
            [url getResourceValue:&isRegular forKey:NSURLIsRegularFileKey error:nil];
            if (![isRegular boolValue]) {
                continue;
            }
            const std::string extension = lowercasedExtension(url);
            const bool jpeg = isJpegExtension(extension);
            const bool raw = isRawExtension(extension);
            if (!jpeg && !raw) {
                continue;
            }
            NSNumber* size = nil;
            [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];

            scannedFile scanned;
            scanned.raw = raw;
            scanned.file.path = toStd([url path]);
            scanned.file.raw = raw;
            scanned.file.byteSize = static_cast<std::uint64_t>([size unsignedLongLongValue]);
            scanned.file.contentVersion = contentVersion(url, scanned.file.byteSize);
            scanned.metadata = readMetadata(url);
            scanned.file.pixelWidth = scanned.metadata.pixelWidth;
            scanned.file.pixelHeight = scanned.metadata.pixelHeight;
            scanned.file.exifOrientation = scanned.metadata.orientation;
            if (options.digest) {
                scanned.file.contentDigest = sha256Hex(url);
                if (scanned.file.contentDigest.empty()) {
                    result.warnings.push_back("无法计算摘要: " + scanned.file.path);
                }
            }
            const std::string photoId = toStd([[url URLByDeletingPathExtension] lastPathComponent]);
            grouped[photoId].push_back(std::move(scanned));
        }

        for (auto& [photoId, files] : grouped) {
            photoAsset asset;
            asset.id = photoId;
            asset.libraryId = folderPath;

            // 拍摄时间优先级：RAW 原始拍摄时间、JPG 原始拍摄时间、其他拍摄元数据、文件修改时间
            const scannedFile* rawFile = nullptr;
            const scannedFile* jpegFile = nullptr;
            for (const scannedFile& file : files) {
                if (file.raw && rawFile == nullptr) {
                    rawFile = &file;
                }
                if (!file.raw && jpegFile == nullptr) {
                    jpegFile = &file;
                }
            }
            const exifTime* chosen = nullptr;
            timeSource source = timeSource::missing;
            if (rawFile != nullptr && rawFile->metadata.original.valid) {
                chosen = &rawFile->metadata.original;
                source = timeSource::rawCapture;
            } else if (jpegFile != nullptr && jpegFile->metadata.original.valid) {
                chosen = &jpegFile->metadata.original;
                source = timeSource::jpegCapture;
            } else {
                for (const scannedFile& file : files) {
                    if (file.metadata.original.valid) {
                        chosen = &file.metadata.original;
                        source = file.raw ? timeSource::rawCapture : timeSource::jpegCapture;
                        break;
                    }
                }
            }
            if (chosen == nullptr) {
                for (const scannedFile& file : files) {
                    if (file.metadata.digitized.valid) {
                        chosen = &file.metadata.digitized;
                        source = timeSource::otherMetadata;
                        break;
                    }
                }
            }
            if (chosen != nullptr) {
                asset.captured = chosen->time;
                asset.captured.source = source;
            } else {
                for (const scannedFile& file : files) {
                    captureTime modified = fileModifiedTime([NSURL fileURLWithPath:[NSString stringWithUTF8String:file.file.path.c_str()]]);
                    if (modified.source == timeSource::fileModified) {
                        asset.captured = modified;
                        break;
                    }
                }
            }

            for (scannedFile& file : files) {
                asset.files.push_back(std::move(file.file));
            }
            std::sort(asset.files.begin(), asset.files.end(), [](const sourceFile& left, const sourceFile& right) { return left.path < right.path; });
            result.photos.push_back(std::move(asset));
        }
    }
    return result;
}

}  // namespace pickpick::eval
