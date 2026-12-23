// version: 1.0
// author: wilbur
// decription: 对齐后的有效掩码、亮度校正、SSIM 图与滑动窗口统计

#include "structureOps.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <vector>
#include <opencv2/imgproc.hpp>

namespace pickpick::similarity {
namespace {

// 一组滑动窗口的统计，没有可统计窗口时 minSsim 为 -1
struct windowSummary {
    double minSsim = -1;
    int windows = 0;
    int lowWindows = 0;
    int skippedWindows = 0;
    double largestLowArea = 0;
};

// 参考图坐标系下的源图与腐蚀后的有效掩码
struct alignedRegion {
    cv::Mat moved;
    cv::Mat valid;
    double overlap = 0;
};

cv::Mat toUnitRange(const cv::Mat& gray) {
    cv::Mat result;
    gray.convertTo(result, CV_32F, 1.0 / 255.0);
    return result;
}

alignedRegion alignRegion(const cv::Mat& sourceGray, const cv::Size& referenceSize, const cv::Matx23d& matrix, int maskErosion) {
    alignedRegion region;
    const cv::Mat source = toUnitRange(sourceGray);
    cv::warpAffine(source, region.moved, matrix, referenceSize, cv::INTER_LINEAR, cv::BORDER_CONSTANT, cv::Scalar(0));

    cv::Mat warpedMask;
    cv::warpAffine(cv::Mat(source.size(), CV_32F, cv::Scalar(1)), warpedMask, matrix, referenceSize, cv::INTER_LINEAR,
                   cv::BORDER_CONSTANT, cv::Scalar(0));
    cv::Mat mask = warpedMask >= 0.99999;
    mask /= 255;
    region.overlap = cv::mean(mask)[0];

    cv::Mat eroded;
    cv::erode(mask, eroded, cv::Mat::ones(maskErosion, maskErosion, CV_8U), cv::Point(-1, -1), 1, cv::BORDER_CONSTANT,
              cv::Scalar(0));
    region.valid = eroded > 0;
    region.valid /= 255;
    return region;
}

std::vector<float> maskedValues(const cv::Mat& image, const cv::Mat& valid) {
    std::vector<float> values;
    values.reserve(static_cast<std::size_t>(cv::countNonZero(valid)));
    for (int row = 0; row < image.rows; ++row) {
        const float* pixels = image.ptr<float>(row);
        const uchar* flags = valid.ptr<uchar>(row);
        for (int column = 0; column < image.cols; ++column) {
            if (flags[column] != 0) {
                values.push_back(pixels[column]);
            }
        }
    }
    return values;
}

// 线性插值分位数；values 的元素顺序会被打乱
float quantileOf(std::vector<float>& values, double fraction) {
    const double position = fraction * static_cast<double>(values.size() - 1);
    const std::size_t lower = static_cast<std::size_t>(std::floor(position));
    const std::size_t upper = static_cast<std::size_t>(std::ceil(position));
    std::nth_element(values.begin(), values.begin() + static_cast<std::ptrdiff_t>(lower), values.end());
    const float low = values[lower];
    if (upper == lower) {
        return low;
    }
    const float high = *std::min_element(values.begin() + static_cast<std::ptrdiff_t>(lower) + 1, values.end());
    return low + static_cast<float>(position - static_cast<double>(lower)) * (high - low);
}

void correctLuminance(cv::Mat& moved, const cv::Mat& reference, const cv::Mat& valid, const structureConfig& config,
                      double& gain, double& offset) {
    std::vector<float> movedValues = maskedValues(moved, valid);
    std::vector<float> referenceValues = maskedValues(reference, valid);
    const float movedLow = quantileOf(movedValues, 0.1);
    const float movedMedian = quantileOf(movedValues, 0.5);
    const float movedHigh = quantileOf(movedValues, 0.9);
    const float referenceLow = quantileOf(referenceValues, 0.1);
    const float referenceMedian = quantileOf(referenceValues, 0.5);
    const float referenceHigh = quantileOf(referenceValues, 0.9);

    gain = 1;
    const double movedSpread = static_cast<double>(movedHigh) - movedLow;
    const double referenceSpread = static_cast<double>(referenceHigh) - referenceLow;
    if (std::min(movedSpread, referenceSpread) >= config.minSpreadForGain) {
        gain = std::clamp(referenceSpread / movedSpread, config.minGain, config.maxGain);
    }
    offset = std::clamp(static_cast<double>(referenceMedian) - gain * movedMedian, -config.maxOffset, config.maxOffset);

    const cv::Mat scaled = gain * moved + offset;
    cv::Mat bounded;
    cv::max(scaled, 0.0, bounded);
    cv::Mat corrected;
    cv::min(bounded, 1.0, corrected);
    moved = corrected;
}

cv::Mat ssimMap(const cv::Mat& moved, const cv::Mat& reference, const structureConfig& config) {
    const cv::Size window(config.ssimWindow, config.ssimWindow);
    const cv::Mat movedSquared = moved.mul(moved);
    const cv::Mat referenceSquared = reference.mul(reference);
    const cv::Mat cross = moved.mul(reference);

    cv::Mat muMoved;
    cv::Mat muReference;
    cv::Mat muMovedSquared;
    cv::Mat muReferenceSquared;
    cv::Mat muCross;
    cv::GaussianBlur(moved, muMoved, window, config.ssimSigma);
    cv::GaussianBlur(reference, muReference, window, config.ssimSigma);
    cv::GaussianBlur(movedSquared, muMovedSquared, window, config.ssimSigma);
    cv::GaussianBlur(referenceSquared, muReferenceSquared, window, config.ssimSigma);
    cv::GaussianBlur(cross, muCross, window, config.ssimSigma);

    const cv::Mat meanMovedSquared = muMoved.mul(muMoved);
    const cv::Mat meanReferenceSquared = muReference.mul(muReference);
    const cv::Mat muProduct = muMoved.mul(muReference);

    cv::Mat varianceMoved = muMovedSquared - meanMovedSquared;
    cv::Mat varianceMovedBounded;
    cv::max(varianceMoved, 0.0, varianceMovedBounded);
    cv::Mat varianceReference = muReferenceSquared - meanReferenceSquared;
    cv::Mat varianceReferenceBounded;
    cv::max(varianceReference, 0.0, varianceReferenceBounded);
    const cv::Mat covariance = muCross - muProduct;

    const cv::Mat numerator = (2.0 * muProduct + config.ssimC1).mul(2.0 * covariance + config.ssimC2);
    const cv::Mat denominator =
        (meanMovedSquared + meanReferenceSquared + config.ssimC1).mul(varianceMovedBounded + varianceReferenceBounded + config.ssimC2);

    cv::Mat ssim;
    cv::divide(numerator, denominator, ssim);
    cv::Mat lowerBounded;
    cv::max(ssim, -1.0, lowerBounded);
    cv::Mat clipped;
    cv::min(lowerBounded, 1.0, clipped);
    return clipped;
}

cv::Mat gradientEnergy(const cv::Mat& image) {
    cv::Mat horizontal;
    cv::Mat vertical;
    cv::Sobel(image, horizontal, CV_32F, 1, 0, 3, 0.125);
    cv::Sobel(image, vertical, CV_32F, 0, 1, 3, 0.125);
    return horizontal.mul(horizontal) + vertical.mul(vertical);
}

// 窗口位置网格上最大 8 连通低相似区域的外接矩形面积，按有效窗口占比折算为有效重叠面积的比例
double largestLowArea(const std::vector<char>& lowGrid, int side, int span, int divisions, int counted) {
    if (counted == 0) {
        return 0;
    }
    std::vector<char> seen(lowGrid.size(), 0);
    std::vector<int> stack;
    double best = 0;
    for (int start = 0; start < side * side; ++start) {
        if (lowGrid[static_cast<std::size_t>(start)] == 0 || seen[static_cast<std::size_t>(start)] != 0) {
            continue;
        }
        int minRow = side;
        int maxRow = -1;
        int minColumn = side;
        int maxColumn = -1;
        stack.push_back(start);
        seen[static_cast<std::size_t>(start)] = 1;
        while (!stack.empty()) {
            const int cell = stack.back();
            stack.pop_back();
            const int row = cell / side;
            const int column = cell % side;
            minRow = std::min(minRow, row);
            maxRow = std::max(maxRow, row);
            minColumn = std::min(minColumn, column);
            maxColumn = std::max(maxColumn, column);
            for (int rowStep = -1; rowStep <= 1; ++rowStep) {
                for (int columnStep = -1; columnStep <= 1; ++columnStep) {
                    const int nextRow = row + rowStep;
                    const int nextColumn = column + columnStep;
                    if (nextRow < 0 || nextRow >= side || nextColumn < 0 || nextColumn >= side) {
                        continue;
                    }
                    const std::size_t next = static_cast<std::size_t>(nextRow * side + nextColumn);
                    if (lowGrid[next] != 0 && seen[next] == 0) {
                        seen[next] = 1;
                        stack.push_back(static_cast<int>(next));
                    }
                }
            }
        }
        const double width = static_cast<double>(maxColumn - minColumn + span) / divisions;
        const double height = static_cast<double>(maxRow - minRow + span) / divisions;
        best = std::max(best, width * height);
    }
    const double validFraction = static_cast<double>(counted) / static_cast<double>(side * side);
    return std::min(1.0, best / std::max(validFraction, 1e-6));
}

windowSummary scanWindows(const cv::Mat& ssim, const cv::Mat& energyReference, const cv::Mat& energyMoved,
                          const cv::Mat& valid, int divisions, int span, double minTexture, const structureConfig& config) {
    windowSummary summary;
    cv::Mat validFloat;
    valid.convertTo(validFloat, CV_32F);
    cv::Mat sumSsim;
    cv::Mat sumEnergyReference;
    cv::Mat sumEnergyMoved;
    cv::Mat sumValid;
    cv::integral(ssim.mul(validFloat), sumSsim, CV_64F);
    cv::integral(energyReference.mul(validFloat), sumEnergyReference, CV_64F);
    cv::integral(energyMoved.mul(validFloat), sumEnergyMoved, CV_64F);
    cv::integral(valid, sumValid, CV_32S);

    const auto sumOf = [](const cv::Mat& integral, int top, int left, int bottom, int right) {
        return integral.at<double>(bottom, right) - integral.at<double>(bottom, left) - integral.at<double>(top, right) +
               integral.at<double>(top, left);
    };
    const auto countOf = [](const cv::Mat& integral, int top, int left, int bottom, int right) {
        return integral.at<int>(bottom, right) - integral.at<int>(bottom, left) - integral.at<int>(top, right) +
               integral.at<int>(top, left);
    };

    const int width = ssim.cols;
    const int height = ssim.rows;
    const int side = divisions - span + 1;
    std::vector<char> lowGrid(static_cast<std::size_t>(side) * static_cast<std::size_t>(side), 0);
    for (int row = 0; row <= divisions - span; ++row) {
        const int top = row * height / divisions;
        const int bottom = (row + span) * height / divisions;
        for (int column = 0; column <= divisions - span; ++column) {
            const int left = column * width / divisions;
            const int right = (column + span) * width / divisions;
            const int area = (bottom - top) * (right - left);
            const int validPixels = countOf(sumValid, top, left, bottom, right);
            if (area <= 0 || validPixels == 0 || static_cast<double>(validPixels) < config.minWindowValidFraction * area) {
                ++summary.skippedWindows;
                continue;
            }
            const double referenceTexture = std::sqrt(sumOf(sumEnergyReference, top, left, bottom, right) / validPixels);
            const double movedTexture = std::sqrt(sumOf(sumEnergyMoved, top, left, bottom, right) / validPixels);
            if (std::max(referenceTexture, movedTexture) < minTexture) {
                ++summary.skippedWindows;
                continue;
            }
            const double mean = sumOf(sumSsim, top, left, bottom, right) / validPixels;
            summary.minSsim = summary.windows == 0 ? mean : std::min(summary.minSsim, mean);
            ++summary.windows;
            if (mean < config.conflictWindowThreshold) {
                ++summary.lowWindows;
                lowGrid[static_cast<std::size_t>(row * side + column)] = 1;
            }
        }
    }
    summary.largestLowArea = largestLowArea(lowGrid, side, span, divisions, summary.windows);
    return summary;
}

// 把对齐后的两幅图缩小后重新计算 SSIM 与窗口统计
void evaluateCoarseScale(const cv::Mat& moved, const cv::Mat& reference, const cv::Mat& valid, const structureConfig& config,
                         alignedStructure& result) {
    const int divisor = config.coarseScaleDivisor;
    if (divisor <= 1) {
        return;
    }
    const cv::Size smallSize(std::max(1, moved.cols / divisor), std::max(1, moved.rows / divisor));
    if (smallSize.width < 16 || smallSize.height < 16) {
        return;
    }
    cv::Mat movedSmall;
    cv::Mat referenceSmall;
    cv::Mat validFloat;
    cv::Mat validSmallFloat;
    cv::resize(moved, movedSmall, smallSize, 0, 0, cv::INTER_AREA);
    cv::resize(reference, referenceSmall, smallSize, 0, 0, cv::INTER_AREA);
    valid.convertTo(validFloat, CV_32F);
    cv::resize(validFloat, validSmallFloat, smallSize, 0, 0, cv::INTER_AREA);
    cv::Mat validSmall = validSmallFloat >= 0.999f;
    validSmall /= 255;

    int erosion = std::max(1, config.maskErosion / divisor);
    if (erosion % 2 == 0) {
        erosion += 1;
    }
    cv::Mat eroded;
    cv::erode(validSmall, eroded, cv::Mat::ones(erosion, erosion, CV_8U), cv::Point(-1, -1), 1, cv::BORDER_CONSTANT, cv::Scalar(0));
    if (cv::countNonZero(eroded) == 0) {
        return;
    }

    const cv::Mat ssim = ssimMap(movedSmall, referenceSmall, config);
    result.coarseMeanSsim = cv::mean(ssim, eroded)[0];
    const windowSummary windows = scanWindows(ssim, gradientEnergy(referenceSmall), gradientEnergy(movedSmall), eroded,
                                             config.fineWindowDivisions, config.fineWindowSpan, config.minWindowTexture / divisor,
                                             config);
    result.coarseMinSsim = windows.minSsim;
    result.coarseScaleWindows = windows.windows;
    result.coarseChangedArea = windows.largestLowArea;
}

}  // namespace

alignedStructure evaluateAligned(const cv::Mat& sourceGray, const cv::Mat& referenceGray, const cv::Matx23d& matrix,
                                 const structureConfig& config) {
    alignedStructure result;
    alignedRegion region = alignRegion(sourceGray, referenceGray.size(), matrix, config.maskErosion);
    result.overlap = region.overlap;
    if (cv::countNonZero(region.valid) == 0) {
        return result;
    }

    const cv::Mat reference = toUnitRange(referenceGray);
    correctLuminance(region.moved, reference, region.valid, config, result.luminanceGain, result.luminanceOffset);

    const cv::Mat ssim = ssimMap(region.moved, reference, config);
    result.meanSsim = cv::mean(ssim, region.valid)[0];

    const cv::Mat energyReference = gradientEnergy(reference);
    const cv::Mat energyMoved = gradientEnergy(region.moved);
    const windowSummary coarse = scanWindows(ssim, energyReference, energyMoved, region.valid, config.coarseWindowDivisions,
                                             config.coarseWindowSpan, config.minWindowTexture, config);
    const windowSummary fine = scanWindows(ssim, energyReference, energyMoved, region.valid, config.fineWindowDivisions,
                                           config.fineWindowSpan, config.minWindowTexture, config);

    result.minCoarseSsim = coarse.minSsim;
    result.coarseWindows = coarse.windows;
    result.lowCoarseWindows = coarse.lowWindows;
    result.skippedCoarseWindows = coarse.skippedWindows;
    result.minFineSsim = fine.minSsim;
    result.fineWindows = fine.windows;
    result.lowFineWindows = fine.lowWindows;
    result.changedArea = fine.largestLowArea;
    evaluateCoarseScale(region.moved, reference, region.valid, config, result);
    return result;
}

}  // namespace pickpick::similarity
