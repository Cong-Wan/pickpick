// version: 1.0
// author: wilbur
// decription: 单图特征的数据契约与提取接口

#pragma once

#include <array>
#include <cstddef>
#include <vector>

#include <opencv2/core.hpp>
#include <opencv2/features2d.hpp>

#include "similarityCore/analysisConfig.h"
#include "similarityCore/pairRecord.h"
#include "similarityCore/photoAsset.h"
#include "imagePreprocessor.h"

namespace pickpick::similarity {

struct localFeatures {
    // 原图坐标系，顺序稳定：按响应值降序，响应值相同时按位置、尺度、方向
    std::vector<cv::KeyPoint> keypoints;
    // N×128 CV_32F，RootSIFT，行顺序与 keypoints 一致
    cv::Mat descriptors;

    bool empty() const { return descriptors.empty(); }
    std::size_t count() const { return keypoints.size(); }
};

// 空间金字塔的一层
struct pyramidLayer {
    // 每边区域数：1、2、4
    int grid = 0;
    // 每个区域的 Lab 直方图维度
    int colorBins = 0;
    // 每个区域的 HOG 维度
    int hogDims = 0;
    // grid × grid × colorBins，区域行主序；每区 Hellinger 归一化
    std::vector<float> color;
    // grid × grid × hogDims，区域行主序；每区 L2-Hys 归一化，缺少有效边缘的区域为零向量
    std::vector<float> hog;
};

struct globalFeatures {
    // 依次为 1×1、2×2、4×4
    std::array<pyramidLayer, 3> layers;
    photoQuality quality;
};

struct photoFeatures {
    PhotoId photoId;
    viewMapping detailMap;
    viewMapping registerMap;
    cv::Size sourceSize;
    // 细节视图尺寸
    cv::Size detailSize;
    // CV_8UC1 配准用灰度视图
    cv::Mat registerGray;
    globalFeatures global;
    // 标准配置的关键点与描述子
    localFeatures local;
    // 弱纹理配置的关键点与描述子；标准关键点数达到 weakTextureKeypoints 时为空
    localFeatures localWeak;

    std::size_t memoryBytes() const;
};

// 由多尺度视图提取全局特征、局部特征与单图质量指标
photoFeatures extractFeatures(const PhotoId& photoId, const analysisFrame& frame, const featureConfig& config);

// 比较两份全局特征，得到原始构图的颜色与梯度相似度和可靠性
layoutEvidence compareLayout(const globalFeatures& first, const globalFeatures& second, const featureConfig& config);

}  // namespace pickpick::similarity
