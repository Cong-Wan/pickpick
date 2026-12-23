// version: 1.0
// author: wilbur
// decription: 图像算子的实现：缩放、映射、灰度化、Lab 直方图与梯度方向直方图

#include "imageOps.h"

#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>

namespace pickpick::similarity {
namespace {

constexpr double pi = 3.14159265358979323846;

}  // namespace

cv::Size fitSize(const cv::Size& size, int longEdge) {
    const int target = std::max(1, longEdge);
    if (size.width <= 0 || size.height <= 0) {
        return {target, target};
    }
    if (size.width >= size.height) {
        const int height = static_cast<int>(std::lround(static_cast<double>(size.height) * target / size.width));
        return {target, std::max(1, height)};
    }
    const int width = static_cast<int>(std::lround(static_cast<double>(size.width) * target / size.height));
    return {std::max(1, width), target};
}

cv::Mat resizeToLongEdge(const cv::Mat& image, int longEdge) {
    const cv::Size target = fitSize(image.size(), longEdge);
    if (target == image.size()) {
        return image;
    }
    const bool shrinking = std::max(target.width, target.height) < std::max(image.cols, image.rows);
    cv::Mat resized;
    cv::resize(image, resized, target, 0.0, 0.0, shrinking ? cv::INTER_AREA : cv::INTER_LINEAR);
    return resized;
}

cv::Mat shrinkToLongEdge(const cv::Mat& image, int longEdge) {
    if (std::max(image.cols, image.rows) <= std::max(1, longEdge)) {
        return image;
    }
    return resizeToLongEdge(image, longEdge);
}

viewMapping makeViewMapping(const cv::Size& viewSize, const cv::Size& sourceSize) {
    viewMapping mapping;
    mapping.scaleX = static_cast<double>(sourceSize.width) / viewSize.width;
    mapping.scaleY = static_cast<double>(sourceSize.height) / viewSize.height;
    mapping.offsetX = 0.5 * mapping.scaleX - 0.5;
    mapping.offsetY = 0.5 * mapping.scaleY - 0.5;
    return mapping;
}

cv::Mat normalizedGray(const cv::Mat& image) {
    cv::Mat gray;
    if (image.channels() == 1) {
        gray = image;
    } else {
        cv::cvtColor(image, gray, cv::COLOR_RGB2GRAY);
    }
    cv::Mat normalized;
    gray.convertTo(normalized, CV_32F, 1.0 / 255.0);
    return normalized;
}

std::vector<double> computeLabHistogram(const cv::Mat& rgb, int regionSide) {
    cv::Mat normalized;
    rgb.convertTo(normalized, CV_32FC3, 1.0 / 255.0);
    cv::Mat lab;
    cv::cvtColor(normalized, lab, cv::COLOR_RGB2Lab);

    const int regions = regionSide * regionSide;
    std::vector<double> counts(static_cast<std::size_t>(regions) * labBins, 0.0);
    const int height = lab.rows;
    const int width = lab.cols;
    for (int y = 0; y < height; ++y) {
        const cv::Vec3f* row = lab.ptr<cv::Vec3f>(y);
        const int regionRow = (y * regionSide / height) * regionSide;
        for (int x = 0; x < width; ++x) {
            const int region = regionRow + x * regionSide / width;
            const double coordinates[3] = {
                std::clamp(row[x][0] / 25.0 - 0.5, 0.0, 3.0),
                std::clamp(row[x][1] / 24.0 + 2.0, 0.0, 4.0),
                std::clamp(row[x][2] / 24.0 + 2.0, 0.0, 4.0),
            };
            int base[3];
            double parts[3];
            for (int axis = 0; axis < 3; ++axis) {
                base[axis] = static_cast<int>(std::floor(coordinates[axis]));
                parts[axis] = coordinates[axis] - base[axis];
            }
            double* regionCounts = counts.data() + static_cast<std::size_t>(region) * labBins;
            for (int corner = 0; corner < 8; ++corner) {
                const bool upperL = (corner & 1) != 0;
                const bool upperA = (corner & 2) != 0;
                const bool upperB = (corner & 4) != 0;
                const double weight = (upperL ? parts[0] : 1.0 - parts[0]) * (upperA ? parts[1] : 1.0 - parts[1]) *
                                      (upperB ? parts[2] : 1.0 - parts[2]);
                const int index = 25 * std::min(base[0] + (upperL ? 1 : 0), 3) + 5 * std::min(base[1] + (upperA ? 1 : 0), 4) +
                                  std::min(base[2] + (upperB ? 1 : 0), 4);
                regionCounts[index] += weight;
            }
        }
    }
    return counts;
}

gradientCells computeGradientCells(const cv::Mat& gray, int side, int bins) {
    cv::Mat dx;
    cv::Mat dy;
    cv::Sobel(gray, dx, CV_32F, 1, 0, 3, 0.125, 0.0, cv::BORDER_REFLECT_101);
    cv::Sobel(gray, dy, CV_32F, 0, 1, 3, 0.125, 0.0, cv::BORDER_REFLECT_101);

    gradientCells cells;
    cells.side = side;
    cells.bins = bins;
    const std::size_t cellCount = static_cast<std::size_t>(side) * side;
    cells.histogram.assign(cellCount * bins, 0.0);
    cells.energy.assign(cellCount, 0.0);
    cells.pixels.assign(cellCount, 0);
    cells.magnitude.create(gray.size(), CV_32F);

    const int height = gray.rows;
    const int width = gray.cols;
    const double binScale = bins / pi;
    for (int y = 0; y < height; ++y) {
        const float* dxRow = dx.ptr<float>(y);
        const float* dyRow = dy.ptr<float>(y);
        float* magnitudeRow = cells.magnitude.ptr<float>(y);
        const int cellRow = (y * side / height) * side;
        for (int x = 0; x < width; ++x) {
            const double gradientX = dxRow[x];
            const double gradientY = dyRow[x];
            const double magnitude = std::hypot(gradientX, gradientY);
            magnitudeRow[x] = static_cast<float>(magnitude);

            const std::size_t cell = static_cast<std::size_t>(cellRow + x * side / width);
            double angle = std::fmod(std::atan2(gradientY, gradientX), pi);
            if (angle < 0.0) {
                angle += pi;
            }
            const double position = angle * binScale;
            const int left = static_cast<int>(std::floor(position));
            const double fraction = position - left;
            double* cellHistogram = cells.histogram.data() + cell * bins;
            cellHistogram[left % bins] += magnitude * (1.0 - fraction);
            cellHistogram[(left + 1) % bins] += magnitude * fraction;
            cells.energy[cell] += magnitude * magnitude;
            cells.pixels[cell] += 1;
        }
    }
    return cells;
}

}  // namespace pickpick::similarity
