// version: 1.0
// author: wilbur
// decription: 由多尺度视图提取全局特征、局部特征与单图质量指标

#include "photoFeatures.h"

#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <numeric>
#include <vector>

#include "imageOps.h"

namespace pickpick::similarity {
namespace {

constexpr std::array<int, 3> layerGrids = {1, 2, 4};
constexpr int fineSide = 4;
constexpr int cellSide = 8;
constexpr int directionBins = 9;
constexpr int hogDims = 4 * directionBins;

// 位置 fraction × (n − 1) 处线性插值，与 numpy 分位数一致
double quantile(std::vector<float>& values, double fraction) {
    if (values.empty()) {
        return 0.0;
    }
    const double position = fraction * static_cast<double>(values.size() - 1);
    const std::size_t lower = static_cast<std::size_t>(std::floor(position));
    const std::size_t upper = std::min(lower + 1, values.size() - 1);
    const auto lowerIt = values.begin() + static_cast<std::ptrdiff_t>(lower);
    std::nth_element(values.begin(), lowerIt, values.end());
    const double low = *lowerIt;
    if (upper == lower) {
        return low;
    }
    const double high = *std::min_element(lowerIt + 1, values.end());
    return low + (position - static_cast<double>(lower)) * (high - low);
}

std::vector<float> colorLayer(const std::vector<double>& fine, int grid) {
    const int step = fineSide / grid;
    const std::size_t bins = labBins;
    const std::size_t regions = static_cast<std::size_t>(grid) * grid;
    std::vector<double> summed(regions * bins, 0.0);
    for (int fineY = 0; fineY < fineSide; ++fineY) {
        for (int fineX = 0; fineX < fineSide; ++fineX) {
            const std::size_t region = static_cast<std::size_t>(fineY / step) * grid + fineX / step;
            const double* source = fine.data() + (static_cast<std::size_t>(fineY) * fineSide + fineX) * bins;
            double* target = summed.data() + region * bins;
            for (std::size_t bin = 0; bin < bins; ++bin) {
                target[bin] += source[bin];
            }
        }
    }

    std::vector<float> layer(summed.size(), 0.0f);
    for (std::size_t region = 0; region < regions; ++region) {
        double total = 0.0;
        for (std::size_t bin = 0; bin < bins; ++bin) {
            total += summed[region * bins + bin];
        }
        if (total <= 0.0) {
            continue;
        }
        for (std::size_t bin = 0; bin < bins; ++bin) {
            layer[region * bins + bin] = static_cast<float>(std::sqrt(summed[region * bins + bin] / total));
        }
    }
    return layer;
}

std::vector<float> hogLayer(const gradientCells& cells, int grid) {
    const int step = fineSide / grid;
    const int pieces = grid * 2;
    const std::size_t bins = cells.bins;
    const std::size_t dims = hogDims;

    std::vector<double> pieceValues(static_cast<std::size_t>(pieces) * pieces * bins, 0.0);
    for (int cellY = 0; cellY < cells.side; ++cellY) {
        for (int cellX = 0; cellX < cells.side; ++cellX) {
            const std::size_t piece = static_cast<std::size_t>(cellY / step) * pieces + cellX / step;
            const double* source = cells.histogram.data() + (static_cast<std::size_t>(cellY) * cells.side + cellX) * bins;
            double* target = pieceValues.data() + piece * bins;
            for (std::size_t bin = 0; bin < bins; ++bin) {
                target[bin] += source[bin];
            }
        }
    }

    const auto normalize = [](std::array<double, hogDims>& block) {
        double sumSquares = 0.0;
        for (const double value : block) {
            sumSquares += value * value;
        }
        const double norm = std::max(std::sqrt(sumSquares), 1e-6);
        for (double& value : block) {
            value /= norm;
        }
    };

    std::vector<float> layer(static_cast<std::size_t>(grid) * grid * dims, 0.0f);
    for (int blockY = 0; blockY < grid; ++blockY) {
        for (int blockX = 0; blockX < grid; ++blockX) {
            std::array<double, hogDims> block{};
            for (int pieceRow = 0; pieceRow < 2; ++pieceRow) {
                for (int pieceCol = 0; pieceCol < 2; ++pieceCol) {
                    const std::size_t piece = static_cast<std::size_t>(blockY * 2 + pieceRow) * pieces + blockX * 2 + pieceCol;
                    const double* source = pieceValues.data() + piece * bins;
                    const std::size_t offset = static_cast<std::size_t>(pieceRow * 2 + pieceCol) * bins;
                    for (std::size_t bin = 0; bin < bins; ++bin) {
                        block[offset + bin] = source[bin];
                    }
                }
            }
            normalize(block);
            for (double& value : block) {
                value = std::min(value, 0.2);
            }
            normalize(block);

            const std::size_t region = static_cast<std::size_t>(blockY) * grid + blockX;
            for (std::size_t dim = 0; dim < dims; ++dim) {
                layer[region * dims + dim] = static_cast<float>(block[dim]);
            }
        }
    }
    return layer;
}

// 无效单元的直方图清零，返回有效标记
std::vector<char> applyActiveCells(gradientCells& cells, double activeCellRms) {
    const double threshold = activeCellRms * activeCellRms;
    const std::size_t cellCount = cells.energy.size();
    std::vector<char> active(cellCount, 0);
    for (std::size_t cell = 0; cell < cellCount; ++cell) {
        if (cells.pixels[cell] <= 0 || cells.energy[cell] / cells.pixels[cell] < threshold) {
            std::fill_n(cells.histogram.begin() + static_cast<std::ptrdiff_t>(cell * cells.bins), cells.bins, 0.0);
            continue;
        }
        active[cell] = 1;
    }
    return active;
}

photoQuality measureQuality(const cv::Mat& gray, const gradientCells& cells, const std::vector<char>& active) {
    photoQuality quality;
    quality.activeCells = static_cast<int>(std::count(active.begin(), active.end(), 1));

    std::vector<float> luminances;
    luminances.reserve(gray.total());
    std::size_t good = 0;
    for (int y = 0; y < gray.rows; ++y) {
        const float* row = gray.ptr<float>(y);
        for (int x = 0; x < gray.cols; ++x) {
            luminances.push_back(row[x]);
            if (row[x] > 8.0f / 255.0f && row[x] < 247.0f / 255.0f) {
                ++good;
            }
        }
    }
    if (!luminances.empty()) {
        quality.exposureGood = static_cast<double>(good) / static_cast<double>(luminances.size());
    }
    quality.medianLuma = quantile(luminances, 0.5);

    std::vector<float> magnitudes;
    magnitudes.reserve(cells.magnitude.total());
    for (int y = 0; y < cells.magnitude.rows; ++y) {
        const float* row = cells.magnitude.ptr<float>(y);
        magnitudes.insert(magnitudes.end(), row, row + cells.magnitude.cols);
    }
    quality.sharpness = quantile(magnitudes, 0.9);
    return quality;
}

localFeatures extractLocal(const cv::Mat& gray, const viewMapping& mapping, const featureConfig& config, double contrastThreshold) {
    localFeatures features;
    // nfeatures 传 0 以提取全部关键点，再按稳定顺序截断，保证重复运行结果一致
    const cv::Ptr<cv::SIFT> sift =
        cv::SIFT::create(0, config.siftOctaveLayers, contrastThreshold, config.siftEdgeThreshold, config.siftSigma);
    std::vector<cv::KeyPoint> keypoints;
    cv::Mat descriptors;
    sift->detectAndCompute(gray, cv::noArray(), keypoints, descriptors);
    if (keypoints.empty() || descriptors.empty()) {
        return features;
    }

    std::vector<int> order(keypoints.size());
    std::iota(order.begin(), order.end(), 0);
    std::stable_sort(order.begin(), order.end(), [&keypoints](int left, int right) {
        const cv::KeyPoint& a = keypoints[left];
        const cv::KeyPoint& b = keypoints[right];
        if (a.response != b.response) {
            return a.response > b.response;
        }
        if (a.pt.x != b.pt.x) {
            return a.pt.x < b.pt.x;
        }
        if (a.pt.y != b.pt.y) {
            return a.pt.y < b.pt.y;
        }
        if (a.size != b.size) {
            return a.size < b.size;
        }
        return a.angle < b.angle;
    });

    const std::size_t limit =
        config.maxKeypoints > 0 ? std::min(order.size(), static_cast<std::size_t>(config.maxKeypoints)) : 0;
    cv::Mat source = descriptors;
    if (descriptors.type() != CV_32F) {
        descriptors.convertTo(source, CV_32F);
    }

    const int dims = source.cols;
    cv::Mat roots(static_cast<int>(limit), dims, CV_32F);
    features.keypoints.reserve(limit);
    for (std::size_t position = 0; position < limit; ++position) {
        const int index = order[position];
        const float* row = source.ptr<float>(index);
        float* target = roots.ptr<float>(static_cast<int>(position));
        double sum = 0.0;
        for (int dim = 0; dim < dims; ++dim) {
            sum += row[dim];
        }
        if (sum > 0.0) {
            for (int dim = 0; dim < dims; ++dim) {
                target[dim] = static_cast<float>(std::sqrt(row[dim] / sum));
            }
        } else {
            std::fill_n(target, dims, 0.0f);
        }

        cv::KeyPoint keypoint = keypoints[index];
        const cv::Point2d original = mapping.toOriginal(keypoint.pt);
        keypoint.pt = cv::Point2f(static_cast<float>(original.x), static_cast<float>(original.y));
        features.keypoints.push_back(keypoint);
    }
    features.descriptors = roots;
    return features;
}

double dotProduct(const float* left, const float* right, std::size_t count) {
    double total = 0.0;
    for (std::size_t index = 0; index < count; ++index) {
        total += static_cast<double>(left[index]) * right[index];
    }
    return total;
}

bool anyPositive(const float* left, const float* right, std::size_t count) {
    for (std::size_t index = 0; index < count; ++index) {
        if (left[index] + right[index] > 0.0f) {
            return true;
        }
    }
    return false;
}

}  // namespace

std::size_t photoFeatures::memoryBytes() const {
    std::size_t bytes = 0;
    for (const localFeatures* part : {&local, &localWeak}) {
        bytes += part->descriptors.total() * part->descriptors.elemSize();
        bytes += part->keypoints.size() * sizeof(cv::KeyPoint);
    }
    bytes += registerGray.total() * registerGray.elemSize();
    for (const pyramidLayer& layer : global.layers) {
        bytes += (layer.color.size() + layer.hog.size()) * sizeof(float);
    }
    return bytes;
}

photoFeatures extractFeatures(const PhotoId& photoId, const analysisFrame& frame, const featureConfig& config) {
    photoFeatures features;
    features.photoId = photoId;
    features.detailMap = frame.detailMap;
    features.registerMap = frame.registerMap;
    features.sourceSize = frame.sourceSize;
    features.detailSize = frame.detailGray.size();
    features.registerGray = frame.registerGray;

    const cv::Mat gray = normalizedGray(frame.color);
    const std::vector<double> fine = computeLabHistogram(frame.color, fineSide);
    gradientCells cells = computeGradientCells(gray, cellSide, directionBins);
    const std::vector<char> active = applyActiveCells(cells, config.activeCellRms);

    for (std::size_t layer = 0; layer < features.global.layers.size(); ++layer) {
        pyramidLayer& target = features.global.layers[layer];
        target.grid = layerGrids[layer];
        target.colorBins = labBins;
        target.hogDims = hogDims;
        target.color = colorLayer(fine, target.grid);
        target.hog = hogLayer(cells, target.grid);
    }
    features.global.quality = measureQuality(gray, cells, active);

    features.local = extractLocal(frame.detailGray, frame.detailMap, config, config.siftContrastThreshold);
    if (features.local.count() < static_cast<std::size_t>(std::max(0, config.weakTextureKeypoints))) {
        features.localWeak = extractLocal(frame.detailGray, frame.detailMap, config, config.weakTextureContrastThreshold);
    }
    return features;
}

layoutEvidence compareLayout(const globalFeatures& first, const globalFeatures& second, const featureConfig& config) {
    const std::array<double, 3> weights = {config.layerWeightRoot, config.layerWeightHalf, config.layerWeightQuarter};
    double colorSimilarity = 0.0;
    double gradientSimilarity = 0.0;
    double gradientSupport = 0.0;

    for (std::size_t layer = 0; layer < weights.size(); ++layer) {
        const pyramidLayer& left = first.layers[layer];
        const pyramidLayer& right = second.layers[layer];
        if (left.colorBins <= 0 || left.hogDims <= 0) {
            continue;
        }

        const std::size_t colorBins = static_cast<std::size_t>(left.colorBins);
        const std::size_t regions = std::min(left.color.size(), right.color.size()) / colorBins;
        if (regions > 0) {
            double colorSum = 0.0;
            for (std::size_t region = 0; region < regions; ++region) {
                colorSum += dotProduct(&left.color[region * colorBins], &right.color[region * colorBins], colorBins);
            }
            colorSimilarity += weights[layer] * colorSum / static_cast<double>(regions);
        }

        const std::size_t dims = static_cast<std::size_t>(left.hogDims);
        const std::size_t blocks = std::min(left.hog.size(), right.hog.size()) / dims;
        double gradientSum = 0.0;
        std::size_t comparable = 0;
        for (std::size_t block = 0; block < blocks; ++block) {
            const float* leftBlock = &left.hog[block * dims];
            const float* rightBlock = &right.hog[block * dims];
            if (!anyPositive(leftBlock, rightBlock, dims)) {
                continue;
            }
            gradientSum += dotProduct(leftBlock, rightBlock, dims);
            ++comparable;
        }
        if (comparable > 0) {
            gradientSimilarity += weights[layer] * gradientSum / static_cast<double>(comparable);
            gradientSupport += weights[layer];
        }
    }

    layoutEvidence evidence;
    evidence.available = true;
    evidence.colorSimilarity = std::clamp(colorSimilarity, 0.0, 1.0);
    evidence.gradientSimilarity =
        gradientSupport > 0.0 ? std::clamp(gradientSimilarity / gradientSupport, 0.0, 1.0) : 0.0;
    evidence.firstQuality = first.quality;
    evidence.secondQuality = second.quality;
    return evidence;
}

}  // namespace pickpick::similarity
