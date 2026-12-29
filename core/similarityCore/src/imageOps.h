// version: 1.0
// author: wilbur
// decription: 缩放、灰度化、梯度与直方图等图像算子

#pragma once

#include <opencv2/core.hpp>

#include <vector>

#include "imagePreprocessor.h"

namespace pickpick::similarity {

// 分区 Lab 直方图的格数：L 4 格、a 5 格、b 5 格
inline constexpr int labBins = 100;

// 保持宽高比，长边等于 longEdge，四舍五入，最小为 1
cv::Size fitSize(const cv::Size& size, int longEdge);

// 长边超过 longEdge 时用 INTER_AREA 缩小，否则返回原图
cv::Mat shrinkToLongEdge(const cv::Mat& image, int longEdge);

// 长边等于 longEdge：缩小用 INTER_AREA，放大用 INTER_LINEAR
cv::Mat resizeToLongEdge(const cv::Mat& image, int longEdge);

// 视图坐标到原图坐标的中心对齐映射，OpenCV 缩放满足 源坐标 = (视图坐标 + 0.5) × 比例 − 0.5
viewMapping makeViewMapping(const cv::Size& viewSize, const cv::Size& sourceSize);

// RGB 或灰度图转 CV_32F 灰度并归一化到 [0, 1]
cv::Mat normalizedGray(const cv::Mat& image);

// regionSide × regionSide 网格的 Lab 直方图，三线性插值，区域行主序
std::vector<double> computeLabHistogram(const cv::Mat& rgb, int regionSide);

struct gradientCells {
    int side = 0;
    int bins = 0;
    // CV_32F 梯度幅值
    cv::Mat magnitude;
    // side × side × bins，单元行主序，按方向线性插值
    std::vector<double> histogram;
    // side × side，单元内幅值平方之和
    std::vector<double> energy;
    // side × side，单元内像素数
    std::vector<int> pixels;
};

// side × side 网格的方向直方图，方向为 atan2(dy, dx) 对 π 取模后分到 bins 个循环格
gradientCells computeGradientCells(const cv::Mat& gray, int side, int bins);

}  // namespace pickpick::similarity
