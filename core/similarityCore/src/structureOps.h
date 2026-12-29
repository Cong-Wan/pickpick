// version: 1.0
// author: wilbur
// decription: 对齐后的有效掩码、亮度校正、SSIM 图与多尺度滑动窗口统计

#pragma once

#include <opencv2/core.hpp>

#include "similarityCore/analysisConfig.h"

namespace pickpick::similarity {

// 单向对齐后的结构统计。有效像素为空时 overlap 仍然有效，SSIM 指标为 -1，窗口数为 0。
struct alignedStructure {
    double overlap = 0;
    double meanSsim = -1;
    double minCoarseSsim = -1;
    int coarseWindows = 0;
    int lowCoarseWindows = 0;
    int skippedCoarseWindows = 0;
    double minFineSsim = -1;
    int fineWindows = 0;
    int lowFineWindows = 0;
    // 最大连通低相似区域占有效重叠面积的比例
    double changedArea = 0;
    // 缩小 coarseScaleDivisor 倍后的同一统计
    double coarseChangedArea = 0;
    double coarseMeanSsim = -1;
    double coarseMinSsim = -1;
    int coarseScaleWindows = 0;
    double luminanceGain = 1;
    double luminanceOffset = 0;
};

// 把 sourceGray（CV_8UC1 配准视图）按 matrix 变换到 referenceGray（CV_8UC1 配准视图）的坐标系，
// 统计有效重叠区的整体与局部结构相似度。matrix 把源配准视图坐标映射到参考配准视图坐标。
alignedStructure evaluateAligned(const cv::Mat& sourceGray, const cv::Mat& referenceGray, const cv::Matx23d& matrix,
                                 const structureConfig& config);

}  // namespace pickpick::similarity
