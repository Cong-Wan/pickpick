// version: 1.1
// author: wilbur
// decription: similarityCore 的算法版本与特征版本标识

#pragma once

namespace pickpick::similarity {

// 判定规则与聚类流程的版本，规则变化时递增
inline constexpr const char* kAlgorithmVersion = "2.0.0";

// 特征提取方法与实现的版本，特征含义变化时递增
inline constexpr const char* kFeatureVersion = "rootsift-pyramid-v1";

}  // namespace pickpick::similarity
