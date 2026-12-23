// version: 1.0
// author: wilbur
// decription: ImageIO 图像来源的实现

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include "imageIoSource.h"

#include <algorithm>
#include <cstdlib>
#include <memory>
#include <vector>

namespace pickpick::eval {
namespace {

using pickpick::similarity::photoAsset;
using pickpick::similarity::pixelBuffer;
using pickpick::similarity::pixelFormat;
using pickpick::similarity::sourceError;
using pickpick::similarity::sourceFile;
using pickpick::similarity::sourceKind;

const sourceFile* selectFile(const photoAsset& asset, sourceKind kind) {
    const bool wantRaw = kind != sourceKind::jpeg;
    for (const sourceFile& file : asset.files) {
        if (file.raw == wantRaw) {
            return &file;
        }
    }
    return nullptr;
}

void orientedSize(NSDictionary* properties, int& width, int& height) {
    width = [properties[(__bridge NSString*)kCGImagePropertyPixelWidth] intValue];
    height = [properties[(__bridge NSString*)kCGImagePropertyPixelHeight] intValue];
    NSNumber* orientation = properties[(__bridge NSString*)kCGImagePropertyOrientation];
    const int value = orientation != nil ? [orientation intValue] : 1;
    if (value >= 5 && value <= 8) {
        std::swap(width, height);
    }
}

CGImageRef createImage(CGImageSourceRef source, sourceKind kind, int maxLongEdge, int nativeLongEdge) {
    if (kind == sourceKind::rawDecode) {
        NSDictionary* options = @{(__bridge NSString*)kCGImageSourceShouldCacheImmediately : @YES};
        return CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    }
    // 普通图像按目标尺寸直接解码缩小后的图像；RAW 内嵌预览按原生尺寸取得，由调用方按目标尺寸缩小
    const int thumbnailLimit = kind == sourceKind::rawPreview ? std::max(nativeLongEdge, maxLongEdge) : maxLongEdge;
    NSDictionary* options = @{
        (__bridge NSString*)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
        (__bridge NSString*)kCGImageSourceThumbnailMaxPixelSize : @(thumbnailLimit),
        (__bridge NSString*)kCGImageSourceCreateThumbnailWithTransform : @YES,
        (__bridge NSString*)kCGImageSourceShouldCacheImmediately : @YES,
    };
    return CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
}

pixelBuffer renderToSrgb(CGImageRef image, int maxLongEdge) {
    const size_t imageWidth = CGImageGetWidth(image);
    const size_t imageHeight = CGImageGetHeight(image);
    if (imageWidth == 0 || imageHeight == 0) {
        throw sourceError("解码结果为空");
    }
    const double scale = std::min(1.0, static_cast<double>(maxLongEdge) / static_cast<double>(std::max(imageWidth, imageHeight)));
    const size_t width = std::max<size_t>(1, static_cast<size_t>(std::lround(imageWidth * scale)));
    const size_t height = std::max<size_t>(1, static_cast<size_t>(std::lround(imageHeight * scale)));

    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (colorSpace == NULL) {
        throw sourceError("无法创建 sRGB 色彩空间");
    }
    const size_t rowBytes = width * 4;
    void* bytes = std::malloc(rowBytes * height);
    if (bytes == NULL) {
        CGColorSpaceRelease(colorSpace);
        throw sourceError("像素缓冲区分配失败");
    }
    const uint32_t bitmapInfo = static_cast<uint32_t>(kCGImageAlphaNoneSkipLast) | static_cast<uint32_t>(kCGBitmapByteOrder32Big);
    CGContextRef context = CGBitmapContextCreate(bytes, width, height, 8, rowBytes, colorSpace, bitmapInfo);
    CGColorSpaceRelease(colorSpace);
    if (context == NULL) {
        std::free(bytes);
        throw sourceError("无法创建位图上下文");
    }
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextDrawImage(context, CGRectMake(0, 0, static_cast<CGFloat>(width), static_cast<CGFloat>(height)), image);
    CGContextRelease(context);

    pixelBuffer buffer;
    buffer.storage = std::shared_ptr<const void>(bytes, [](const void* pointer) { std::free(const_cast<void*>(pointer)); });
    buffer.data = static_cast<const std::uint8_t*>(bytes);
    buffer.width = static_cast<int>(width);
    buffer.height = static_cast<int>(height);
    buffer.rowBytes = static_cast<int>(rowBytes);
    buffer.format = pixelFormat::rgbx8;
    return buffer;
}

}  // namespace

bool imageIoSource::supports(const photoAsset& asset, sourceKind kind) const {
    return selectFile(asset, kind) != nullptr;
}

pixelBuffer imageIoSource::fetch(const photoAsset& asset, sourceKind kind, int maxLongEdge, int& sourceWidth, int& sourceHeight) {
    const sourceFile* file = selectFile(asset, kind);
    if (file == nullptr) {
        throw sourceError("来源不存在");
    }
    if (maxLongEdge <= 0) {
        throw sourceError("目标长边必须为正");
    }
    @autoreleasepool {
        NSString* path = [NSString stringWithUTF8String:file->path.c_str()];
        if (path == nil) {
            throw sourceError("文件路径无法解析");
        }
        NSURL* url = [NSURL fileURLWithPath:path];
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (source == NULL) {
            throw sourceError("无法打开图像文件");
        }
        NSDictionary* properties = (__bridge_transfer NSDictionary*)CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
        if (properties != nil) {
            orientedSize(properties, sourceWidth, sourceHeight);
        }
        const int nativeLongEdge = std::max(sourceWidth, sourceHeight);
        CGImageRef image = createImage(source, kind, maxLongEdge, nativeLongEdge > 0 ? nativeLongEdge : 1 << 16);
        CFRelease(source);
        if (image == NULL) {
            throw sourceError("解码失败");
        }
        pixelBuffer buffer;
        try {
            buffer = renderToSrgb(image, maxLongEdge);
        } catch (...) {
            CGImageRelease(image);
            throw;
        }
        if (kind == sourceKind::rawPreview) {
            // 内嵌预览的有效分辨率是预览自身的尺寸，ImageIO 不提供该尺寸时以取得的图像尺寸为准
            sourceWidth = static_cast<int>(CGImageGetWidth(image));
            sourceHeight = static_cast<int>(CGImageGetHeight(image));
        }
        CGImageRelease(image);
        if (sourceWidth <= 0 || sourceHeight <= 0) {
            sourceWidth = buffer.width;
            sourceHeight = buffer.height;
        }
        return buffer;
    }
}

}  // namespace pickpick::eval
