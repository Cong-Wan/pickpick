// version: 1.0
// author: wilbur
// decription: 选择图像来源并生成同一坐标系下的多尺度视图

#pragma once

#include <opencv2/core.hpp>

#include <string>

#include "similarityCore/analysisConfig.h"
#include "similarityCore/imageSource.h"
#include "similarityCore/photoAsset.h"

namespace pickpick::similarity {

// 原图坐标 = 视图坐标 × scale + offset
struct viewMapping {
    double scaleX = 1.0;
    double scaleY = 1.0;
    double offsetX = 0.0;
    double offsetY = 0.0;

    cv::Point2d toOriginal(const cv::Point2d& view) const { return {view.x * scaleX + offsetX, view.y * scaleY + offsetY}; }
    cv::Point2d toView(const cv::Point2d& original) const { return {(original.x - offsetX) / scaleX, (original.y - offsetY) / scaleY}; }
};

// 同一坐标系下的三类视图
struct analysisFrame {
    // CV_8UC3，RGB 顺序，长边为 colorLongEdge
    cv::Mat color;
    // CV_8UC1，长边为 detailLongEdge
    cv::Mat detailGray;
    // CV_8UC1，长边为 registerLongEdge
    cv::Mat registerGray;
    viewMapping colorMap;
    viewMapping detailMap;
    viewMapping registerMap;
    // 原图方向校正后的有效分辨率
    cv::Size sourceSize;
    sourceKind usedSource = sourceKind::jpeg;
};

// 由来源像素生成多尺度视图。buffer 的像素尺寸不得超过 detailLongEdge。
// sourceSize 为来源图像方向校正后的有效分辨率。
analysisFrame buildFrame(const pixelBuffer& buffer, cv::Size sourceSize, sourceKind usedSource, const preprocessConfig& config);

struct preparedFrame {
    bool ok = false;
    analysisFrame frame;
    std::string error;
};

// 按 config.sourceOrder 依次尝试来源：前一个来源不可读或有效长边不足 minSourceLongEdge 时尝试下一个。
// 全部失败时 ok 为假，error 记录各来源的失败原因。
preparedFrame prepareFrame(const photoAsset& asset, imageSource& source, const preprocessConfig& config);

}  // namespace pickpick::similarity
