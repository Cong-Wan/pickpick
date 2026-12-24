// version: 1.1
// author: wilbur
// decription: 照片对比较：双向特征匹配、RANSAC 几何验证与对齐后的结构统计

#include "pairEvaluator.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <limits>
#include <numbers>
#include <set>
#include <tuple>
#include <utility>
#include <vector>

#include <opencv2/calib3d.hpp>
#include <opencv2/core.hpp>
#include <opencv2/features2d.hpp>
#include <opencv2/imgproc.hpp>

#include "neighborRuntime.h"
#include "similarityCore/stableHash.h"
#include "structureOps.h"

namespace pickpick::similarity {
namespace {

// evaluateLocal 进行到的步骤；异常时据此把已开始的步骤标为 failed
enum class localStage { none, matching, geometry, alignment };

struct localResult {
    geometryEvidence geometry;
    structureEvidence structure;
    pairSteps steps;
    localStage stage = localStage::none;
};

struct keypointMatch {
    int first = 0;
    int second = 0;
    double distance = 0;
};

// 匹配对应的细节视图坐标
struct matchedPoints {
    std::vector<cv::Point2f> source;
    std::vector<cv::Point2f> target;
};

struct motionModel {
    cv::Matx23d transform;
    cv::Matx23d inverse;
};

std::vector<cv::Point2f> detailPoints(const localFeatures& local, const viewMapping& detailMap) {
    std::vector<cv::Point2f> points;
    points.reserve(local.keypoints.size());
    for (const cv::KeyPoint& keypoint : local.keypoints) {
        const cv::Point2d view = detailMap.toView(keypoint.pt);
        points.emplace_back(static_cast<float>(view.x), static_cast<float>(view.y));
    }
    return points;
}

// 细节视图尺寸
cv::Size detailViewSize(const photoFeatures& features) {
    return features.detailSize;
}

// 每个查询行的最近邻下标与距离；不满足距离比时为 -1
void nearestNeighbors(const cv::Mat& query, const cv::Mat& train, const cv::BFMatcher& matcher, double ratioThreshold,
                      std::vector<int>& target, std::vector<double>& distance) {
    std::vector<std::vector<cv::DMatch>> neighbors;
    matcher.knnMatch(query, train, neighbors, 2);
    target.assign(static_cast<std::size_t>(query.rows), -1);
    distance.assign(static_cast<std::size_t>(query.rows), 0.0);
    const std::size_t rows = std::min(static_cast<std::size_t>(query.rows), neighbors.size());
    for (std::size_t row = 0; row < rows; ++row) {
        const std::vector<cv::DMatch>& near = neighbors[row];
        if (near.size() < 2 || !(near[1].distance > 1e-6) || !(near[0].distance < ratioThreshold * near[1].distance)) {
            continue;
        }
        target[row] = near[0].trainIdx;
        distance[row] = near[0].distance;
    }
}

constexpr int kDescriptorColumns = 128;

struct gpuSearchGeometry {
    descriptorView firstView;
    descriptorView secondView;
    double maxNormFirst = 0.0;
    double maxNormSecond = 0.0;
    double gpuError = 0.0;
    double cpuSquaredError = 0.0;
};

// 校验只读描述子并计算每张图最大行范数平方；任一分量非有限或超出界适用范围时回退 CPU
bool inspectDescriptorMatrix(const cv::Mat& matrix, descriptorView& view, double& maxNormSquared) {
    if (matrix.empty() || matrix.type() != CV_32F || matrix.cols != kDescriptorColumns || matrix.rows < 1 || matrix.data == nullptr) {
        return false;
    }
    if (matrix.step <= 0 || static_cast<std::size_t>(matrix.step) % sizeof(float) != 0) {
        return false;
    }
    const std::size_t rowStride = static_cast<std::size_t>(matrix.step) / sizeof(float);
    if (rowStride < static_cast<std::size_t>(matrix.cols)) {
        return false;
    }
    double maximum = 0.0;
    for (int row = 0; row < matrix.rows; ++row) {
        const float* values = matrix.ptr<float>(row);
        double sum = 0.0;
        for (int column = 0; column < matrix.cols; ++column) {
            const float value = values[column];
            if (!std::isfinite(value)) {
                return false;
            }
            const double extended = static_cast<double>(value);
            sum += extended * extended;
        }
        if (!std::isfinite(sum)) {
            return false;
        }
        maximum = std::max(maximum, sum);
    }
    if (!std::isfinite(maximum) || maximum > 1e8) {
        return false;
    }
    view.data = matrix.ptr<float>(0);
    view.rows = matrix.rows;
    view.columns = matrix.cols;
    view.rowStride = rowStride;
    maxNormSquared = maximum;
    return true;
}

// 平方距离误差界同时覆盖 GPU float 归约与 OpenCV float L2 复算；界基于两图行范数上界，不依赖固定候选数
bool prepareGpuSearchGeometry(const cv::Mat& first, const cv::Mat& second, gpuSearchGeometry& geometry) {
    double firstNorm = 0.0;
    double secondNorm = 0.0;
    if (!inspectDescriptorMatrix(first, geometry.firstView, firstNorm) ||
        !inspectDescriptorMatrix(second, geometry.secondView, secondNorm)) {
        return false;
    }
    const double normSum = std::sqrt(firstNorm) + std::sqrt(secondNorm);
    double dMax = normSum * normSum;
    dMax = dMax * (1.0 + 1e-9) + 1e-9;
    if (!std::isfinite(dMax) || dMax <= 0.0) {
        return false;
    }
    const double u = std::ldexp(1.0, -24);
    // GPU（msl mathMode=safe）每行用 8 个 float 累加器各顺序加 16 次，再做 3 层树归并：
    // 差分/平方舍入≤3uD，16 次累加与 7 次树归并≤24uD，最坏 27uD；取 32u/(1-32u)*Dmax 作保守上界。
    const double gpuGamma = 32.0 * u / (1.0 - 32.0 * u);
    // OpenCV L2 平方距离沿用 float 路径：差分/平方≤3uD，128 项最坏 127 次加法≤127uD，
    // 取 132u/(1-132u)*Dmax 覆盖任一归约次序与舍入；sqrt 相对舍入在比较条件中另计。
    const double cpuGamma = 132.0 * u / (1.0 - 132.0 * u);
    geometry.maxNormFirst = firstNorm;
    geometry.maxNormSecond = secondNorm;
    geometry.gpuError = gpuGamma * dMax + 1e-9;
    geometry.cpuSquaredError = cpuGamma * dMax + 1e-9;
    return std::isfinite(geometry.gpuError) && std::isfinite(geometry.cpuSquaredError);
}

bool validDirectionResult(const neighborDirectionResult& direction, int expectedRows, int expectedTrainRows) {
    const int slots = std::min(neighborDirectionResult::kMaxCandidates, expectedTrainRows);
    if (slots <= 0 || direction.rows != expectedRows || direction.trainRows != expectedTrainRows ||
        direction.candidateCount != slots) {
        return false;
    }
    if (direction.candidates.size() != static_cast<std::size_t>(expectedRows) * neighborDirectionResult::kMaxCandidates) {
        return false;
    }
    return direction.boundaryDistanceSquared.size() == static_cast<std::size_t>(expectedRows);
}

bool cpuTopTwo(const float* distances, const int* indices, int count, float& bestDistance, int& bestIndex,
               float& secondDistance, int& secondIndex) {
    bool hasBest = false;
    bool hasSecond = false;
    for (int slot = 0; slot < count; ++slot) {
        const float distance = distances[slot];
        const int index = indices[slot];
        if (!std::isfinite(distance) || distance < 0.0f || index < 0) {
            return false;
        }
        if (!hasBest || distance < bestDistance || (distance == bestDistance && index < bestIndex)) {
            if (hasBest) {
                secondDistance = bestDistance;
                secondIndex = bestIndex;
                hasSecond = true;
            }
            bestDistance = distance;
            bestIndex = index;
            hasBest = true;
        } else if (!hasSecond || distance < secondDistance || (distance == secondDistance && index < secondIndex)) {
            secondDistance = distance;
            secondIndex = index;
            hasSecond = true;
        }
    }
    return hasBest && hasSecond;
}

struct directionVerification {
    int verifiedRows = 0;
    int fallbackRows = 0;
};

// CPU 复核 GPU 候选：候选用同一 OpenCV batchDistance 路径按原下标复算，保留前两名。
// 仅当第 9 名平方距离下界严格大于 CPU 次近邻平方距离保守上界时采纳；否则按原 CPU 全量路径重算该行。
directionVerification verifyDirection(const cv::Mat& query, const cv::Mat& train, const cv::BFMatcher& matcher,
                                      double ratioThreshold, const neighborDirectionResult& gpu,
                                      const gpuSearchGeometry& geometry, matcherRunState* runtime,
                                      std::vector<int>& target, std::vector<double>& distance) {
    directionVerification counts;
    const int queryRows = query.rows;
    const int trainRows = train.rows;
    target.assign(static_cast<std::size_t>(queryRows), -1);
    distance.assign(static_cast<std::size_t>(queryRows), 0.0);
    constexpr int kSlots = neighborDirectionResult::kMaxCandidates;
    const int slots = std::min(kSlots, trainRows);
    const bool allCovered = trainRows <= kSlots;
    cv::Mat candidateRows(slots, kDescriptorColumns, CV_32F);
    cv::Mat candidateDistances;
    const double u = std::ldexp(1.0, -24);
    const double sqrtDenominator = (1.0 - u) * (1.0 - u);
    const neighborCandidate* candidateData = gpu.candidates.data();
    const float* boundaryData = gpu.boundaryDistanceSquared.data();

    for (int row = 0; row < queryRows; ++row) {
        if (runtime != nullptr) {
            runtime->checkCancelled();
        }
        bool valid = true;
        bool accepted = false;
        int bestIndex = -1;
        int secondIndex = -1;
        float bestDistance = 0.0f;
        float secondDistance = 0.0f;
        int rowIndices[kSlots];
        for (int slot = 0; slot < kSlots; ++slot) {
            rowIndices[slot] = -1;
        }

        if (allCovered) {
            bool seen[kSlots] = {};
            for (int slot = 0; slot < slots && valid; ++slot) {
                const neighborCandidate& candidate = candidateData[static_cast<std::size_t>(row) * kSlots + slot];
                if (candidate.index < 0 || candidate.index >= trainRows || seen[candidate.index]) {
                    valid = false;
                    break;
                }
                if (!std::isfinite(candidate.distanceSquared) || candidate.distanceSquared < 0.0f) {
                    valid = false;
                    break;
                }
                seen[candidate.index] = true;
            }
            for (int index = 0; index < trainRows && valid; ++index) {
                if (!seen[index]) {
                    valid = false;
                }
            }
            if (valid) {
                for (int slot = 0; slot < trainRows; ++slot) {
                    rowIndices[slot] = slot;
                    std::memcpy(candidateRows.ptr<float>(slot), train.ptr<float>(slot), kDescriptorColumns * sizeof(float));
                }
                cv::batchDistance(query.row(row), candidateRows.rowRange(0, trainRows), candidateDistances, CV_32F,
                                  cv::noArray(), cv::NORM_L2, 0, cv::noArray());
                if (candidateDistances.rows == 1 && candidateDistances.cols >= trainRows &&
                    cpuTopTwo(candidateDistances.ptr<float>(0), rowIndices, trainRows, bestDistance, bestIndex,
                              secondDistance, secondIndex)) {
                    accepted = true;
                }
            }
        } else {
            float previousDistance = -1.0f;
            int previousIndex = -1;
            for (int slot = 0; slot < slots && valid; ++slot) {
                const neighborCandidate& candidate = candidateData[static_cast<std::size_t>(row) * kSlots + slot];
                if (candidate.index < 0 || candidate.index >= trainRows) {
                    valid = false;
                    break;
                }
                if (!std::isfinite(candidate.distanceSquared) || candidate.distanceSquared < 0.0f) {
                    valid = false;
                    break;
                }
                for (int previous = 0; previous < slot; ++previous) {
                    if (candidateData[static_cast<std::size_t>(row) * kSlots + previous].index == candidate.index) {
                        valid = false;
                        break;
                    }
                }
                if (!valid) {
                    break;
                }
                if (slot > 0 && (candidate.distanceSquared < previousDistance ||
                                 (candidate.distanceSquared == previousDistance && candidate.index <= previousIndex))) {
                    valid = false;
                    break;
                }
                previousDistance = candidate.distanceSquared;
                previousIndex = candidate.index;
                rowIndices[slot] = candidate.index;
                std::memcpy(candidateRows.ptr<float>(slot), train.ptr<float>(candidate.index), kDescriptorColumns * sizeof(float));
            }
            if (valid) {
                const float boundaryDistance = boundaryData[row];
                if (!std::isfinite(boundaryDistance) || boundaryDistance < 0.0f || boundaryDistance < previousDistance) {
                    valid = false;
                }
            }
            if (valid) {
                cv::batchDistance(query.row(row), candidateRows.rowRange(0, slots), candidateDistances, CV_32F,
                                  cv::noArray(), cv::NORM_L2, 0, cv::noArray());
                if (candidateDistances.rows == 1 && candidateDistances.cols >= slots &&
                    cpuTopTwo(candidateDistances.ptr<float>(0), rowIndices, slots, bestDistance, bestIndex,
                              secondDistance, secondIndex)) {
                    const double second = static_cast<double>(secondDistance);
                    // 未入选项真实平方距离≥g9-eGpu；若其 OpenCV 平方距离上界仍严格大于 CPU 次近邻，
                    // 则 d(未入选)>d2（含两端舍入与 sqrt 相对误差），可安全采纳前两名。
                    const double lower = static_cast<double>(boundaryData[row]) - geometry.gpuError;
                    const double upper = (second * second) / sqrtDenominator + geometry.cpuSquaredError + 1e-9;
                    if (lower > upper) {
                        accepted = true;
                    }
                }
            }
        }

        if (accepted) {
            if (secondDistance > 1e-6 &&
                static_cast<double>(bestDistance) < ratioThreshold * static_cast<double>(secondDistance)) {
                target[row] = bestIndex;
                distance[row] = static_cast<double>(bestDistance);
            } else {
                target[row] = -1;
                distance[row] = 0.0;
            }
            counts.verifiedRows += 1;
        } else {
            // 误差界未建立、数值异常或边界并列：按原 CPU 全量路径重算该行
            std::vector<std::vector<cv::DMatch>> neighbors;
            matcher.knnMatch(query.row(row), train, neighbors, 2);
            target[row] = -1;
            distance[row] = 0.0;
            if (!neighbors.empty() && neighbors[0].size() >= 2) {
                const std::vector<cv::DMatch>& near = neighbors[0];
                if (near[1].distance > 1e-6 &&
                    static_cast<double>(near[0].distance) < ratioThreshold * static_cast<double>(near[1].distance)) {
                    target[row] = near[0].trainIdx;
                    distance[row] = near[0].distance;
                }
            }
            counts.fallbackRows += 1;
        }
    }
    return counts;
}

std::pair<int, int> cellOf(const cv::Point2f& point, double cellSize) {
    return {static_cast<int>(std::floor(point.x / cellSize)), static_cast<int>(std::floor(point.y / cellSize))};
}

std::vector<keypointMatch> matchKeypoints(const localFeatures& firstLocal, const localFeatures& secondLocal,
                                          const std::vector<cv::Point2f>& firstPoints,
                                          const std::vector<cv::Point2f>& secondPoints, const matchConfig& config,
                                          matcherRunState* runtime) {
    std::vector<keypointMatch> matches;
    if (firstLocal.descriptors.rows < 2 || secondLocal.descriptors.rows < 2) {
        return matches;
    }

    const cv::Mat& firstDescriptors = firstLocal.descriptors;
    const cv::Mat& secondDescriptors = secondLocal.descriptors;
    const cv::BFMatcher matcher(cv::NORM_L2, false);
    std::vector<int> forwardTarget;
    std::vector<int> backwardTarget;
    std::vector<double> forwardDistance;
    std::vector<double> backwardDistance;
    const auto runCpuPair = [&]() {
        nearestNeighbors(firstDescriptors, secondDescriptors, matcher, config.ratioThreshold, forwardTarget, forwardDistance);
        nearestNeighbors(secondDescriptors, firstDescriptors, matcher, config.ratioThreshold, backwardTarget, backwardDistance);
    };
    const auto fallbackPairToCpu = [&]() {
        if (runtime != nullptr) {
            const std::uint64_t rows =
                static_cast<std::uint64_t>(firstDescriptors.rows) + static_cast<std::uint64_t>(secondDescriptors.rows);
            runtime->recordFallbackPair();
            runtime->recordRows(rows);
            runtime->recordFallbackRows(rows);
        }
        runCpuPair();
    };

    if (runtime == nullptr || runtime->matcher() == nullptr || runtime->disabled()) {
        fallbackPairToCpu();
    } else {
        runtime->checkCancelled();
        gpuSearchGeometry geometry;
        if (!prepareGpuSearchGeometry(firstDescriptors, secondDescriptors, geometry)) {
            fallbackPairToCpu();
        } else {
            neighborPairResult pairResult;
            const bool ok = runtime->matcher()->searchPair(geometry.firstView, geometry.secondView, runtime->cancel(), pairResult);
            runtime->recordCommands(pairResult.commandBuffers, pairResult.dispatches);
            if (pairResult.cancelled || (runtime->cancel() != nullptr && runtime->cancel()->cancelled())) {
                throw analysisCancelled("分析已取消");
            }
            if (!ok || !pairResult.succeeded) {
                runtime->disable(pairResult.error.empty() ? "Metal 近邻搜索失败" : pairResult.error);
                fallbackPairToCpu();
            } else if (!validDirectionResult(pairResult.forward, firstDescriptors.rows, secondDescriptors.rows) ||
                       !validDirectionResult(pairResult.backward, secondDescriptors.rows, firstDescriptors.rows)) {
                runtime->disable("Metal 近邻结果元数据无效");
                fallbackPairToCpu();
            } else {
                runtime->recordGpuPair();
                const std::uint64_t totalRows =
                    static_cast<std::uint64_t>(firstDescriptors.rows) + static_cast<std::uint64_t>(secondDescriptors.rows);
                runtime->recordRows(totalRows);
                runtime->recordGpuRows(totalRows);
                const directionVerification forward =
                    verifyDirection(firstDescriptors, secondDescriptors, matcher, config.ratioThreshold, pairResult.forward, geometry,
                                    runtime, forwardTarget, forwardDistance);
                const directionVerification backward =
                    verifyDirection(secondDescriptors, firstDescriptors, matcher, config.ratioThreshold, pairResult.backward, geometry,
                                    runtime, backwardTarget, backwardDistance);
                runtime->recordVerifiedRows(static_cast<std::uint64_t>(forward.verifiedRows) +
                                            static_cast<std::uint64_t>(backward.verifiedRows));
                runtime->recordFallbackRows(static_cast<std::uint64_t>(forward.fallbackRows) +
                                            static_cast<std::uint64_t>(backward.fallbackRows));
            }
        }
    }

    std::vector<keypointMatch> candidates;
    for (std::size_t index = 0; index < forwardTarget.size(); ++index) {
        const int target = forwardTarget[index];
        if (target < 0 || backwardTarget[static_cast<std::size_t>(target)] != static_cast<int>(index)) {
            continue;
        }
        candidates.push_back({static_cast<int>(index), target, forwardDistance[index]});
    }
    std::sort(candidates.begin(), candidates.end(), [](const keypointMatch& left, const keypointMatch& right) {
        return std::tie(left.distance, left.first, left.second) < std::tie(right.distance, right.first, right.second);
    });

    std::set<std::pair<int, int>> usedFirstCells;
    std::set<std::pair<int, int>> usedSecondCells;
    for (const keypointMatch& candidate : candidates) {
        const std::pair<int, int> firstCell = cellOf(firstPoints[static_cast<std::size_t>(candidate.first)], config.dedupeCellSize);
        const std::pair<int, int> secondCell =
            cellOf(secondPoints[static_cast<std::size_t>(candidate.second)], config.dedupeCellSize);
        if (usedFirstCells.count(firstCell) != 0 || usedSecondCells.count(secondCell) != 0) {
            continue;
        }
        usedFirstCells.insert(firstCell);
        usedSecondCells.insert(secondCell);
        matches.push_back(candidate);
    }
    return matches;
}

cv::Matx23d readAffine(const cv::Mat& matrix) {
    cv::Matx23d affine;
    for (int row = 0; row < 2; ++row) {
        for (int column = 0; column < 3; ++column) {
            affine(row, column) = matrix.at<double>(row, column);
        }
    }
    return affine;
}

bool isUsableTransform(const cv::Mat& transform) {
    if (transform.empty() || transform.rows < 2 || transform.cols < 3 || transform.depth() != CV_64F) {
        return false;
    }
    for (int row = 0; row < 2; ++row) {
        for (int column = 0; column < 3; ++column) {
            if (!std::isfinite(transform.at<double>(row, column))) {
                return false;
            }
        }
    }
    return true;
}

double distanceAfter(const cv::Matx23d& transform, const cv::Point2f& from, const cv::Point2f& to) {
    const double x = transform(0, 0) * from.x + transform(0, 1) * from.y + transform(0, 2);
    const double y = transform(1, 0) * from.x + transform(1, 1) * from.y + transform(1, 2);
    return std::hypot(x - to.x, y - to.y);
}

int coveredCells(const std::vector<cv::Point2f>& points, const cv::Size& size) {
    std::array<bool, 16> covered{};
    for (const cv::Point2f& point : points) {
        const int column = std::clamp(static_cast<int>(4 * point.x / size.width), 0, 3);
        const int row = std::clamp(static_cast<int>(4 * point.y / size.height), 0, 3);
        covered[static_cast<std::size_t>(row * 4 + column)] = true;
    }
    return static_cast<int>(std::count(covered.begin(), covered.end(), true));
}

double hullArea(const std::vector<cv::Point2f>& points, const cv::Size& size) {
    if (points.size() < 3) {
        return 0;
    }
    std::vector<cv::Point2f> hull;
    cv::convexHull(points, hull);
    return cv::contourArea(hull) / (static_cast<double>(size.width) * size.height);
}

double median(std::vector<double> values) {
    std::sort(values.begin(), values.end());
    const std::size_t middle = values.size() / 2;
    if (values.size() % 2 == 1) {
        return values[middle];
    }
    return 0.5 * (values[middle - 1] + values[middle]);
}

// RANSAC 估计与内点统计；模型不可用时写入 noModel 与失败原因
void estimateGeometry(const photoFeatures& first, const photoFeatures& second, const matchedPoints& points,
                      const matchConfig& config, geometryEvidence& geometry, motionModel& model) {
    const auto reject = [&geometry]() {
        geometry.status = geometryStatus::noModel;
        geometry.failure = geometryFailure::modelNotFound;
    };

    // OpenCV 4.14 的 RANSAC 使用内部固定种子；此处按照片对 ID 固定全局随机数，保证改用全局随机数的版本同样可重复
    cv::theRNG() = cv::RNG(fnv1a64(second.photoId, fnv1a64(first.photoId)));
    cv::Mat inlierMask;
    const cv::Mat transform = cv::estimateAffinePartial2D(points.source, points.target, inlierMask, cv::RANSAC,
                                                           config.ransacThreshold, config.ransacMaxIterations,
                                                           config.ransacConfidence, config.ransacRefineIterations);
    if (!isUsableTransform(transform)) {
        reject();
        return;
    }
    model.transform = readAffine(transform);
    for (std::size_t index = 0; index < 6; ++index) {
        geometry.transform[index] = model.transform(static_cast<int>(index / 3), static_cast<int>(index % 3));
    }
    const double determinant = model.transform(0, 0) * model.transform(1, 1) - model.transform(0, 1) * model.transform(1, 0);
    if (!(determinant > 1e-8)) {
        reject();
        return;
    }
    cv::Mat inverted;
    cv::invertAffineTransform(transform, inverted);
    model.inverse = readAffine(inverted);

    std::vector<cv::Point2f> inlierSource;
    std::vector<cv::Point2f> inlierTarget;
    std::vector<double> inlierErrors;
    for (std::size_t index = 0; index < points.source.size(); ++index) {
        const cv::Point2f& source = points.source[index];
        const cv::Point2f& target = points.target[index];
        const double error =
            std::max(distanceAfter(model.transform, source, target), distanceAfter(model.inverse, target, source));
        if (error <= config.ransacThreshold) {
            inlierSource.push_back(source);
            inlierTarget.push_back(target);
            inlierErrors.push_back(error);
        }
    }
    geometry.inliers = static_cast<int>(inlierErrors.size());
    if (geometry.inliers == 0) {
        reject();
        return;
    }

    const cv::Size firstSize = detailViewSize(first);
    const cv::Size secondSize = detailViewSize(second);
    geometry.inlierRatio = static_cast<double>(geometry.inliers) / static_cast<double>(points.source.size());
    geometry.gridCells = std::min(coveredCells(inlierSource, firstSize), coveredCells(inlierTarget, secondSize));
    geometry.hullArea = std::min(hullArea(inlierSource, firstSize), hullArea(inlierTarget, secondSize));
    geometry.medianError = median(inlierErrors);
    geometry.scale = std::hypot(model.transform(0, 0), model.transform(1, 0));
    geometry.angleDegrees =
        std::abs(std::atan2(model.transform(1, 0), model.transform(0, 0))) * 180.0 / std::numbers::pi;
    geometry.status = geometryStatus::modelFound;
}

cv::Matx33d homogeneous(const cv::Matx23d& affine) {
    return {affine(0, 0), affine(0, 1), affine(0, 2), affine(1, 0), affine(1, 1), affine(1, 2), 0.0, 0.0, 1.0};
}

cv::Matx23d affine(const cv::Matx33d& matrix) {
    return {matrix(0, 0), matrix(0, 1), matrix(0, 2), matrix(1, 0), matrix(1, 1), matrix(1, 2)};
}

cv::Matx23d toOriginalMatrix(const viewMapping& map) {
    return {map.scaleX, 0.0, map.offsetX, 0.0, map.scaleY, map.offsetY};
}

cv::Matx23d toViewMatrix(const viewMapping& map) {
    return {1.0 / map.scaleX, 0.0, -map.offsetX / map.scaleX, 0.0, 1.0 / map.scaleY, -map.offsetY / map.scaleY};
}

// 把 source 的配准视图坐标变换到 reference 的配准视图坐标；transform 把源细节坐标映射到参考细节坐标
cv::Matx23d registerMatrix(const photoFeatures& source, const photoFeatures& reference, const cv::Matx23d& transform) {
    const cv::Matx33d sourceToDetail =
        homogeneous(toViewMatrix(source.detailMap)) * homogeneous(toOriginalMatrix(source.registerMap));
    const cv::Matx33d referenceToRegister =
        homogeneous(toViewMatrix(reference.registerMap)) * homogeneous(toOriginalMatrix(reference.detailMap));
    return affine(referenceToRegister * homogeneous(transform) * sourceToDetail);
}

// 合并两个方向的结构统计；覆盖率不足时只写 geometry.overlap 与失败原因
void combineAligned(const alignedStructure& forward, const alignedStructure& backward, const analysisConfig& config,
                    geometryEvidence& geometry, structureEvidence& structure) {
    geometry.overlap = std::min(forward.overlap, backward.overlap);
    if (geometry.overlap < config.structure.minOverlapForStatistics) {
        geometry.failure = geometryFailure::lowOverlap;
        return;
    }

    structure.available = true;
    structure.overlap = geometry.overlap;
    structure.meanSsim = std::min(forward.meanSsim, backward.meanSsim);
    structure.minCoarseSsim = std::min(forward.minCoarseSsim, backward.minCoarseSsim);
    structure.coarseWindows = std::min(forward.coarseWindows, backward.coarseWindows);
    structure.minFineSsim = std::min(forward.minFineSsim, backward.minFineSsim);
    structure.fineWindows = std::min(forward.fineWindows, backward.fineWindows);
    structure.skippedCoarseWindows = std::min(forward.skippedCoarseWindows, backward.skippedCoarseWindows);
    structure.lowCoarseWindows = std::max(forward.lowCoarseWindows, backward.lowCoarseWindows);
    structure.lowFineWindows = std::max(forward.lowFineWindows, backward.lowFineWindows);
    structure.changedArea = std::min(forward.changedArea, backward.changedArea);
    structure.coarseChangedArea = std::min(forward.coarseChangedArea, backward.coarseChangedArea);
    structure.coarseMeanSsim = std::min(forward.coarseMeanSsim, backward.coarseMeanSsim);
    structure.coarseMinSsim = std::min(forward.coarseMinSsim, backward.coarseMinSsim);
    structure.coarseScaleWindows = std::min(forward.coarseScaleWindows, backward.coarseScaleWindows);
    const alignedStructure& lower = forward.meanSsim <= backward.meanSsim ? forward : backward;
    structure.luminanceGain = lower.luminanceGain;
    structure.luminanceOffset = lower.luminanceOffset;

    if (geometry.overlap < config.geometry.minOverlap) {
        geometry.failure = geometryFailure::lowOverlap;
    }
}

void evaluateLocal(const photoFeatures& first, const localFeatures& firstLocal, const photoFeatures& second,
                   const localFeatures& secondLocal, const analysisConfig& config, localResult& result,
                   matcherRunState* runtime) {
    result.stage = localStage::matching;
    const std::vector<cv::Point2f> firstPoints = detailPoints(firstLocal, first.detailMap);
    const std::vector<cv::Point2f> secondPoints = detailPoints(secondLocal, second.detailMap);
    const std::vector<keypointMatch> matches =
        matchKeypoints(firstLocal, secondLocal, firstPoints, secondPoints, config.match, runtime);
    result.geometry.matches = static_cast<int>(matches.size());
    result.steps.matching = stepState::done;
    if (result.geometry.matches < config.match.minMatchesForModel) {
        result.geometry.status = geometryStatus::noModel;
        result.geometry.failure = geometryFailure::tooFewMatches;
        return;
    }

    result.stage = localStage::geometry;
    matchedPoints points;
    points.source.reserve(matches.size());
    points.target.reserve(matches.size());
    for (const keypointMatch& match : matches) {
        points.source.push_back(firstPoints[static_cast<std::size_t>(match.first)]);
        points.target.push_back(secondPoints[static_cast<std::size_t>(match.second)]);
    }

    motionModel model;
    estimateGeometry(first, second, points, config.match, result.geometry, model);
    result.steps.geometry = stepState::done;
    geometryEvidence& geometry = result.geometry;
    if (geometry.status != geometryStatus::modelFound) {
        return;
    }
    if (geometry.inliers < config.geometry.minInliers) {
        geometry.failure = geometryFailure::fewInliers;
        return;
    }
    if (geometry.inliers < config.geometry.ratioCheckInliers && geometry.inlierRatio < config.geometry.minInlierRatio) {
        geometry.failure = geometryFailure::lowInlierRatio;
        return;
    }
    if (geometry.gridCells < config.geometry.minGridCells || geometry.hullArea < config.geometry.minHullArea) {
        geometry.failure = geometryFailure::concentratedInliers;
        return;
    }
    if (geometry.medianError > config.geometry.maxMedianError) {
        geometry.failure = geometryFailure::largeResidual;
        return;
    }
    if (geometry.scale < config.geometry.minScale || geometry.scale > config.geometry.maxScale) {
        geometry.failure = geometryFailure::scaleOutOfRange;
        return;
    }
    if (geometry.angleDegrees > config.geometry.maxRotationDegrees) {
        geometry.failure = geometryFailure::rotationOutOfRange;
        return;
    }

    result.stage = localStage::alignment;
    const alignedStructure forward = evaluateAligned(first.registerGray, second.registerGray,
                                                     registerMatrix(first, second, model.transform), config.structure);
    const alignedStructure backward = evaluateAligned(second.registerGray, first.registerGray,
                                                      registerMatrix(second, first, model.inverse), config.structure);
    combineAligned(forward, backward, config, geometry, result.structure);
    if (result.structure.available) {
        result.steps.alignment = stepState::done;
    }
    geometry.trusted = geometry.failure == geometryFailure::none;
}

void markFailedSteps(pairSteps& steps, localStage stage) {
    if (stage >= localStage::matching) {
        steps.matching = stepState::failed;
    }
    if (stage >= localStage::geometry) {
        steps.geometry = stepState::failed;
    }
    if (stage >= localStage::alignment) {
        steps.alignment = stepState::failed;
    }
}

}  // namespace

pairEvidence evaluatePair(const photoFeatures& first, const photoFeatures& second, const analysisConfig& config,
                          matcherRunState* runtime) {
    pairEvidence evidence;
    localResult result;
    localResult weakResult;
    const int keypointsFirst = static_cast<int>(first.local.count());
    const int keypointsSecond = static_cast<int>(second.local.count());
    try {
        evidence.layout = compareLayout(first.global, second.global, config.feature);
        evidence.geometry.keypointsFirst = keypointsFirst;
        evidence.geometry.keypointsSecond = keypointsSecond;

        evaluateLocal(first, first.local, second, second.local, config, result, runtime);
        const bool weakTexture = keypointsFirst < config.feature.weakTextureKeypoints ||
                                 keypointsSecond < config.feature.weakTextureKeypoints;
        if (!result.geometry.trusted && weakTexture) {
            const localFeatures& weakFirst = first.localWeak.empty() ? first.local : first.localWeak;
            const localFeatures& weakSecond = second.localWeak.empty() ? second.local : second.localWeak;
            evaluateLocal(first, weakFirst, second, weakSecond, config, weakResult, runtime);
            if (weakResult.geometry.trusted || weakResult.geometry.matches > result.geometry.matches) {
                result = weakResult;
                evidence.weakTextureUsed = true;
            }
        }

        result.geometry.keypointsFirst = keypointsFirst;
        result.geometry.keypointsSecond = keypointsSecond;
        evidence.geometry = result.geometry;
        evidence.structure = result.structure;
        evidence.steps = result.steps;
        evidence.available = true;
    } catch (const analysisCancelled&) {
        throw;
    } catch (const cv::Exception& error) {
        evidence.available = false;
        evidence.failureReason = error.what();
        markFailedSteps(evidence.steps, std::max(result.stage, weakResult.stage));
    } catch (const std::exception& error) {
        evidence.available = false;
        evidence.failureReason = error.what();
        markFailedSteps(evidence.steps, std::max(result.stage, weakResult.stage));
    }
    return evidence;
}

}  // namespace pickpick::similarity
