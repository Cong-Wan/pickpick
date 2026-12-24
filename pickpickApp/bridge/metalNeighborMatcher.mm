// version: 1.0
// author: wilbur
// decription: Metal 近邻搜索 Objective-C++ 后端：设备与命令队列生命周期、描述子拷贝、同命令缓冲双向分块搜索与回读

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <string>
#include <vector>

#include "metalNeighborMatcher.h"
#include "similarityCore/nearestNeighbor.h"
#include "similarityCore/similarityAnalyzer.h"

namespace pickpick::bridge {
namespace {

constexpr const char *kBackendName = "metal";
constexpr const char *kBackendVersion = "metal-rootsift-knn-v1";
constexpr int kDescriptorColumns = 128;
constexpr int kTopEntries = 9;
constexpr int kQueryTile = 16;
constexpr int kTargetTile = 16;
constexpr int kThreadsPerGroup = kQueryTile * kTargetTile;

struct neighborParams {
    std::uint32_t queryRows;
    std::uint32_t trainRows;
};

// 无离线 Metal 工具链时在运行时编译；mathMode 设为 safe 以保留确定的 FP32 归约顺序与舍入界。
constexpr const char *kEmbeddedMetalSource = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct neighborParams {
    uint queryRows;
    uint trainRows;
};

constant constexpr uint kQueryTile = 16;
constant constexpr uint kTargetTile = 16;
constant constexpr uint kDims = 128;
constant constexpr uint kTop = 9;

kernel void neighborTop9(
    device const float *query [[buffer(0)]],
    device const float *train [[buffer(1)]],
    device int *outIndices [[buffer(2)]],
    device float *outDistances [[buffer(3)]],
    constant neighborParams &params [[buffer(4)]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint2 group [[threadgroup_position_in_grid]])
{
    threadgroup float queryTile[kQueryTile][kDims];
    threadgroup float targetTile[kTargetTile][kDims];
    threadgroup float distTile[kQueryTile][kTargetTile];

    const uint tx = tid.x;
    const uint ty = tid.y;
    const uint linear = ty * kQueryTile + tx;
    const uint queryBase = group.x * kQueryTile;

    for (uint step = 0; step < 8; ++step) {
        const uint flat = linear * 8 + step;
        const uint row = flat / kDims;
        const uint column = flat % kDims;
        const uint globalRow = queryBase + row;
        float value = 0.0f;
        if (globalRow < params.queryRows) {
            value = query[globalRow * kDims + column];
        }
        queryTile[row][column] = value;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float topDist[kTop];
    int topIdx[kTop];
    for (uint slot = 0; slot < kTop; ++slot) {
        topDist[slot] = INFINITY;
        topIdx[slot] = -1;
    }

    const uint targetBlocks = (params.trainRows + kTargetTile - 1) / kTargetTile;
    for (uint block = 0; block < targetBlocks; ++block) {
        const uint targetBase = block * kTargetTile;
        for (uint step = 0; step < 8; ++step) {
            const uint flat = linear * 8 + step;
            const uint row = flat / kDims;
            const uint column = flat % kDims;
            const uint globalRow = targetBase + row;
            float value = 0.0f;
            if (globalRow < params.trainRows) {
                value = train[globalRow * kDims + column];
            }
            targetTile[row][column] = value;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float distance = INFINITY;
        if (queryBase + tx < params.queryRows && targetBase + ty < params.trainRows) {
            float s0 = 0.0f;
            float s1 = 0.0f;
            float s2 = 0.0f;
            float s3 = 0.0f;
            float s4 = 0.0f;
            float s5 = 0.0f;
            float s6 = 0.0f;
            float s7 = 0.0f;
            for (uint k = 0; k < kDims; k += 8) {
                const float d0 = queryTile[tx][k + 0] - targetTile[ty][k + 0];
                const float d1 = queryTile[tx][k + 1] - targetTile[ty][k + 1];
                const float d2 = queryTile[tx][k + 2] - targetTile[ty][k + 2];
                const float d3 = queryTile[tx][k + 3] - targetTile[ty][k + 3];
                const float d4 = queryTile[tx][k + 4] - targetTile[ty][k + 4];
                const float d5 = queryTile[tx][k + 5] - targetTile[ty][k + 5];
                const float d6 = queryTile[tx][k + 6] - targetTile[ty][k + 6];
                const float d7 = queryTile[tx][k + 7] - targetTile[ty][k + 7];
                s0 += d0 * d0;
                s1 += d1 * d1;
                s2 += d2 * d2;
                s3 += d3 * d3;
                s4 += d4 * d4;
                s5 += d5 * d5;
                s6 += d6 * d6;
                s7 += d7 * d7;
            }
            distance = ((s0 + s1) + (s2 + s3)) + ((s4 + s5) + (s6 + s7));
        }
        distTile[tx][ty] = distance;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (ty == 0 && queryBase + tx < params.queryRows) {
            for (uint j = 0; j < kTargetTile; ++j) {
                const uint targetRow = targetBase + j;
                if (targetRow >= params.trainRows) {
                    break;
                }
                const float candidateDist = distTile[tx][j];
                if (!isfinite(candidateDist)) {
                    continue;
                }
                const int candidateIdx = int(targetRow);
                int position = int(kTop);
                for (int slot = 0; slot < int(kTop); ++slot) {
                    if (topIdx[slot] < 0) {
                        position = slot;
                        break;
                    }
                    if (candidateDist < topDist[slot] ||
                        (candidateDist == topDist[slot] && candidateIdx < topIdx[slot])) {
                        position = slot;
                        break;
                    }
                }
                if (position < int(kTop)) {
                    for (int slot = int(kTop) - 1; slot > position; --slot) {
                        topDist[slot] = topDist[slot - 1];
                        topIdx[slot] = topIdx[slot - 1];
                    }
                    topDist[position] = candidateDist;
                    topIdx[position] = candidateIdx;
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (ty == 0 && queryBase + tx < params.queryRows) {
        const uint outRow = queryBase + tx;
        for (uint slot = 0; slot < kTop; ++slot) {
            outIndices[outRow * kTop + slot] = topIdx[slot];
            outDistances[outRow * kTop + slot] = topDist[slot];
        }
    }
}
)MSL";

std::string nsString(NSString *text) {
    if (text == nil) {
        return {};
    }
    const char *utf8 = text.UTF8String;
    return utf8 != nullptr ? std::string(utf8) : std::string();
}

bool validView(const similarity::descriptorView &view, std::string &reason) {
    if (view.data == nullptr || view.rows <= 0 || view.columns != kDescriptorColumns) {
        reason = "Metal 近邻输入描述子无效";
        return false;
    }
    if (view.rowStride < static_cast<std::size_t>(view.columns)) {
        reason = "Metal 近邻输入行步长无效";
        return false;
    }
    return true;
}

bool copyDescriptors(const similarity::descriptorView &view, id<MTLBuffer> buffer, std::string &reason) {
    if (buffer == nil || buffer.contents == nullptr) {
        reason = "Metal 输入缓冲区不可用";
        return false;
    }
    float *destination = static_cast<float *>(buffer.contents);
    const std::size_t rowBytes = static_cast<std::size_t>(kDescriptorColumns) * sizeof(float);
    if (view.rowStride == static_cast<std::size_t>(view.columns)) {
        std::memcpy(destination, view.data, static_cast<std::size_t>(view.rows) * rowBytes);
        return true;
    }
    for (int row = 0; row < view.rows; ++row) {
        const float *source = view.data + static_cast<std::size_t>(row) * view.rowStride;
        std::memcpy(destination + static_cast<std::size_t>(row) * kDescriptorColumns, source, rowBytes);
    }
    return true;
}

similarity::neighborDirectionResult convertDirection(id<MTLBuffer> indicesBuffer, id<MTLBuffer> distancesBuffer,
                                                     int rows, int trainRows) {
    similarity::neighborDirectionResult direction;
    direction.rows = rows;
    direction.trainRows = trainRows;
    direction.candidateCount = std::min(similarity::neighborDirectionResult::kMaxCandidates, trainRows);
    direction.candidates.resize(static_cast<std::size_t>(rows) * similarity::neighborDirectionResult::kMaxCandidates);
    direction.boundaryDistanceSquared.resize(static_cast<std::size_t>(rows));
    const int *indices = static_cast<const int *>(indicesBuffer.contents);
    const float *distances = static_cast<const float *>(distancesBuffer.contents);
    const bool hasBoundary = trainRows > similarity::neighborDirectionResult::kMaxCandidates;
    for (int row = 0; row < rows; ++row) {
        for (int slot = 0; slot < similarity::neighborDirectionResult::kMaxCandidates; ++slot) {
            similarity::neighborCandidate &candidate =
                direction.candidates[static_cast<std::size_t>(row) * similarity::neighborDirectionResult::kMaxCandidates + slot];
            if (slot < direction.candidateCount) {
                const std::size_t offset = static_cast<std::size_t>(row) * kTopEntries + static_cast<std::size_t>(slot);
                candidate.index = indices[offset];
                candidate.distanceSquared = distances[offset];
            } else {
                candidate.index = -1;
                candidate.distanceSquared = 0.0f;
            }
        }
        direction.boundaryDistanceSquared[static_cast<std::size_t>(row)] =
            hasBoundary ? distances[static_cast<std::size_t>(row) * kTopEntries + 8]
                        : std::numeric_limits<float>::infinity();
    }
    return direction;
}

class metalNeighborMatcher final : public similarity::neighborMatcher {
public:
    static std::shared_ptr<metalNeighborMatcher> create(std::string &failure) {
        @autoreleasepool {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            if (device == nil) {
                failure = "Metal 设备不可用";
                return nullptr;
            }
            id<MTLCommandQueue> queue = [device newCommandQueue];
            if (queue == nil) {
                failure = "Metal 命令队列创建失败";
                return nullptr;
            }
            std::string libraryNotes;
            id<MTLLibrary> library = loadLibrary(device, libraryNotes);
            bool libraryFromFile = library != nil;
            if (library == nil) {
                MTLCompileOptions *options = [MTLCompileOptions new];
                if (@available(macOS 15.0, *)) {
                    options.mathMode = MTLMathModeSafe;
                    options.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
                } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                    options.fastMathEnabled = NO;
#pragma clang diagnostic pop
                }
                NSError *error = nil;
                NSString *source = [NSString stringWithUTF8String:kEmbeddedMetalSource];
                library = [device newLibraryWithSource:source options:options error:&error];
                if (library == nil) {
                    failure = "Metal 着色器库不可用且嵌入 MSL 运行时编译失败";
                    if (!libraryNotes.empty()) {
                        failure += "（" + libraryNotes + "）";
                    }
                    if (error != nil) {
                        failure += ": " + nsString(error.localizedDescription);
                    }
                    return nullptr;
                }
            }
            id<MTLFunction> function = [library newFunctionWithName:@"neighborTop9"];
            if (function == nil) {
                failure = "Metal 着色器函数 neighborTop9 缺失";
                return nullptr;
            }
            NSError *pipelineError = nil;
            id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:&pipelineError];
            if (pipeline == nil) {
                failure = "Metal 计算管线创建失败";
                if (pipelineError != nil) {
                    failure += ": " + nsString(pipelineError.localizedDescription);
                }
                return nullptr;
            }
            if (pipeline.maxTotalThreadsPerThreadgroup < kThreadsPerGroup) {
                failure = "Metal 线程组上限不足以运行分块近邻搜索";
                return nullptr;
            }
            auto matcher = std::shared_ptr<metalNeighborMatcher>(new metalNeighborMatcher());
            matcher->device_ = device;
            matcher->queue_ = queue;
            matcher->pipeline_ = pipeline;
            matcher->deviceName_ = nsString(device.name);
            matcher->shaderSource_ = libraryFromFile ? "metallib" : "embedded-msl";
            matcher->libraryNotes_ = libraryNotes;
            return matcher;
        }
    }

    std::string backendName() const override { return kBackendName; }
    std::string backendVersion() const override { return kBackendVersion; }
    std::string shaderSource() const override { return shaderSource_; }
    std::string deviceName() const override { return deviceName_; }

    bool searchPair(const similarity::descriptorView &first, const similarity::descriptorView &second,
                    const similarity::cancelToken *cancel, similarity::neighborPairResult &result) override {
        @autoreleasepool {
            result = similarity::neighborPairResult{};
            std::string reason;
            if (!validView(first, reason) || !validView(second, reason)) {
                result.error = reason;
                return false;
            }
            if (cancel != nullptr && cancel->cancelled()) {
                result.cancelled = true;
                return false;
            }

            const std::size_t firstBytes = static_cast<std::size_t>(first.rows) * kDescriptorColumns * sizeof(float);
            const std::size_t secondBytes = static_cast<std::size_t>(second.rows) * kDescriptorColumns * sizeof(float);
            const std::size_t firstOutputBytes =
                static_cast<std::size_t>(first.rows) * kTopEntries * sizeof(int);
            const std::size_t secondOutputBytes =
                static_cast<std::size_t>(second.rows) * kTopEntries * sizeof(int);

            id<MTLBuffer> firstInput = [device_ newBufferWithLength:firstBytes options:MTLResourceStorageModeShared];
            id<MTLBuffer> secondInput = [device_ newBufferWithLength:secondBytes options:MTLResourceStorageModeShared];
            id<MTLBuffer> firstIndices = [device_ newBufferWithLength:firstOutputBytes options:MTLResourceStorageModeShared];
            id<MTLBuffer> firstDistances = [device_ newBufferWithLength:firstOutputBytes options:MTLResourceStorageModeShared];
            id<MTLBuffer> secondIndices = [device_ newBufferWithLength:secondOutputBytes options:MTLResourceStorageModeShared];
            id<MTLBuffer> secondDistances = [device_ newBufferWithLength:secondOutputBytes options:MTLResourceStorageModeShared];
            if (firstInput == nil || secondInput == nil || firstIndices == nil || firstDistances == nil ||
                secondIndices == nil || secondDistances == nil) {
                result.error = "Metal 近邻缓冲区分配失败";
                return false;
            }
            if (!copyDescriptors(first, firstInput, reason) || !copyDescriptors(second, secondInput, reason)) {
                result.error = reason;
                return false;
            }
            if (cancel != nullptr && cancel->cancelled()) {
                result.cancelled = true;
                return false;
            }

            id<MTLCommandBuffer> commandBuffer = [queue_ commandBuffer];
            if (commandBuffer == nil) {
                result.error = "Metal 命令缓冲创建失败";
                return false;
            }
            if (cancel != nullptr && cancel->cancelled()) {
                result.cancelled = true;
                return false;
            }

            const auto encode = [&](id<MTLBuffer> query, id<MTLBuffer> train, id<MTLBuffer> indices, id<MTLBuffer> distances,
                                    int queryRows, int trainRows) {
                neighborParams parameters{static_cast<std::uint32_t>(queryRows), static_cast<std::uint32_t>(trainRows)};
                id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
                [encoder setComputePipelineState:pipeline_];
                [encoder setBuffer:query offset:0 atIndex:0];
                [encoder setBuffer:train offset:0 atIndex:1];
                [encoder setBuffer:indices offset:0 atIndex:2];
                [encoder setBuffer:distances offset:0 atIndex:3];
                [encoder setBytes:&parameters length:sizeof(parameters) atIndex:4];
                const NSUInteger groups = static_cast<NSUInteger>((queryRows + kQueryTile - 1) / kQueryTile);
                [encoder dispatchThreadgroups:MTLSizeMake(groups, 1, 1)
                        threadsPerThreadgroup:MTLSizeMake(kQueryTile, kTargetTile, 1)];
                [encoder endEncoding];
            };
            encode(firstInput, secondInput, firstIndices, firstDistances, first.rows, second.rows);
            if (cancel != nullptr && cancel->cancelled()) {
                result.cancelled = true;
                return false;
            }
            encode(secondInput, firstInput, secondIndices, secondDistances, second.rows, first.rows);
            if (cancel != nullptr && cancel->cancelled()) {
                result.cancelled = true;
                return false;
            }

            [commandBuffer commit];
            result.commandBuffers = 1;
            result.dispatches = 2;
            [commandBuffer waitUntilCompleted];

            if (cancel != nullptr && cancel->cancelled()) {
                result.cancelled = true;
                return false;
            }
            if (commandBuffer.status != MTLCommandBufferStatusCompleted || commandBuffer.error != nil) {
                result.error = "Metal 命令执行失败（状态 " + std::to_string(static_cast<long long>(commandBuffer.status)) + "）";
                if (commandBuffer.error != nil) {
                    result.error += ": " + nsString(commandBuffer.error.localizedDescription);
                }
                return false;
            }

            result.forward = convertDirection(firstIndices, firstDistances, first.rows, second.rows);
            result.backward = convertDirection(secondIndices, secondDistances, second.rows, first.rows);
            result.succeeded = true;
            return true;
        }
    }

private:
    metalNeighborMatcher() = default;

    static id<MTLLibrary> tryLibraryFile(id<MTLDevice> device, NSString *path, std::string &note) {
        BOOL isDirectory = NO;
        if (path == nil || ![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDirectory] || isDirectory) {
            return nil;
        }
        NSError *error = nil;
        id<MTLLibrary> loaded = [device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
        if (loaded == nil) {
            if (!note.empty()) {
                note += "；";
            }
            note += "加载 " + nsString(path) + " 失败";
            if (error != nil) {
                note += ": " + nsString(error.localizedDescription);
            }
            return nil;
        }
        return loaded;
    }

    static id<MTLLibrary> loadLibrary(id<MTLDevice> device, std::string &notes) {
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        const char *environmentPath = std::getenv("PICKPICK_METAL_LIBRARY");
        if (environmentPath != nullptr && environmentPath[0] != '\0') {
            NSString *path = [NSString stringWithUTF8String:environmentPath];
            if (path != nil) {
                [paths addObject:path];
            }
        }
#ifdef PICKPICK_METAL_LIBRARY_PATH
        {
            NSString *path = [NSString stringWithUTF8String:PICKPICK_METAL_LIBRARY_PATH];
            if (path != nil) {
                [paths addObject:path];
            }
        }
#endif
        NSBundle *bundle = [NSBundle mainBundle];
        NSURL *bundleURL = [bundle URLForResource:@"neighborSearch" withExtension:@"metallib"];
        if (bundleURL.path != nil) {
            [paths addObject:bundleURL.path];
        }
        NSURL *executableURL = bundle.executableURL;
        if (executableURL != nil) {
            NSString *directory = executableURL.URLByDeletingLastPathComponent.path;
            if (directory != nil) {
                [paths addObject:[directory stringByAppendingPathComponent:@"neighborSearch.metallib"]];
                [paths addObject:[directory stringByAppendingPathComponent:@"resources/metal/neighborSearch.metallib"]];
                [paths addObject:[directory stringByAppendingPathComponent:@"../Resources/neighborSearch.metallib"]];
            }
        }
        NSString *sourcePath = [NSString stringWithUTF8String:__FILE__];
        if (sourcePath != nil) {
            NSString *sourceDirectory = sourcePath.stringByDeletingLastPathComponent;
            [paths addObject:[sourceDirectory stringByAppendingPathComponent:@"metal/neighborSearch.metallib"]];
        }
        for (NSString *path in paths) {
            id<MTLLibrary> library = tryLibraryFile(device, path, notes);
            if (library != nil) {
                return library;
            }
        }
        return nil;
    }

    __strong id<MTLDevice> device_ = nil;
    __strong id<MTLCommandQueue> queue_ = nil;
    __strong id<MTLComputePipelineState> pipeline_ = nil;
    std::string deviceName_;
    std::string shaderSource_;
    std::string libraryNotes_;
};

}  // namespace

std::string requestedNeighborMatcherFromEnvironment() {
    const char *raw = std::getenv("PICKPICK_MATCHER");
    if (raw == nullptr) {
        return "metal";
    }
    std::string value(raw);
    std::size_t begin = 0;
    while (begin < value.size() && std::isspace(static_cast<unsigned char>(value[begin])) != 0) {
        ++begin;
    }
    std::size_t end = value.size();
    while (end > begin && std::isspace(static_cast<unsigned char>(value[end - 1])) != 0) {
        --end;
    }
    value = value.substr(begin, end - begin);
    std::transform(value.begin(), value.end(), value.begin(), [](unsigned char character) {
        return static_cast<char>(std::tolower(character));
    });
    if (value.empty()) {
        return "metal";
    }
    return value;
}

similarity::neighborMatcherSelection selectNeighborMatcherFromEnvironment() {
    similarity::neighborMatcherSelection selection;
    selection.requestedBackend = requestedNeighborMatcherFromEnvironment();
    if (selection.requestedBackend == "cpu") {
        selection.requestedBackend = "cpu";
        return selection;
    }
    if (selection.requestedBackend != "metal") {
        selection.fallbackReason = "不支持的 PICKPICK_MATCHER 值 " + selection.requestedBackend + "，使用 CPU";
        selection.requestedBackend = "cpu";
        return selection;
    }
    std::string failure;
    std::shared_ptr<metalNeighborMatcher> matcher = metalNeighborMatcher::create(failure);
    if (!matcher) {
        selection.fallbackReason = failure.empty() ? "Metal 近邻搜索后端不可用" : failure;
        return selection;
    }
    selection.matcher = matcher;
    return selection;
}

}  // namespace pickpick::bridge
