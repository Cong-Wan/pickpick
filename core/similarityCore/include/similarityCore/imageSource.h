// version: 1.0
// author: wilbur
// decription: 只读像素缓冲区与图像来源接口

#pragma once

#include <cstdint>
#include <memory>
#include <stdexcept>
#include <string>

#include "similarityCore/photoAsset.h"

namespace pickpick::similarity {

// 约定色彩空间为 sRGB，通道为 8 位
enum class pixelFormat : std::uint8_t { gray8, rgb8, bgr8, rgbx8, bgrx8 };

// 只读像素缓冲区。storage 持有缓冲区所有权，data 指向首行首像素。
struct pixelBuffer {
    std::shared_ptr<const void> storage;
    const std::uint8_t* data = nullptr;
    int width = 0;
    int height = 0;
    int rowBytes = 0;
    pixelFormat format = pixelFormat::rgb8;

    bool empty() const { return data == nullptr || width <= 0 || height <= 0; }
    int channelCount() const { return format == pixelFormat::gray8 ? 1 : (format == pixelFormat::rgb8 || format == pixelFormat::bgr8) ? 3 : 4; }
};

// 平台适配器在无法提供像素时抛出，核心库据此记录原因并尝试下一个来源
class sourceError : public std::runtime_error {
public:
    explicit sourceError(const std::string& message) : std::runtime_error(message) {}
};

// 图像来源。实现方负责解码、应用 EXIF 方向、转换到 sRGB，并按目标长边缩小。
class imageSource {
public:
    virtual ~imageSource() = default;

    // 该照片是否存在指定种类的来源
    virtual bool supports(const photoAsset& asset, sourceKind kind) const = 0;

    // 读取像素。maxLongEdge 为目标长边，像素尺寸不得超过该值。
    // sourceWidth 与 sourceHeight 返回来源图像方向校正后的有效分辨率。
    // 返回的 pixelBuffer.storage 必须持有缓冲区，直到最后一个读取方释放。
    virtual pixelBuffer fetch(const photoAsset& asset, sourceKind kind, int maxLongEdge, int& sourceWidth, int& sourceHeight) = 0;
};

}  // namespace pickpick::similarity
