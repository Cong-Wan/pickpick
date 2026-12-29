// version: 1.0
// author: wilbur
// decription: 基于 ImageIO 的图像来源，负责解码、EXIF 方向、sRGB 转换与按目标尺寸缩小

#pragma once

#include <string>

#include "similarityCore/imageSource.h"

namespace pickpick::eval {

class imageIoSource final : public pickpick::similarity::imageSource {
public:
    bool supports(const pickpick::similarity::photoAsset& asset, pickpick::similarity::sourceKind kind) const override;

    pickpick::similarity::pixelBuffer fetch(const pickpick::similarity::photoAsset& asset, pickpick::similarity::sourceKind kind, int maxLongEdge,
                                            int& sourceWidth, int& sourceHeight) override;
};

}  // namespace pickpick::eval
