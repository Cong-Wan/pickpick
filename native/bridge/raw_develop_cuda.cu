// version: 1.0
// author: wilbur
// decription: pickpick-raw-cuda-v1 的 CUDA 显影，公式与 CPU 相同

#include "raw_develop.h"

#include <cuda_runtime.h>

namespace pickpick::win {
namespace {

int gCudaDevice = -1;

struct deviceMemory {
    void* pointer = nullptr;

    ~deviceMemory() {
        if (pointer != nullptr) {
            cudaFree(pointer);
        }
    }

    template <typename T>
    T* as() const {
        return static_cast<T*>(pointer);
    }
};

bool allocate(deviceMemory& memory, std::size_t bytes) {
    if (bytes == 0) {
        return true;
    }
    return cudaMalloc(&memory.pointer, bytes) == cudaSuccess;
}

int blocksFor(int count) {
    const int threads = 256;
    return (count + threads - 1) / threads;
}

__global__ void normalizeKernel(rawStage stage, const std::uint16_t* samples, int stride, float* rgb) {
    const int index = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    const int count = stage.width * stage.height;
    if (index >= count) {
        return;
    }
    const int row = index / stage.width;
    const int col = index - row * stage.width;
    normalizePixel(stage, samples, stride, rgb, row, col);
}

__global__ void borderKernel(rawStage stage, float* rgb) {
    const int index = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    const int count = stage.width * stage.height;
    if (index >= count) {
        return;
    }
    const int row = index / stage.width;
    const int col = index - row * stage.width;
    borderPixel(stage, rgb, row, col);
}

__global__ void greenKernel(rawStage stage, float* rgb) {
    const int index = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    const int count = stage.width * stage.height;
    if (index >= count) {
        return;
    }
    const int row = index / stage.width;
    const int col = index - row * stage.width;
    ppgGreenPixel(stage, rgb, row, col);
}

__global__ void chromaKernel(rawStage stage, float* rgb) {
    const int index = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    const int count = stage.width * stage.height;
    if (index >= count) {
        return;
    }
    const int row = index / stage.width;
    const int col = index - row * stage.width;
    ppgChromaAtGreen(stage, rgb, row, col);
}

__global__ void oppositeKernel(rawStage stage, float* rgb) {
    const int index = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    const int count = stage.width * stage.height;
    if (index >= count) {
        return;
    }
    const int row = index / stage.width;
    const int col = index - row * stage.width;
    ppgOppositePixel(stage, rgb, row, col);
}

__global__ void encodeKernel(rawStage stage, const float* rgb, std::uint8_t* rgba) {
    const int index = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    const int count = stage.width * stage.height;
    if (index >= count) {
        return;
    }
    const int row = index / stage.width;
    const int col = index - row * stage.width;
    encodePixel(stage, rgb, rgba, row, col);
}

__global__ void orientKernel(rawStage stage, int orientedWidth, int orientedHeight, const std::uint8_t* source, std::uint8_t* destination) {
    const int index = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    const int count = orientedWidth * orientedHeight;
    if (index >= count) {
        return;
    }
    const int row = index / orientedWidth;
    const int col = index - row * orientedWidth;
    orientPixel(stage.flip, stage.width, stage.height, source, destination, row, col);
}

__global__ void scaleKernel(const std::uint8_t* source, int srcWidth, int srcHeight, std::uint8_t* destination, int dstWidth, int dstHeight) {
    const int index = static_cast<int>(blockIdx.x * blockDim.x + threadIdx.x);
    const int count = dstWidth * dstHeight;
    if (index >= count) {
        return;
    }
    const int row = index / dstWidth;
    const int col = index - row * dstWidth;
    scalePixel(source, srcWidth, srcHeight, destination, dstWidth, dstHeight, col, row);
}

bool finished(int count) {
    if (count <= 0) {
        return false;
    }
    return cudaGetLastError() == cudaSuccess && cudaDeviceSynchronize() == cudaSuccess;
}

}  // namespace

bool probeRawCudaDevice() {
    if (gCudaDevice >= 0) {
        return cudaSetDevice(gCudaDevice) == cudaSuccess;
    }
    int count = 0;
    if (cudaGetDeviceCount(&count) != cudaSuccess || count <= 0) {
        return false;
    }
    int best = -1;
    std::size_t bestFree = 0;
    for (int device = 0; device < count; ++device) {
        cudaDeviceProp properties{};
        if (cudaGetDeviceProperties(&properties, device) != cudaSuccess) {
            continue;
        }
        if (properties.major * 10 + properties.minor < 61) {
            continue;
        }
        if (cudaSetDevice(device) != cudaSuccess) {
            continue;
        }
        std::size_t freeBytes = 0;
        std::size_t totalBytes = 0;
        if (cudaMemGetInfo(&freeBytes, &totalBytes) != cudaSuccess) {
            continue;
        }
        if (best < 0 || freeBytes > bestFree) {
            best = device;
            bestFree = freeBytes;
        }
    }
    if (best < 0 || cudaSetDevice(best) != cudaSuccess) {
        return false;
    }
    gCudaDevice = best;
    return true;
}

rawDeviceStatus developBayerCuda(const bayerFrame& frame, developedImage& image) {
    if (!probeRawCudaDevice()) {
        return rawDeviceStatus::unavailable;
    }
    rawStage stage;
    if (!prepareStage(frame, stage)) {
        return rawDeviceStatus::failed;
    }
    const int stride = frame.stride > 0 ? frame.stride : frame.width;
    const std::size_t pixels = static_cast<std::size_t>(stage.width) * static_cast<std::size_t>(stage.height);
    std::size_t freeBytes = 0;
    std::size_t totalBytes = 0;
    if (cudaMemGetInfo(&freeBytes, &totalBytes) != cudaSuccess) {
        return rawDeviceStatus::failed;
    }
    const std::size_t needed = pixels * 32u;
    if (needed > freeBytes * 7u / 10u) {
        return rawDeviceStatus::unavailable;
    }

    deviceMemory samples;
    deviceMemory pattern;
    deviceMemory rgb;
    deviceMemory sensor;
    deviceMemory oriented;
    deviceMemory scaled;
    if (!allocate(samples, pixels * sizeof(std::uint16_t))) {
        return rawDeviceStatus::failed;
    }
    for (int row = 0; row < stage.height; ++row) {
        const std::uint16_t* from = frame.samples + static_cast<std::size_t>(row) * static_cast<std::size_t>(stride);
        if (cudaMemcpy(samples.as<std::uint16_t>() + static_cast<std::size_t>(row) * static_cast<std::size_t>(stage.width), from,
                       static_cast<std::size_t>(stage.width) * sizeof(std::uint16_t), cudaMemcpyHostToDevice) != cudaSuccess) {
            return rawDeviceStatus::failed;
        }
    }
    if (stage.blackPattern != nullptr) {
        const std::size_t patternCount = static_cast<std::size_t>(stage.blackRows) * static_cast<std::size_t>(stage.blackCols);
        if (!allocate(pattern, patternCount * sizeof(float)) ||
            cudaMemcpy(pattern.as<float>(), stage.blackPattern, patternCount * sizeof(float), cudaMemcpyHostToDevice) != cudaSuccess) {
            return rawDeviceStatus::failed;
        }
        stage.blackPattern = pattern.as<float>();
    }
    if (!allocate(rgb, pixels * 3u * sizeof(float)) || !allocate(sensor, pixels * 4u)) {
        return rawDeviceStatus::failed;
    }

    const int count = stage.width * stage.height;
    const int threads = 256;
    normalizeKernel<<<blocksFor(count), threads>>>(stage, samples.as<std::uint16_t>(), stage.width, rgb.as<float>());
    if (!finished(count)) {
        return rawDeviceStatus::failed;
    }
    borderKernel<<<blocksFor(count), threads>>>(stage, rgb.as<float>());
    if (!finished(count)) {
        return rawDeviceStatus::failed;
    }
    greenKernel<<<blocksFor(count), threads>>>(stage, rgb.as<float>());
    if (!finished(count)) {
        return rawDeviceStatus::failed;
    }
    chromaKernel<<<blocksFor(count), threads>>>(stage, rgb.as<float>());
    if (!finished(count)) {
        return rawDeviceStatus::failed;
    }
    oppositeKernel<<<blocksFor(count), threads>>>(stage, rgb.as<float>());
    if (!finished(count)) {
        return rawDeviceStatus::failed;
    }
    encodeKernel<<<blocksFor(count), threads>>>(stage, rgb.as<float>(), sensor.as<std::uint8_t>());
    if (!finished(count)) {
        return rawDeviceStatus::failed;
    }

    int orientedWidth = 0;
    int orientedHeight = 0;
    orientedSize(stage.flip, stage.width, stage.height, orientedWidth, orientedHeight);
    const int orientedCount = orientedWidth * orientedHeight;
    if (!allocate(oriented, static_cast<std::size_t>(orientedCount) * 4u)) {
        return rawDeviceStatus::failed;
    }
    orientKernel<<<blocksFor(orientedCount), threads>>>(stage, orientedWidth, orientedHeight, sensor.as<std::uint8_t>(), oriented.as<std::uint8_t>());
    if (!finished(orientedCount)) {
        return rawDeviceStatus::failed;
    }

    int dstWidth = 0;
    int dstHeight = 0;
    targetSize(orientedWidth, orientedHeight, stage.maxLongEdge, dstWidth, dstHeight);
    const int dstCount = dstWidth * dstHeight;
    if (!allocate(scaled, static_cast<std::size_t>(dstCount) * 4u)) {
        return rawDeviceStatus::failed;
    }
    scaleKernel<<<blocksFor(dstCount), threads>>>(oriented.as<std::uint8_t>(), orientedWidth, orientedHeight, scaled.as<std::uint8_t>(), dstWidth, dstHeight);
    if (!finished(dstCount)) {
        return rawDeviceStatus::failed;
    }

    image.rgba.assign(static_cast<std::size_t>(dstCount) * 4u, 0);
    if (cudaMemcpy(image.rgba.data(), scaled.as<std::uint8_t>(), image.rgba.size(), cudaMemcpyDeviceToHost) != cudaSuccess) {
        return rawDeviceStatus::failed;
    }
    image.width = dstWidth;
    image.height = dstHeight;
    image.sourceWidth = orientedWidth;
    image.sourceHeight = orientedHeight;
    image.path = rawDevelopPath::cuda;
    return rawDeviceStatus::ok;
}

}  // namespace pickpick::win
