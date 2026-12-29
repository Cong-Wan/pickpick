// version: 1.0
// author: wilbur
// decription: Windows JPEG、RAW 内嵌预览与 rawDecode 图像来源

#pragma once

#include "similarityCore/analysisConfig.h"
#include "similarityCore/imageSource.h"

#include <cstdint>
#include <string>
#include <vector>

namespace pickpick::win {

pickpick::similarity::analysisConfig coreDefaultConfig();

std::vector<std::uint8_t> encodeRgbJpeg(const std::uint8_t* rgb, int width, int height, int quality);

class winImageSource final : public pickpick::similarity::imageSource {
public:
    bool supports(const pickpick::similarity::photoAsset& asset, pickpick::similarity::sourceKind kind) const override;
    pickpick::similarity::pixelBuffer fetch(const pickpick::similarity::photoAsset& asset, pickpick::similarity::sourceKind kind,
                                            int maxLongEdge, int& sourceWidth, int& sourceHeight) override;
};

}
