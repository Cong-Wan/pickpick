// version: 1.0
// author: wilbur
// decription: RootSIFT VLAD 向量与感知哈希签名实现

#include "retrievalSignature.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <vector>

#include <opencv2/imgproc.hpp>

#include "retrievalCodebook.h"

namespace pickpick::similarity {
namespace {

constexpr std::size_t kClusters = kRetrievalCodebookClusters;
constexpr std::size_t kDims = kRetrievalDescriptorDims;
constexpr std::size_t kVladDims = kClusters * kDims;

const cv::Mat* selectDescriptors(const photoFeatures& features, bool& weakTextureUsed) {
    const std::size_t localCount = features.local.count();
    const std::size_t weakCount = features.localWeak.count();
    if (localCount < 64 && weakCount > localCount) {
        weakTextureUsed = true;
        return &features.localWeak.descriptors;
    }
    weakTextureUsed = false;
    return &features.local.descriptors;
}

std::array<double, 32 * 32> dctBasis() {
    std::array<double, 32 * 32> basis{};
    const double pi = std::acos(-1.0);
    for (int k = 0; k < 32; ++k) {
        const double scale = k == 0 ? std::sqrt(1.0 / 32.0) : std::sqrt(2.0 / 32.0);
        for (int i = 0; i < 32; ++i) {
            basis[static_cast<std::size_t>(k) * 32 + static_cast<std::size_t>(i)] =
                scale * std::cos(pi * (2.0 * i + 1.0) * k / 64.0);
        }
    }
    return basis;
}

std::pair<std::uint64_t, std::uint64_t> buildHashes(const cv::Mat& gray) {
    if (gray.empty()) {
        return {0, 0};
    }
    cv::Mat downColor;
    cv::Mat downGray;
    cv::resize(gray, downColor, cv::Size(32, 32), 0.0, 0.0, cv::INTER_AREA);
    cv::Mat pixels;
    downColor.convertTo(pixels, CV_64F);
    static const std::array<double, 32 * 32> basis = dctBasis();
    std::array<double, 32 * 32> rows{};
    std::array<double, 32 * 32> coeff{};
    for (int y = 0; y < 32; ++y) {
        for (int x = 0; x < 32; ++x) {
            double sum = 0.0;
            for (int col = 0; col < 32; ++col) {
                sum += pixels.at<double>(y, col) * basis[static_cast<std::size_t>(x) * 32 + static_cast<std::size_t>(col)];
            }
            rows[static_cast<std::size_t>(y) * 32 + static_cast<std::size_t>(x)] = sum;
        }
    }
    for (int k = 0; k < 32; ++k) {
        for (int x = 0; x < 32; ++x) {
            double sum = 0.0;
            for (int row = 0; row < 32; ++row) {
                sum += basis[static_cast<std::size_t>(k) * 32 + static_cast<std::size_t>(row)] *
                       rows[static_cast<std::size_t>(row) * 32 + static_cast<std::size_t>(x)];
            }
            coeff[static_cast<std::size_t>(k) * 32 + static_cast<std::size_t>(x)] = sum;
        }
    }
    std::array<double, 64> low{};
    for (int y = 0; y < 8; ++y) {
        for (int x = 0; x < 8; ++x) {
            low[static_cast<std::size_t>(y * 8 + x)] = coeff[static_cast<std::size_t>(y) * 32 + static_cast<std::size_t>(x)];
        }
    }
    std::array<double, 63> sorted{};
    std::copy(low.begin() + 1, low.end(), sorted.begin());
    std::sort(sorted.begin(), sorted.end());
    const double median = 0.5 * (sorted[30] + sorted[31]);
    std::uint64_t pHash = 0;
    for (std::size_t bit = 0; bit < low.size(); ++bit) {
        if (low[bit] > median) {
            pHash |= 1ull << bit;
        }
    }

    cv::resize(gray, downGray, cv::Size(9, 8), 0.0, 0.0, cv::INTER_AREA);
    cv::Mat diff;
    downGray.convertTo(diff, CV_32S);
    std::uint64_t dHash = 0;
    std::size_t bit = 0;
    for (int y = 0; y < 8; ++y) {
        for (int x = 0; x < 8; ++x) {
            if (diff.at<int>(y, x + 1) > diff.at<int>(y, x)) {
                dHash |= 1ull << bit;
            }
            ++bit;
        }
    }
    return {pHash, dHash};
}

}  // namespace

retrievalSignature buildRetrievalSignature(const photoFeatures& features) {
    retrievalSignature signature;
    signature.vlad.assign(kVladDims, 0.0f);
    bool weakSelected = false;
    const cv::Mat* descriptors = selectDescriptors(features, weakSelected);
    signature.weakTextureUsed = weakSelected;
    if (descriptors == nullptr || descriptors->empty() || descriptors->rows <= 0 || descriptors->cols != static_cast<int>(kDims)) {
        const auto [pHash, dHash] = buildHashes(features.registerGray);
        signature.pHash = pHash;
        signature.dHash = dHash;
        return signature;
    }
    cv::Mat converted;
    const cv::Mat* source = descriptors;
    if (descriptors->type() != CV_32F) {
        descriptors->convertTo(converted, CV_32F);
        source = &converted;
    }
    const int rows = source->rows;
    if (source->cols != static_cast<int>(kDims)) {
        return signature;
    }
    std::vector<double> residuals(kVladDims, 0.0);
    std::array<double, kClusters> centerNorm{};
    for (std::size_t cluster = 0; cluster < kClusters; ++cluster) {
        double sum = 0.0;
        const double* center = kRetrievalCodebook + cluster * kDims;
        for (std::size_t dim = 0; dim < kDims; ++dim) {
            sum += center[dim] * center[dim];
        }
        centerNorm[cluster] = sum;
    }
    for (int row = 0; row < rows; ++row) {
        const float* descriptor = source->ptr<float>(row);
        double descriptorNorm = 0.0;
        for (std::size_t dim = 0; dim < kDims; ++dim) {
            descriptorNorm += static_cast<double>(descriptor[dim]) * descriptor[dim];
        }
        std::size_t best = 0;
        double bestDistance = std::numeric_limits<double>::infinity();
        for (std::size_t cluster = 0; cluster < kClusters; ++cluster) {
            const double* center = kRetrievalCodebook + cluster * kDims;
            double dot = 0.0;
            for (std::size_t dim = 0; dim < kDims; ++dim) {
                dot += static_cast<double>(descriptor[dim]) * center[dim];
            }
            const double distance = descriptorNorm + centerNorm[cluster] - 2.0 * dot;
            if (distance < bestDistance) {
                bestDistance = distance;
                best = cluster;
            }
        }
        const double* center = kRetrievalCodebook + best * kDims;
        double* target = residuals.data() + best * kDims;
        for (std::size_t dim = 0; dim < kDims; ++dim) {
            target[dim] += static_cast<double>(descriptor[dim]) - center[dim];
        }
    }
    signature.hasDescriptors = true;
    double globalSquares = 0.0;
    for (std::size_t cluster = 0; cluster < kClusters; ++cluster) {
        double* block = residuals.data() + cluster * kDims;
        double norm = 0.0;
        for (std::size_t dim = 0; dim < kDims; ++dim) {
            norm += block[dim] * block[dim];
        }
        norm = std::sqrt(norm);
        norm = norm > 1e-9 ? 1.0 / norm : 0.0;
        for (std::size_t dim = 0; dim < kDims; ++dim) {
            const double value = block[dim] * norm;
            const double rooted = std::copysign(std::sqrt(std::fabs(value)), value);
            signature.vlad[cluster * kDims + dim] = static_cast<float>(rooted);
            globalSquares += rooted * rooted;
        }
    }
    const double globalNorm = globalSquares > 1e-9 ? 1.0 / std::sqrt(globalSquares) : 0.0;
    if (globalNorm > 0.0) {
        for (float& value : signature.vlad) {
            value = static_cast<float>(static_cast<double>(value) * globalNorm);
        }
    }
    const auto [pHash, dHash] = buildHashes(features.registerGray);
    signature.pHash = pHash;
    signature.dHash = dHash;
    return signature;
}

}  // namespace pickpick::similarity
