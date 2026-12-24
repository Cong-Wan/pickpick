// version: 1.0
// author: wilbur
// decription: Metal 近邻搜索后端的选择接口，读取运行时环境变量并记录回退原因

#pragma once

#include <string>

#include "similarityCore/nearestNeighbor.h"

namespace pickpick::bridge {

// 读取 PICKPICK_MATCHER=cpu/metal（默认 metal）；不可用时返回空后端与原因，由核心走 CPU
similarity::neighborMatcherSelection selectNeighborMatcherFromEnvironment();

// 仅解析环境变量得到请求后端，不创建设备或编译着色器
std::string requestedNeighborMatcherFromEnvironment();

}  // namespace pickpick::bridge
