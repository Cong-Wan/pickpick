// version: 1.0
// author: wilbur
// decription: CUDA 双向平方 L2 近邻的选择接口；未链入内核时由桥接回退 CPU

#pragma once

#include "similarityCore/nearestNeighbor.h"

extern "C" {

struct pickpick_cuda_probe_pod {
    int usable;
    char device_name[128];
    int compute_major;
    int compute_minor;
    char failure_reason[512];
};

// 有可用 NVIDIA 时返回 1。未链接 cuda_neighbor_matcher.cu 时由桥接提供同名回退。
int pickpick_cuda_device_usable(pickpick_cuda_probe_pod* out);

// 成功返回 neighborMatcher*。失败返回空，并在 failure 中写入原因。
void* pickpick_cuda_create_matcher(char* failure, int failure_capacity);
void pickpick_cuda_destroy_matcher(void* matcher);

}

namespace pickpick::bridge {

// 读取 PICKPICK_MATCHER=auto/cpu/cuda。auto 有可用 NVIDIA 才用 CUDA，否则匹配器为空。
similarity::neighborMatcherSelection selectCudaNeighborMatcherFromEnvironment();

}  // namespace pickpick::bridge
