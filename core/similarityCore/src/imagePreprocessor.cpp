// version: 1.0
// author: wilbur
// decription: 选择图像来源并生成同一坐标系下的多尺度视图

#include "imagePreprocessor.h"

#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cstddef>
#include <cstring>
#include <exception>
#include <stdexcept>
#include <string>
#include <vector>

#include "imageOps.h"

namespace pickpick::similarity {
namespace {

cv::Mat copyPixels(const pixelBuffer& buffer) {
    const int channels = buffer.channelCount();
    const int type = channels == 1 ? CV_8UC1 : channels == 3 ? CV_8UC3 : CV_8UC4;
    const std::size_t rowBytes = static_cast<std::size_t>(buffer.rowBytes);
    const std::size_t rowLength = static_cast<std::size_t>(buffer.width) * static_cast<std::size_t>(channels);
    cv::Mat owned(buffer.height, buffer.width, type);
    for (int y = 0; y < buffer.height; ++y) {
        std::memcpy(owned.ptr(y), buffer.data + static_cast<std::size_t>(y) * rowBytes, rowLength);
    }
    return owned;
}

cv::Mat toRgb(const cv::Mat& pixels, pixelFormat format) {
    cv::Mat converted;
    switch (format) {
        case pixelFormat::gray8:
            cv::cvtColor(pixels, converted, cv::COLOR_GRAY2RGB);
            break;
        case pixelFormat::bgr8:
            cv::cvtColor(pixels, converted, cv::COLOR_BGR2RGB);
            break;
        case pixelFormat::rgbx8:
            cv::cvtColor(pixels, converted, cv::COLOR_RGBA2RGB);
            break;
        case pixelFormat::bgrx8:
            cv::cvtColor(pixels, converted, cv::COLOR_BGRA2RGB);
            break;
        case pixelFormat::rgb8:
            return pixels;
    }
    return converted;
}

std::string joinReasons(const std::vector<std::string>& reasons) {
    std::string joined;
    for (const std::string& reason : reasons) {
        if (!joined.empty()) {
            joined += "; ";
        }
        joined += reason;
    }
    return joined;
}

}  // namespace

analysisFrame buildFrame(const pixelBuffer& buffer, cv::Size sourceSize, sourceKind usedSource, const preprocessConfig& config) {
    if (buffer.empty()) {
        throw std::invalid_argument("像素缓冲区为空");
    }
    if (buffer.rowBytes < buffer.width * buffer.channelCount()) {
        throw std::invalid_argument("rowBytes 小于每行所需字节数");
    }

    const cv::Mat pixels = copyPixels(buffer);
    const cv::Mat capped = shrinkToLongEdge(pixels, config.detailLongEdge);
    const cv::Mat rgb = toRgb(capped, buffer.format);

    analysisFrame frame;
    frame.usedSource = usedSource;
    frame.sourceSize = cv::Size(sourceSize.width > 0 ? sourceSize.width : buffer.width,
                                sourceSize.height > 0 ? sourceSize.height : buffer.height);
    frame.color = shrinkToLongEdge(rgb, config.colorLongEdge);
    if (capped.channels() == 1) {
        frame.detailGray = capped;
    } else {
        cv::cvtColor(rgb, frame.detailGray, cv::COLOR_RGB2GRAY);
    }
    frame.registerGray = resizeToLongEdge(frame.detailGray, config.registerLongEdge);
    frame.colorMap = makeViewMapping(frame.color.size(), frame.sourceSize);
    frame.detailMap = makeViewMapping(frame.detailGray.size(), frame.sourceSize);
    frame.registerMap = makeViewMapping(frame.registerGray.size(), frame.sourceSize);
    return frame;
}

preparedFrame prepareFrame(const photoAsset& asset, imageSource& source, const preprocessConfig& config) {
    std::vector<std::string> reasons;
    for (const sourceKind kind : config.sourceOrder) {
        if (!source.supports(asset, kind)) {
            reasons.emplace_back("来源不存在");
            continue;
        }

        int sourceWidth = 0;
        int sourceHeight = 0;
        pixelBuffer buffer;
        try {
            buffer = source.fetch(asset, kind, config.detailLongEdge, sourceWidth, sourceHeight);
        } catch (const std::exception& error) {
            reasons.emplace_back(error.what());
            continue;
        }
        if (buffer.empty()) {
            reasons.emplace_back("像素缓冲区为空");
            continue;
        }

        const bool sizeUnknown = sourceWidth <= 0 && sourceHeight <= 0;
        const cv::Size effectiveSize = sizeUnknown ? cv::Size(buffer.width, buffer.height) : cv::Size(sourceWidth, sourceHeight);
        if (kind != sourceKind::rawDecode && std::max(effectiveSize.width, effectiveSize.height) < config.minSourceLongEdge) {
            reasons.emplace_back("分辨率不足 " + std::to_string(effectiveSize.width) + "x" + std::to_string(effectiveSize.height));
            continue;
        }

        preparedFrame prepared;
        prepared.frame = buildFrame(buffer, effectiveSize, kind, config);
        prepared.ok = true;
        return prepared;
    }

    preparedFrame failed;
    failed.error = joinReasons(reasons);
    return failed;
}

}  // namespace pickpick::similarity
