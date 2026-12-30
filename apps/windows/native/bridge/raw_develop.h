// version: 1.1
// author: wilbur
// decription: pickpick-raw-cuda-v1 的 Bayer 显影公式与相机白平衡校验，CPU 与 CUDA 共用

#pragma once

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <vector>

#if defined(__CUDACC__)
#define PICKPICK_HD __host__ __device__
#else
#define PICKPICK_HD
#endif

namespace pickpick::win {

// 冻结的管道名。显示和 rawDecode 都走这里，不读内嵌 JPEG，也不调用 dcraw_process。
inline constexpr const char* rawPipelineVersion = "pickpick-raw-cuda-v1";

enum class rawDevelopPath { cpu, cuda };

enum class rawDeviceStatus { ok, unavailable, failed };

// PICKPICK_RAW 不合法。错误文本为 UTF-8，限制在 511 字节内，包含变量名、合法值与截断后的实际值。
class rawConfigFailure : public std::invalid_argument {
public:
    explicit rawConfigFailure(const std::string& message) : std::invalid_argument(message) {}
};

// LibRaw 拆包后的裁切 Bayer。samples 行距是 stride 个 uint16；0 表示等于 width。
// flip 使用 LibRaw 的 0–7 位域（5–8 对应的方向会交换宽高）。blackPattern 按行优先，可为空。
struct bayerFrame {
    const std::uint16_t* samples = nullptr;
    int stride = 0;
    int width = 0;
    int height = 0;
    unsigned filters = 0;
    float black = 0.f;
    float channelBlack[4] = {};
    int blackRows = 0;
    int blackCols = 0;
    const float* blackPattern = nullptr;
    float white = 1.f;
    float camMul[4] = {1.f, 1.f, 1.f, 1.f};
    float rgbCam[3][4] = {{1.f, 0.f, 0.f, 0.f}, {0.f, 1.f, 0.f, 0.f}, {0.f, 0.f, 1.f, 0.f}};
    int flip = 0;
    int maxLongEdge = 0;
};

struct developedImage {
    std::vector<std::uint8_t> rgba;
    int width = 0;
    int height = 0;
    int sourceWidth = 0;
    int sourceHeight = 0;
    rawDevelopPath path = rawDevelopPath::cpu;
};

struct rawStage {
    int width = 0;
    int height = 0;
    unsigned filters = 0;
    float black = 0.f;
    float channelBlack[4] = {};
    int blackRows = 0;
    int blackCols = 0;
    float whiteScale = 1.f;
    float mul[4] = {1.f, 1.f, 1.f, 1.f};
    float rgbCam[3][4] = {{1.f, 0.f, 0.f, 0.f}, {0.f, 1.f, 0.f, 0.f}, {0.f, 0.f, 1.f, 0.f}};
    int flip = 0;
    int maxLongEdge = 0;
    const float* blackPattern = nullptr;
};

PICKPICK_HD inline int rawColorIndex(int row, int col, unsigned filters) {
    return static_cast<int>((filters >> (((((row << 1) & 14) | (col & 1)) << 1))) & 3);
}

// PPG 把两路绿色合成一个通道。白平衡仍使用原始的 0–3 下标。
PICKPICK_HD inline int collapsedColor(int row, int col, unsigned filters) {
    const int color = rawColorIndex(row, col, filters);
    return color == 3 ? 1 : color;
}

PICKPICK_HD inline int normalizeFlip(int flip) {
    if (flip >= 90 || flip <= -90) {
        switch ((flip + 3600) % 360) {
            case 270:
                return 5;
            case 180:
                return 3;
            case 90:
                return 6;
            default:
                break;
        }
    }
    if (flip < 0 || flip > 7) {
        return 0;
    }
    return flip;
}

PICKPICK_HD inline void orientedSize(int flip, int width, int height, int& outWidth, int& outHeight) {
    if ((flip & 4) != 0) {
        outWidth = height;
        outHeight = width;
    } else {
        outWidth = width;
        outHeight = height;
    }
}

// 与 LibRaw flip_index 相同：输出坐标对应的传感器坐标。方向只在这里应用一次。
PICKPICK_HD inline void flipSource(int flip, int width, int height, int dstRow, int dstCol, int& srcRow, int& srcCol) {
    int row = dstRow;
    int col = dstCol;
    if ((flip & 4) != 0) {
        const int swapped = row;
        row = col;
        col = swapped;
    }
    if ((flip & 2) != 0) {
        row = height - 1 - row;
    }
    if ((flip & 1) != 0) {
        col = width - 1 - col;
    }
    srcRow = row;
    srcCol = col;
}

// 长边公式与 Mac imageSource::computeTarget 相同：整数四舍五入，结果不超过 maxLongEdge。
PICKPICK_HD inline void targetSize(int srcWidth, int srcHeight, int maxLongEdge, int& dstWidth, int& dstHeight) {
    if (srcWidth <= 0 || srcHeight <= 0) {
        dstWidth = 0;
        dstHeight = 0;
        return;
    }
    if (maxLongEdge <= 0 || (srcWidth >= srcHeight ? srcWidth : srcHeight) <= maxLongEdge) {
        dstWidth = srcWidth;
        dstHeight = srcHeight;
        return;
    }
    const int longEdge = srcWidth >= srcHeight ? srcWidth : srcHeight;
    const int targetLong = longEdge < maxLongEdge ? longEdge : maxLongEdge;
    if (srcWidth >= srcHeight) {
        dstWidth = targetLong;
        const long long rounded = (static_cast<long long>(srcHeight) * targetLong + longEdge / 2) / longEdge;
        int height = static_cast<int>(rounded);
        if (height < 1) {
            height = 1;
        }
        if (height > srcHeight) {
            height = srcHeight;
        }
        dstHeight = height;
    } else {
        dstHeight = targetLong;
        const long long rounded = (static_cast<long long>(srcWidth) * targetLong + longEdge / 2) / longEdge;
        int width = static_cast<int>(rounded);
        if (width < 1) {
            width = 1;
        }
        if (width > srcWidth) {
            width = srcWidth;
        }
        dstWidth = width;
    }
}

// 三色 Bayer 的第二个绿色增益允许为零，此时沿用第一个绿色增益。
inline bool rawCameraWhiteBalanceValid(const float camMul[4]) {
    for (int channel = 0; channel < 3; ++channel) {
        if (!std::isfinite(camMul[channel]) || !(camMul[channel] > 0.f)) {
            return false;
        }
    }
    if (camMul[3] != 0.f && (!std::isfinite(camMul[3]) || !(camMul[3] > 0.f))) {
        return false;
    }
    const float green = camMul[1];
    for (int channel = 0; channel < 4; ++channel) {
        const float gain = (channel == 3 && camMul[3] == 0.f) ? green : camMul[channel];
        const float normalized = gain / green;
        if (!std::isfinite(normalized) || !(normalized > 0.f)) {
            return false;
        }
    }
    return true;
}

inline bool prepareStage(const bayerFrame& frame, rawStage& stage) {
    if (frame.samples == nullptr || frame.width < 3 || frame.height < 3 || frame.filters <= 1000) {
        return false;
    }
    if (!(frame.white > frame.black)) {
        return false;
    }
    if (!rawCameraWhiteBalanceValid(frame.camMul)) {
        return false;
    }
    stage.width = frame.width;
    stage.height = frame.height;
    stage.filters = frame.filters;
    stage.black = frame.black;
    for (int channel = 0; channel < 4; ++channel) {
        stage.channelBlack[channel] = frame.channelBlack[channel];
    }
    stage.blackRows = frame.blackRows;
    stage.blackCols = frame.blackCols;
    stage.blackPattern = frame.blackPattern;
    if (stage.blackRows <= 0 || stage.blackCols <= 0 || stage.blackPattern == nullptr) {
        stage.blackRows = 0;
        stage.blackCols = 0;
        stage.blackPattern = nullptr;
    }
    stage.whiteScale = 1.f / (frame.white - frame.black);
    const float green = frame.camMul[1];
    for (int channel = 0; channel < 4; ++channel) {
        float gain = frame.camMul[channel];
        if (channel == 3 && gain == 0.f) {
            gain = green;
        }
        stage.mul[channel] = gain / green;
    }
    for (int row = 0; row < 3; ++row) {
        for (int col = 0; col < 4; ++col) {
            stage.rgbCam[row][col] = frame.rgbCam[row][col];
        }
    }
    stage.flip = normalizeFlip(frame.flip);
    stage.maxLongEdge = frame.maxLongEdge;
    return true;
}

PICKPICK_HD inline float sampleLinear(const rawStage& stage, const std::uint16_t* samples, int stride, int row, int col) {
    const int color = rawColorIndex(row, col, stage.filters);
    float black = stage.black + stage.channelBlack[color];
    if (stage.blackPattern != nullptr) {
        const int patternRow = row % stage.blackRows;
        const int patternCol = col % stage.blackCols;
        black += stage.blackPattern[patternRow * stage.blackCols + patternCol];
    }
    float value = (static_cast<float>(samples[row * stride + col]) - black) * stage.whiteScale;
    if (value < 0.f) {
        value = 0.f;
    }
    if (value > 1.f) {
        value = 1.f;
    }
    return value * stage.mul[color];
}

PICKPICK_HD inline float* pixelAt(float* rgb, int width, int row, int col) {
    return rgb + (static_cast<std::size_t>(row) * static_cast<std::size_t>(width) + static_cast<std::size_t>(col)) * 3;
}

PICKPICK_HD inline const float* pixelAt(const float* rgb, int width, int row, int col) {
    return rgb + (static_cast<std::size_t>(row) * static_cast<std::size_t>(width) + static_cast<std::size_t>(col)) * 3;
}

PICKPICK_HD inline void normalizePixel(const rawStage& stage, const std::uint16_t* samples, int stride, float* rgb, int row, int col) {
    const int color = collapsedColor(row, col, stage.filters);
    float* pixel = pixelAt(rgb, stage.width, row, col);
    pixel[0] = 0.f;
    pixel[1] = 0.f;
    pixel[2] = 0.f;
    pixel[color] = sampleLinear(stage, samples, stride, row, col);
}

PICKPICK_HD inline void borderPixel(const rawStage& stage, float* rgb, int row, int col) {
    if (row >= 3 && col >= 3 && row < stage.height - 3 && col < stage.width - 3) {
        return;
    }
    float sum[3] = {};
    float count[3] = {};
    for (int y = row - 1; y <= row + 1; ++y) {
        if (y < 0 || y >= stage.height) {
            continue;
        }
        for (int x = col - 1; x <= col + 1; ++x) {
            if (x < 0 || x >= stage.width) {
                continue;
            }
            const int color = collapsedColor(y, x, stage.filters);
            sum[color] += pixelAt(rgb, stage.width, y, x)[color];
            count[color] += 1.f;
        }
    }
    const int self = collapsedColor(row, col, stage.filters);
    float* pixel = pixelAt(rgb, stage.width, row, col);
    for (int color = 0; color < 3; ++color) {
        if (color != self && count[color] > 0.f) {
            pixel[color] = sum[color] / count[color];
        }
    }
}

PICKPICK_HD inline float ulim(float value, float left, float right) {
    const float lo = left < right ? left : right;
    const float hi = left < right ? right : left;
    if (value < lo) {
        return lo;
    }
    if (value > hi) {
        return hi;
    }
    return value;
}

PICKPICK_HD inline float absDiff(float left, float right) {
    const float delta = left - right;
    return delta < 0.f ? -delta : delta;
}

PICKPICK_HD inline void ppgGreenPixel(const rawStage& stage, float* rgb, int row, int col) {
    if (row < 3 || col < 3 || row >= stage.height - 3 || col >= stage.width - 3) {
        return;
    }
    if (collapsedColor(row, col, stage.filters) == 1) {
        return;
    }
    const int color = collapsedColor(row, col, stage.filters);
    const float center = pixelAt(rgb, stage.width, row, col)[color];
    float bestGuess = 0.f;
    float bestLo = 0.f;
    float bestHi = 0.f;
    float bestDiff = 0.f;
    bool chosen = false;
    const int stepRow[2] = {0, 1};
    const int stepCol[2] = {1, 0};
    for (int direction = 0; direction < 2; ++direction) {
        const int dRow = stepRow[direction];
        const int dCol = stepCol[direction];
        const float greenNear = pixelAt(rgb, stage.width, row - dRow, col - dCol)[1];
        const float greenFar = pixelAt(rgb, stage.width, row + dRow, col + dCol)[1];
        const float colorNear = pixelAt(rgb, stage.width, row - 2 * dRow, col - 2 * dCol)[color];
        const float colorFar = pixelAt(rgb, stage.width, row + 2 * dRow, col + 2 * dCol)[color];
        const float greenOuterNear = pixelAt(rgb, stage.width, row - 3 * dRow, col - 3 * dCol)[1];
        const float greenOuterFar = pixelAt(rgb, stage.width, row + 3 * dRow, col + 3 * dCol)[1];
        const float guess = ((greenNear + center + greenFar) * 2.f - colorNear - colorFar) * 0.25f;
        const float diff = (absDiff(colorNear, center) + absDiff(colorFar, center) + absDiff(greenNear, greenFar)) * 3.f +
                           (absDiff(greenOuterFar, greenFar) + absDiff(greenOuterNear, greenNear)) * 2.f;
        if (!chosen || diff < bestDiff) {
            chosen = true;
            bestDiff = diff;
            bestGuess = guess;
            bestLo = greenNear;
            bestHi = greenFar;
        }
    }
    pixelAt(rgb, stage.width, row, col)[1] = ulim(bestGuess, bestLo, bestHi);
}

PICKPICK_HD inline float clipPositive(float value) { return value < 0.f ? 0.f : value; }

PICKPICK_HD inline void ppgChromaAtGreen(const rawStage& stage, float* rgb, int row, int col) {
    if (row < 1 || col < 1 || row >= stage.height - 1 || col >= stage.width - 1) {
        return;
    }
    if (collapsedColor(row, col, stage.filters) != 1) {
        return;
    }
    float* pixel = pixelAt(rgb, stage.width, row, col);
    const float green = pixel[1];
    const int horizontal = collapsedColor(row, col + 1, stage.filters);
    const float horizontalValue = (pixelAt(rgb, stage.width, row, col - 1)[horizontal] + pixelAt(rgb, stage.width, row, col + 1)[horizontal] +
                                   2.f * green - pixelAt(rgb, stage.width, row, col - 1)[1] - pixelAt(rgb, stage.width, row, col + 1)[1]) *
                                  0.5f;
    pixel[horizontal] = clipPositive(horizontalValue);
    const int vertical = 2 - horizontal;
    const float verticalValue = (pixelAt(rgb, stage.width, row - 1, col)[vertical] + pixelAt(rgb, stage.width, row + 1, col)[vertical] + 2.f * green -
                                 pixelAt(rgb, stage.width, row - 1, col)[1] - pixelAt(rgb, stage.width, row + 1, col)[1]) *
                                0.5f;
    pixel[vertical] = clipPositive(verticalValue);
}

PICKPICK_HD inline void ppgOppositePixel(const rawStage& stage, float* rgb, int row, int col) {
    if (row < 1 || col < 1 || row >= stage.height - 1 || col >= stage.width - 1) {
        return;
    }
    const int self = collapsedColor(row, col, stage.filters);
    if (self == 1) {
        return;
    }
    const int missing = 2 - self;
    const float green = pixelAt(rgb, stage.width, row, col)[1];
    const int rowStep[2] = {-1, -1};
    const int colStep[2] = {-1, 1};
    const int rowStepFar[2] = {1, 1};
    const int colStepFar[2] = {1, -1};
    float diff[2];
    float guess[2];
    for (int direction = 0; direction < 2; ++direction) {
        const float nearColor = pixelAt(rgb, stage.width, row + rowStep[direction], col + colStep[direction])[missing];
        const float farColor = pixelAt(rgb, stage.width, row + rowStepFar[direction], col + colStepFar[direction])[missing];
        const float nearGreen = pixelAt(rgb, stage.width, row + rowStep[direction], col + colStep[direction])[1];
        const float farGreen = pixelAt(rgb, stage.width, row + rowStepFar[direction], col + colStepFar[direction])[1];
        diff[direction] = absDiff(nearColor, farColor) + absDiff(nearGreen, green) + absDiff(farGreen, green);
        guess[direction] = nearColor + farColor + 2.f * green - nearGreen - farGreen;
    }
    float value;
    if (diff[0] != diff[1]) {
        value = (diff[0] > diff[1] ? guess[1] : guess[0]) * 0.5f;
    } else {
        value = (guess[0] + guess[1]) * 0.25f;
    }
    pixelAt(rgb, stage.width, row, col)[missing] = clipPositive(value);
}

// IEC 61966-2-1 的 sRGB 编码，用来把线性光写成 8 位码值。不是 LibRaw 默认的 2.222。
PICKPICK_HD inline float linearToSrgb(float value) {
    if (value <= 0.0031308f) {
        return 12.92f * value;
    }
    return 1.055f * powf(value, 1.f / 2.4f) - 0.055f;
}

PICKPICK_HD inline int quantize8(float encoded) {
    int value = static_cast<int>(floorf(encoded * 255.f + 0.5f));
    if (value < 0) {
        return 0;
    }
    if (value > 255) {
        return 255;
    }
    return value;
}

PICKPICK_HD inline void encodePixel(const rawStage& stage, const float* rgb, std::uint8_t* rgba, int row, int col) {
    const float* pixel = pixelAt(rgb, stage.width, row, col);
    float channels[3];
    for (int out = 0; out < 3; ++out) {
        float value = stage.rgbCam[out][0] * pixel[0] + stage.rgbCam[out][1] * pixel[1] + stage.rgbCam[out][2] * pixel[2];
        if (value < 0.f) {
            value = 0.f;
        }
        if (value > 1.f) {
            value = 1.f;
        }
        channels[out] = value;
    }
    std::uint8_t* destination = rgba + (static_cast<std::size_t>(row) * static_cast<std::size_t>(stage.width) + static_cast<std::size_t>(col)) * 4;
    destination[0] = static_cast<std::uint8_t>(quantize8(linearToSrgb(channels[0])));
    destination[1] = static_cast<std::uint8_t>(quantize8(linearToSrgb(channels[1])));
    destination[2] = static_cast<std::uint8_t>(quantize8(linearToSrgb(channels[2])));
    destination[3] = 255;
}

PICKPICK_HD inline void orientPixel(int flip, int width, int height, const std::uint8_t* source, std::uint8_t* destination, int row, int col) {
    int srcRow = 0;
    int srcCol = 0;
    flipSource(flip, width, height, row, col, srcRow, srcCol);
    const std::uint8_t* from = source + (static_cast<std::size_t>(srcRow) * static_cast<std::size_t>(width) + static_cast<std::size_t>(srcCol)) * 4;
    std::uint8_t* to = destination + (static_cast<std::size_t>(row) * static_cast<std::size_t>(((flip & 4) != 0) ? height : width) + static_cast<std::size_t>(col)) * 4;
    to[0] = from[0];
    to[1] = from[1];
    to[2] = from[2];
    to[3] = from[3];
}

// 区域平均。重叠用源宽高与目标宽高的整数单位，CPU 与 CUDA 的加总顺序都是行优先。
PICKPICK_HD inline int areaChannel(const std::uint8_t* source, int srcWidth, int srcHeight, int dstWidth, int dstHeight, int x, int y, int channel) {
    const long long columnStart = static_cast<long long>(x) * srcWidth;
    const long long columnEnd = static_cast<long long>(x + 1) * srcWidth;
    const long long rowStart = static_cast<long long>(y) * srcHeight;
    const long long rowEnd = static_cast<long long>(y + 1) * srcHeight;
    const int ix0 = static_cast<int>(columnStart / dstWidth);
    const int ix1 = static_cast<int>((columnEnd - 1) / dstWidth);
    const int iy0 = static_cast<int>(rowStart / dstHeight);
    const int iy1 = static_cast<int>((rowEnd - 1) / dstHeight);
    double sum = 0.0;
    for (int iy = iy0; iy <= iy1; ++iy) {
        const long long sy0 = static_cast<long long>(iy) * dstHeight;
        const long long sy1 = sy0 + dstHeight;
        const long long overlapY = (rowEnd < sy1 ? rowEnd : sy1) - (rowStart > sy0 ? rowStart : sy0);
        if (overlapY <= 0) {
            continue;
        }
        for (int ix = ix0; ix <= ix1; ++ix) {
            const long long sx0 = static_cast<long long>(ix) * dstWidth;
            const long long sx1 = sx0 + dstWidth;
            const long long overlapX = (columnEnd < sx1 ? columnEnd : sx1) - (columnStart > sx0 ? columnStart : sx0);
            if (overlapX <= 0) {
                continue;
            }
            const int pixel = source[(static_cast<std::size_t>(iy) * static_cast<std::size_t>(srcWidth) + static_cast<std::size_t>(ix)) * 4 +
                                     static_cast<std::size_t>(channel)];
            sum += static_cast<double>(pixel) * static_cast<double>(overlapX) * static_cast<double>(overlapY);
        }
    }
    const double total = static_cast<double>(srcWidth) * static_cast<double>(srcHeight);
    const double value = total > 0.0 ? sum / total : 0.0;
    int rounded = static_cast<int>(value + 0.5);
    if (rounded < 0) {
        return 0;
    }
    if (rounded > 255) {
        return 255;
    }
    return rounded;
}

PICKPICK_HD inline void scalePixel(const std::uint8_t* source, int srcWidth, int srcHeight, std::uint8_t* destination, int dstWidth, int dstHeight,
                                   int x, int y) {
    std::uint8_t* pixel = destination + (static_cast<std::size_t>(y) * static_cast<std::size_t>(dstWidth) + static_cast<std::size_t>(x)) * 4;
    pixel[0] = static_cast<std::uint8_t>(areaChannel(source, srcWidth, srcHeight, dstWidth, dstHeight, x, y, 0));
    pixel[1] = static_cast<std::uint8_t>(areaChannel(source, srcWidth, srcHeight, dstWidth, dstHeight, x, y, 1));
    pixel[2] = static_cast<std::uint8_t>(areaChannel(source, srcWidth, srcHeight, dstWidth, dstHeight, x, y, 2));
    pixel[3] = 255;
}

void developBayerCpu(const bayerFrame& frame, developedImage& image);
rawDeviceStatus developBayerCuda(const bayerFrame& frame, developedImage& image);
bool probeRawCudaDevice();

// 只调用 LibRaw 的 open_file 与 unpack。GPU 失败时本次调用改用 CPU 再算这一张。
developedImage developRawFile(const std::string& utf8Path, int maxLongEdge);
int rawGpuFallbackCount();

}  // namespace pickpick::win
