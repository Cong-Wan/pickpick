// version: 1.2
// author: wilbur
// decription: 相似度桥接实现：请求深拷贝、资源接管、串行原生分析、独立限频回调、幂等取消、唯一终态与异常映射

#import "similarityBridge.h"

#import "platformImageSource.h"

#include <sys/stat.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include "metalNeighborMatcher.h"
#include "similarityCore/analysisConfig.h"
#include "similarityCore/dayResult.h"
#include "similarityCore/imageSource.h"
#include "similarityCore/pairRecord.h"
#include "similarityCore/photoAsset.h"
#include "similarityCore/similarityAnalyzer.h"
#include "similarityCore/version.h"

NSString *const similarityBridgeErrorDomain = @"Wilbur.pickpick.similarity";
NSString *const similarityBridgeInputChangesKey = @"inputChanges";
NSString *const similarityBridgePairFailuresKey = @"pairFailures";
NSString *const similarityBridgePeakEstimateKey = @"peakEstimateBytes";

namespace {
struct taskState;
}

#pragma mark - 内部初始化

@interface similarityBridgeProgress ()
- (instancetype)initWithRequestId:(NSUUID *)requestId
                        libraryId:(NSString *)libraryId
                 manifestRevision:(NSUUID *)manifestRevision
                            stage:(similarityBridgeStage)stage
                         sequence:(uint64_t)sequence
                        daysTotal:(uint64_t)daysTotal
                         daysDone:(uint64_t)daysDone
                      photosTotal:(uint64_t)photosTotal
                       photosDone:(uint64_t)photosDone
                       pairsTotal:(uint64_t)pairsTotal
                        pairsDone:(uint64_t)pairsDone
              comparedPairsTotal:(uint64_t)comparedPairsTotal
               comparedPairsDone:(uint64_t)comparedPairsDone
                    skippedPairs:(uint64_t)skippedPairs;
@end

@interface similarityBridgePhotoQuality ()
- (instancetype)initWithExposureGood:(double)exposureGood
                           medianLuma:(double)medianLuma
                           activeCells:(NSInteger)activeCells
                            sharpness:(double)sharpness;
@end

@interface similarityBridgePhotoSummary ()
- (instancetype)initWithPhotoId:(NSString *)photoId
                       analyzed:(BOOL)analyzed
                     usedSource:(nullable NSNumber *)usedSource
                    sourceWidth:(NSInteger)sourceWidth
                   sourceHeight:(NSInteger)sourceHeight
                     keypoints:(NSInteger)keypoints
                 weakKeypoints:(NSInteger)weakKeypoints
                        quality:(similarityBridgePhotoQuality *)quality;
@end

@interface similarityBridgePhotoFailure ()
- (instancetype)initWithPhotoId:(NSString *)photoId reason:(NSString *)reason;
@end

@interface similarityBridgeGroup ()
- (instancetype)initWithGroupId:(NSString *)groupId
                        members:(NSArray<NSString *> *)members
                   minPairScore:(double)minPairScore
                   minPairFirst:(NSString *)minPairFirst
                  minPairSecond:(NSString *)minPairSecond;
@end

@interface similarityBridgePairDiagnostic ()
- (instancetype)initWithFirst:(NSString *)first
                       second:(NSString *)second
                       reason:(similarityBridgePairReason)reason
                      details:(NSString *)details;
@end

@interface similarityBridgePairSummary ()
- (instancetype)initWithTotalPairs:(uint64_t)totalPairs
                     comparedPairs:(uint64_t)comparedPairs
                      skippedPairs:(uint64_t)skippedPairs
            sourceUnavailableCount:(uint64_t)sourceUnavailableCount
                computeFailedCount:(uint64_t)computeFailedCount
                       diagnostics:(NSArray<similarityBridgePairDiagnostic *> *)diagnostics;
@end

@interface similarityBridgeDay ()
- (instancetype)initWithDayKey:(NSString *)dayKey
                 normalMembers:(NSArray<NSString *> *)normalMembers
                 similarGroups:(NSArray<similarityBridgeGroup *> *)similarGroups
                      failures:(NSArray<similarityBridgePhotoFailure *> *)failures
               photoSummaries:(NSArray<similarityBridgePhotoSummary *> *)photoSummaries
             timeFallbackCount:(uint64_t)timeFallbackCount
                   pairSummary:(similarityBridgePairSummary *)pairSummary;
@end

@interface similarityBridgeResult ()
- (instancetype)initWithRequestId:(NSUUID *)requestId
                        libraryId:(NSString *)libraryId
                 manifestRevision:(NSUUID *)manifestRevision
                             days:(NSArray<similarityBridgeDay *> *)days
                  algorithmVersion:(NSString *)algorithmVersion
                featureFingerprint:(NSString *)featureFingerprint
               evidenceFingerprint:(NSString *)evidenceFingerprint
                 configFingerprint:(NSString *)configFingerprint;
@end

@interface similarityBridgeInputChange ()
- (instancetype)initWithRequestId:(NSUUID *)requestId
                        libraryId:(NSString *)libraryId
                 manifestRevision:(NSUUID *)manifestRevision
                     rootIdentity:(similarityBridgeRootIdentity *)rootIdentity
                            scope:(similarityBridgeInputChangeScope)scope
                          photoId:(nullable NSString *)photoId
                     relativeName:(nullable NSString *)relativeName
                   contentVersion:(uint64_t)contentVersion;
@end

@interface similarityBridgePairFailure ()
- (instancetype)initWithDayKey:(NSString *)dayKey pairSummary:(similarityBridgePairSummary *)pairSummary;
@end

@interface similarityBridgeTask ()
- (instancetype)initWithBridgeState:(std::shared_ptr<taskState>)state;
- (std::shared_ptr<taskState>)bridgeState;
@end

namespace {

using namespace pickpick::similarity;

using pickpick::bridge::failureSink;
using pickpick::bridge::fileInstant;
using pickpick::bridge::fileStamp;
using pickpick::bridge::makePlatformSource;
using pickpick::bridge::platformImageSource;
using pickpick::bridge::selectNeighborMatcherFromEnvironment;
using pickpick::bridge::sourceManifest;

constexpr int kFeatureThreads = 8;
constexpr int kPairThreads = 6;

constexpr std::chrono::nanoseconds kProgressInterval{50 * 1000 * 1000};

constexpr std::size_t kDiagnosticBytes = 256;

constexpr std::size_t kDiagnosticsPerReason = 8;

constexpr std::uint64_t kKeyPointBytes = 28;                 // 目标架构实测 sizeof(cv::KeyPoint)
constexpr std::uint64_t kPairFailureAllowance = 272;         // 失败原因文本与分配器头部的保守留量
constexpr std::uint64_t kPairThreadBytes = 12ull << 20;      // 单个照片对线程的匹配、几何与对齐临时区
constexpr std::uint64_t kFeatureThreadBytes = 32ull << 20;   // 单个特征线程的尺度空间与视图临时区
constexpr std::uint64_t kDecodeCopyBytes = 24ull << 20;      // 单次在途解码的核心像素副本与多尺度视图
constexpr std::uint64_t kConcurrentDecodes = 2;              // 应用方案 §4.4 的在途解码上限
constexpr std::uint64_t kDayResultBytesPerPhoto = 1024;      // 当日摘要、分组与失败记录的副本
constexpr std::uint64_t kResultDtoBytesPerPhoto = 2048;      // 桥接结果 DTO 的常驻量
constexpr std::uint64_t kIndexBytesPerPhoto = 96;            // 预期日分区与下标
constexpr std::uint64_t kMarkerBytesPerSource = 96;          // 输入变化标记与下标
constexpr std::uint64_t kHeadroomBytes = 64ull << 20;        // 分配器与解码器临时内存的固定余量

#pragma mark - 字符串与数值

std::string toStdString(NSString *_Nullable text) {
    if (text == nil) {
        return {};
    }
    const char *utf8 = text.UTF8String;
    return utf8 != nullptr ? std::string(utf8) : std::string();
}

NSString *toNSString(const std::string &text) {
    NSString *value = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    if (value != nil) {
        return value;
    }
    value = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSISOLatin1StringEncoding];
    return value != nil ? value : @"";
}

std::string truncateUtf8(const std::string &text, std::size_t maxBytes) {
    if (text.size() <= maxBytes) {
        return text;
    }
    std::size_t cut = maxBytes;
    while (cut > 0 && (static_cast<unsigned char>(text[cut]) & 0xC0) == 0x80) {
        --cut;
    }
    return text.substr(0, cut);
}

std::uint64_t stringAllocation(std::size_t bytes) {
    if (bytes <= 22) {
        return 0;
    }
    const std::uint64_t rounded = (static_cast<std::uint64_t>(bytes) + 15) / 16 * 16;
    return rounded + 16;
}

bool fitsInt(NSInteger value) {
    return value >= std::numeric_limits<int>::min() && value <= std::numeric_limits<int>::max();
}

bool checkedMultiply(std::uint64_t left, std::uint64_t right, std::uint64_t &product) {
    if (left != 0 && right > std::numeric_limits<std::uint64_t>::max() / left) {
        return false;
    }
    product = left * right;
    return true;
}

struct byteTotal {
    std::uint64_t value = 0;
    bool overflow = false;

    void add(std::uint64_t bytes) {
        if (overflow) {
            return;
        }
        if (value > std::numeric_limits<std::uint64_t>::max() - bytes) {
            overflow = true;
            return;
        }
        value += bytes;
    }

    void addProduct(std::uint64_t count, std::uint64_t unit) {
        if (overflow) {
            return;
        }
        std::uint64_t product = 0;
        if (!checkedMultiply(count, unit, product)) {
            overflow = true;
            return;
        }
        add(product);
    }
};

bool acceptableScore(double score) {
    return std::isfinite(score) && score >= 0.0 && (score <= 1.0 || score == std::nextafter(1.0, 2.0));
}

double outwardScore(double score) {
    return score == std::nextafter(1.0, 2.0) ? 1.0 : score;
}

bool pairCountOf(std::uint64_t photos, std::uint64_t &pairs) {
    if (photos < 2) {
        pairs = 0;
        return true;
    }
    if (photos > std::numeric_limits<std::uint64_t>::max() / (photos - 1)) {
        return false;
    }
    pairs = photos * (photos - 1) / 2;
    return true;
}

std::size_t pairIndex(std::size_t first, std::size_t second, std::size_t photoCount) {
    return first * photoCount - first * (first + 1) / 2 + (second - first - 1);
}

#pragma mark - 输入

struct sourceRecord {
    std::string path;
    std::string relativeName;
    std::string photoId;
    std::uint64_t contentVersion = 0;
    fileStamp stamp;
};

struct photoRecord {
    photoAsset asset;
    std::vector<sourceRecord> sources;
};

struct changeMarker {
    bool root = false;
    std::string path;
    std::string photoId;
    std::string relativeName;
    std::uint64_t contentVersion = 0;
};

struct requestInput {
    std::vector<photoRecord> photos;
    similarityBridgeConfig configIdentifier = similarityBridgeConfigCoreDefault;
    std::string conversionError;
    std::size_t sourceCount = 0;
    std::size_t maxIdBytes = 0;
    std::size_t maxPathBytes = 0;
    std::size_t maxLibraryIdBytes = 0;
    std::size_t maxRelativeNameBytes = 0;
};

bool convertSourceFile(similarityBridgeSourceFile *file, const std::string &photoId, sourceRecord &record, std::string &error) {
    if (![file isKindOfClass:[similarityBridgeSourceFile class]]) {
        error = "源文件描述类型无效";
        return false;
    }
    if (!fitsInt(file.pixelWidth) || !fitsInt(file.pixelHeight) || !fitsInt(file.exifOrientation) ||
        !fitsInt(file.modifiedNanoseconds) || !fitsInt(file.changedNanoseconds)) {
        error = "照片 " + photoId + " 的源文件属性超出整数范围";
        return false;
    }
    record.path = toStdString(file.path);
    record.relativeName = toStdString(file.relativeName);
    record.photoId = photoId;
    record.contentVersion = file.contentVersion;
    record.stamp.device = file.device;
    record.stamp.inode = file.inode;
    record.stamp.fileType = file.fileType;
    record.stamp.byteSize = file.byteSize;
    if (file.hasModified) {
        record.stamp.modified = fileInstant{static_cast<std::int64_t>(file.modifiedSeconds), static_cast<int>(file.modifiedNanoseconds)};
    }
    if (file.hasChanged) {
        record.stamp.changed = fileInstant{static_cast<std::int64_t>(file.changedSeconds), static_cast<int>(file.changedNanoseconds)};
    }
    return true;
}

std::unique_ptr<requestInput> convertRequest(similarityBridgeRequest *request, std::vector<changeMarker> &markers,
                                             std::unordered_map<std::string, std::size_t> &markerIndex) {
    auto input = std::make_unique<requestInput>();
    input->configIdentifier = request.configIdentifier;
    input->maxLibraryIdBytes = toStdString(request.libraryId).size();

    changeMarker rootMarker;
    rootMarker.root = true;
    rootMarker.path = toStdString(request.rootIdentity.path);
    markers.push_back(rootMarker);
    markerIndex.emplace(rootMarker.path, 0);

    for (similarityBridgePhoto *photo in request.photos) {
        if (![photo isKindOfClass:[similarityBridgePhoto class]]) {
            if (input->conversionError.empty()) {
                input->conversionError = "照片描述类型无效";
            }
            continue;
        }
        photoRecord record;
        record.asset.id = toStdString(photo.photoId);
        record.asset.libraryId = toStdString(photo.libraryId);
        input->maxIdBytes = std::max(input->maxIdBytes, record.asset.id.size());
        const similarityBridgeCaptureTime *captured = photo.captured;
        if (![captured isKindOfClass:[similarityBridgeCaptureTime class]]) {
            if (input->conversionError.empty()) {
                input->conversionError = "照片 " + record.asset.id + " 缺少拍摄时间";
            }
            continue;
        }
        if (!fitsInt(captured.year) || !fitsInt(captured.month) || !fitsInt(captured.day) || !fitsInt(captured.hour) ||
            !fitsInt(captured.minute) || !fitsInt(captured.second) || !fitsInt(captured.nanosecond) ||
            !fitsInt(captured.utcOffsetMinutes)) {
            if (input->conversionError.empty()) {
                input->conversionError = "照片 " + record.asset.id + " 的拍摄时间超出整数范围";
            }
            continue;
        }
        record.asset.captured.source = static_cast<timeSource>(captured.source);
        record.asset.captured.year = static_cast<int>(captured.year);
        record.asset.captured.month = static_cast<int>(captured.month);
        record.asset.captured.day = static_cast<int>(captured.day);
        record.asset.captured.hour = static_cast<int>(captured.hour);
        record.asset.captured.minute = static_cast<int>(captured.minute);
        record.asset.captured.second = static_cast<int>(captured.second);
        record.asset.captured.nanosecond = static_cast<int>(captured.nanosecond);
        record.asset.captured.hasUtcOffset = captured.hasUtcOffset;
        record.asset.captured.utcOffsetMinutes = static_cast<int>(captured.utcOffsetMinutes);

        for (similarityBridgeSourceFile *file in photo.files) {
            sourceRecord source;
            std::string error;
            if (!convertSourceFile(file, record.asset.id, source, error)) {
                if (input->conversionError.empty()) {
                    input->conversionError = error;
                }
                continue;
            }
            sourceFile coreFile;
            coreFile.path = source.path;
            coreFile.raw = file.raw;
            coreFile.byteSize = file.byteSize;
            coreFile.contentVersion = file.contentVersion;
            coreFile.contentDigest.clear();
            coreFile.pixelWidth = static_cast<int>(file.pixelWidth);
            coreFile.pixelHeight = static_cast<int>(file.pixelHeight);
            coreFile.exifOrientation = static_cast<int>(file.exifOrientation);
            record.asset.files.push_back(std::move(coreFile));

            input->maxPathBytes = std::max(input->maxPathBytes, source.path.size());
            input->maxRelativeNameBytes = std::max(input->maxRelativeNameBytes, source.relativeName.size());
            input->sourceCount += 1;

            changeMarker marker;
            marker.path = source.path;
            marker.photoId = record.asset.id;
            marker.relativeName = source.relativeName;
            marker.contentVersion = source.contentVersion;
            if (!markerIndex.emplace(marker.path, markers.size()).second) {
                if (input->conversionError.empty()) {
                    input->conversionError = "源文件路径重复: " + marker.path;
                }
                continue;
            }
            markers.push_back(std::move(marker));
            record.sources.push_back(std::move(source));
        }
        input->photos.push_back(std::move(record));
    }
    return input;
}

bool validateInput(const requestInput &input, const std::string &libraryId, const std::string &rootPath, std::string &error) {
    if (!input.conversionError.empty()) {
        error = input.conversionError;
        return false;
    }
    if (libraryId.empty()) {
        error = "清单缺少图库标识";
        return false;
    }
    if (rootPath.empty() || rootPath.front() != '/') {
        error = "根目录身份缺少规范绝对路径";
        return false;
    }
    if (input.photos.empty()) {
        error = "已知日期照片清单为空";
        return false;
    }
    std::unordered_set<std::string> seenIds;
    seenIds.reserve(input.photos.size());
    for (const photoRecord &record : input.photos) {
        const photoAsset &photo = record.asset;
        if (photo.id.empty()) {
            error = "照片 ID 为空";
            return false;
        }
        if (!seenIds.insert(photo.id).second) {
            error = "照片 ID 重复: " + photo.id;
            return false;
        }
        if (photo.libraryId != libraryId) {
            error = "照片 " + photo.id + " 的图库标识与请求不一致";
            return false;
        }
        if (photo.files.empty() || record.sources.empty()) {
            error = "照片 " + photo.id + " 没有源文件";
            return false;
        }
        for (const sourceFile &file : photo.files) {
            if (file.path.empty() || file.path.front() != '/') {
                error = "照片 " + photo.id + " 的源文件路径不是绝对路径";
                return false;
            }
            if (file.path == rootPath) {
                error = "照片 " + photo.id + " 的源文件路径与根目录相同";
                return false;
            }
            if (file.pixelWidth < 0 || file.pixelHeight < 0) {
                error = "照片 " + photo.id + " 的原始尺寸为负";
                return false;
            }
            if (file.exifOrientation < 0 || file.exifOrientation > 8) {
                error = "照片 " + photo.id + " 的 EXIF 方向不在 0 到 8 内";
                return false;
            }
        }
        for (const sourceRecord &source : record.sources) {
            if (source.relativeName.empty()) {
                error = "照片 " + photo.id + " 的源文件缺少相对文件名";
                return false;
            }
            if (source.stamp.fileType != static_cast<std::uint32_t>(S_IFREG)) {
                error = "照片 " + photo.id + " 的源文件类型不是普通文件";
                return false;
            }
        }
        const captureTime &captured = photo.captured;
        if (!captured.hasDate()) {
            error = "照片 " + photo.id + " 缺少拍摄日期，桥接只接收已知日期照片";
            return false;
        }
        if (captured.month < 1 || captured.month > 12 || captured.day < 1 || captured.day > 31 || captured.hour < 0 || captured.hour > 23 ||
            captured.minute < 0 || captured.minute > 59 || captured.second < 0 || captured.second > 60 || captured.nanosecond < 0 ||
            captured.nanosecond > 999999999) {
            error = "照片 " + photo.id + " 的拍摄时间超出有效范围";
            return false;
        }
        if (captured.hasUtcOffset && (captured.utcOffsetMinutes < -1440 || captured.utcOffsetMinutes > 1440)) {
            error = "照片 " + photo.id + " 的 UTC 偏移超出有效范围";
            return false;
        }
        const int sourceValue = static_cast<int>(captured.source);
        if (sourceValue < static_cast<int>(timeSource::rawCapture) || sourceValue > static_cast<int>(timeSource::missing)) {
            error = "照片 " + photo.id + " 的时间来源无效";
            return false;
        }
    }
    return true;
}

std::int64_t daysFromCivil(int year, int month, int day) {
    const std::int64_t shiftedYear = year - (month <= 2 ? 1 : 0);
    const std::int64_t era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400;
    const std::int64_t yearOfEra = shiftedYear - era * 400;
    const int shiftedMonth = month > 2 ? month - 3 : month + 9;
    const std::int64_t dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1;
    const std::int64_t dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear;
    return era * 146097 + dayOfEra - 719468;
}

std::string paddedNumber(int value, std::size_t width) {
    std::string digits = std::to_string(value);
    if (digits.size() < width) {
        digits.insert(0, width - digits.size(), '0');
    }
    return digits;
}

std::string dayKeyOf(const captureTime &captured) {
    return paddedNumber(captured.year, 4) + '-' + paddedNumber(captured.month, 2) + '-' + paddedNumber(captured.day, 2);
}

struct captureOrder {
    std::int64_t seconds = 0;
    int nanosecond = 0;
};

captureOrder captureOrderOf(const captureTime &captured) {
    captureOrder order;
    const std::int64_t days = daysFromCivil(captured.year, captured.month, captured.day);
    order.seconds = days * 86400 + captured.hour * 3600 + captured.minute * 60 + captured.second;
    if (captured.hasUtcOffset) {
        order.seconds -= static_cast<std::int64_t>(captured.utcOffsetMinutes) * 60;
    }
    order.nanosecond = captured.nanosecond;
    return order;
}

bool earlierCapture(const photoAsset &left, const photoAsset &right) {
    const captureOrder leftOrder = captureOrderOf(left.captured);
    const captureOrder rightOrder = captureOrderOf(right.captured);
    if (leftOrder.seconds != rightOrder.seconds) {
        return leftOrder.seconds < rightOrder.seconds;
    }
    if (leftOrder.nanosecond != rightOrder.nanosecond) {
        return leftOrder.nanosecond < rightOrder.nanosecond;
    }
    return left.id < right.id;
}

struct expectedDay {
    std::string dayKey;
    std::vector<PhotoId> ids;
    std::size_t timeFallbackCount = 0;
};

std::vector<expectedDay> partitionExpected(const std::vector<photoRecord> &photos) {
    std::map<std::string, std::vector<const photoAsset *>> dated;
    for (const photoRecord &record : photos) {
        dated[dayKeyOf(record.asset.captured)].push_back(&record.asset);
    }
    std::vector<expectedDay> days;
    days.reserve(dated.size());
    for (auto &entry : dated) {
        std::vector<const photoAsset *> &group = entry.second;
        std::sort(group.begin(), group.end(),
                  [](const photoAsset *left, const photoAsset *right) { return earlierCapture(*left, *right); });
        expectedDay day;
        day.dayKey = entry.first;
        day.ids.reserve(group.size());
        for (const photoAsset *photo : group) {
            day.ids.push_back(photo->id);
            if (photo->captured.source == timeSource::fileModified) {
                day.timeFallbackCount += 1;
            }
        }
        days.push_back(std::move(day));
    }
    return days;
}

#pragma mark - 配置

bool makeConfig(similarityBridgeConfig identifier, analysisConfig &config, std::string &error) {
    config = analysisConfig{};
    config.execution.featureThreads = kFeatureThreads;
    config.execution.pairThreads = kPairThreads;
    switch (identifier) {
        case similarityBridgeConfigCoreDefault: {
            retrievalMode mode = retrievalMode::hybrid;
            if (const char* requested = std::getenv("PICKPICK_CANDIDATE")) {
                const std::string value(requested);
                if (value == "full") {
                    mode = retrievalMode::full;
                } else if (value == "timeLayout") {
                    mode = retrievalMode::timeLayout;
                } else if (value == "hybrid") {
                    mode = retrievalMode::hybrid;
                } else {
                    error = "PICKPICK_CANDIDATE 只能是 full、timeLayout 或 hybrid";
                    return false;
                }
            }
            config.retrieval.mode = mode;
            return true;
        }
#if defined(appFlowCheck)
        case similarityBridgeConfigJpegOnly:
            config.preprocess.sourceOrder = {sourceKind::jpeg};
            return true;
        case similarityBridgeConfigRawPreviewOnly:
            config.preprocess.sourceOrder = {sourceKind::rawPreview};
            return true;
        case similarityBridgeConfigRawDecodeOnly:
            config.preprocess.sourceOrder = {sourceKind::rawDecode};
            return true;
        case similarityBridgeConfigRawHighMinimum:
            config.preprocess.sourceOrder = {sourceKind::rawDecode};
            config.preprocess.minSourceLongEdge = 6001;
            return true;
        case similarityBridgeConfigEmptySourceOrder:
            config.preprocess.sourceOrder.clear();
            return true;
#endif
        default:
            break;
    }
#if defined(appFlowCheck)
    error = "未知的配置标识";
#else
    error = "当前构建只接受 coreDefault 配置标识";
#endif
    return false;
}

#pragma mark - 任务状态

struct taskState {
    NSUUID *requestId = nil;
    NSUUID *manifestRevision = nil;
    NSUUID *reservationId = nil;
    std::string libraryId;
    similarityBridgeRootIdentity *rootIdentity = nil;

    std::mutex resourceMutex;
    std::unique_ptr<requestInput> input;
    id<similarityBridgeResources> resources = nil;

    void (^progressBlock)(similarityBridgeProgress *) = nil;
    void (^completionBlock)(similarityBridgeResult *_Nullable, NSError *_Nullable) = nil;

    std::atomic<bool> userCancelled{false};
    std::atomic<bool> cancelReported{false};
    cancelToken token;
    std::mutex fatalMutex;
    int fatalCode = 0;
    std::string fatalMessage;
    std::vector<changeMarker> markers;
    std::unordered_map<std::string, std::size_t> markerIndex;
    std::vector<char> changedFlags;

    std::mutex progressMutex;
    bool progressOpen = true;
    bool drainScheduled = false;
    bool hasPending = false;
    std::uint64_t sequence = 0;
    analysisProgress latest{};
    std::uint64_t deliveredCount = 0;
    std::chrono::steady_clock::time_point lastDelivery{};

    std::atomic<int> phase{0};
    std::atomic<bool> analysisFinished{false};
    std::atomic<bool> terminalDelivered{false};
    std::atomic<bool> finished{false};
};

dispatch_queue_t analysisQueue() {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("Wilbur.pickpick.similarity.analysis", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

dispatch_queue_t callbackQueue() {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("Wilbur.pickpick.similarity.callbacks", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

id<similarityBridgeResources> currentResources(const std::shared_ptr<taskState> &state) {
    std::lock_guard<std::mutex> lock(state->resourceMutex);
    return state->resources;
}

std::unique_ptr<requestInput> takeInput(const std::shared_ptr<taskState> &state) {
    std::lock_guard<std::mutex> lock(state->resourceMutex);
    return std::move(state->input);
}

int currentFatalCode(const std::shared_ptr<taskState> &state) {
    std::lock_guard<std::mutex> lock(state->fatalMutex);
    return state->fatalCode;
}

void cancelWaits(const std::shared_ptr<taskState> &state) {
    id<similarityBridgeResources> resources = currentResources(state);
    if (resources != nil) {
        [resources cancelWaitsForRequestId:state->requestId];
    }
}

void finishAnalysisOnce(const std::shared_ptr<taskState> &state) {
    bool expected = false;
    if (!state->analysisFinished.compare_exchange_strong(expected, true)) {
        return;
    }
    id<similarityBridgeResources> resources = currentResources(state);
    if (resources != nil) {
        [resources finishAnalysis:state->reservationId];
    }
}

int normalizeFatalCode(int code, bool changeMarked) {
    switch (code) {
        case 2:
        case 4:
        case 5:
        case 6:
            return code;
        case 3:
            return changeMarked ? 3 : 6;
        default:
            return 6;
    }
}

void recordFatal(const std::shared_ptr<taskState> &state, int code, const std::string &message) {
    if (state->phase.load() >= 2) {
        return;
    }
    try {
        std::lock_guard<std::mutex> lock(state->fatalMutex);
        if (state->fatalCode == 0) {
            state->fatalCode = code;
            state->fatalMessage = message;
        }
    } catch (...) {
    }
    state->token.cancel();
    cancelWaits(state);
}

void reportFailure(const std::shared_ptr<taskState> &state, int code, const std::string &message, const std::string &changedPath) {
    if (state->phase.load() >= 2) {
        return;
    }
    if (code == 1) {
        state->cancelReported.store(true);
        state->token.cancel();
        cancelWaits(state);
        return;
    }
    bool changeMarked = false;
    try {
        std::lock_guard<std::mutex> lock(state->fatalMutex);
        if (code == 3) {
            const auto found = state->markerIndex.find(changedPath);
            if (found != state->markerIndex.end() && found->second < state->changedFlags.size()) {
                state->changedFlags[found->second] = 1;
                changeMarked = true;
            }
        }
    } catch (...) {
        changeMarked = false;
    }
    recordFatal(state, normalizeFatalCode(code, changeMarked), message);
}

#pragma mark - 进度

#if defined(appFlowCheck)
void traceAnalysis(NSUUID *requestId, const char *event, std::uint64_t sequence) {
    std::fprintf(stderr, "analysis request=%s event=%s sequence=%llu ns=%llu\n", requestId.UUIDString.UTF8String, event,
                 static_cast<unsigned long long>(sequence), static_cast<unsigned long long>(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)));
}

struct analysisTimer {
    NSUUID *requestId;
    explicit analysisTimer(NSUUID *id) : requestId(id) { traceAnalysis(requestId, "enter", 0); }
    ~analysisTimer() { traceAnalysis(requestId, "exit", 0); }
};
#endif

void drainProgress(std::shared_ptr<taskState> state);

void forwardProgress(std::shared_ptr<taskState> state, const analysisProgress &progress) {
    bool schedule = false;
    {
        std::lock_guard<std::mutex> lock(state->progressMutex);
        if (!state->progressOpen) {
            return;
        }
        state->latest = progress;
        state->sequence += 1;
        state->hasPending = true;
        if (!state->drainScheduled) {
            state->drainScheduled = true;
            schedule = true;
        }
    }
    if (schedule) {
        dispatch_async(callbackQueue(), ^{
            drainProgress(state);
        });
    }
}

void closeProgress(const std::shared_ptr<taskState> &state) {
    std::lock_guard<std::mutex> lock(state->progressMutex);
    state->progressOpen = false;
    state->hasPending = false;
}

void drainProgress(std::shared_ptr<taskState> state) {
    {
        std::lock_guard<std::mutex> lock(state->progressMutex);
        if (!state->progressOpen) {
            state->drainScheduled = false;
            return;
        }
    }
    const std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now();
    if (state->deliveredCount > 0) {
        const std::chrono::steady_clock::time_point next = state->lastDelivery + kProgressInterval;
        if (now < next) {
            const std::int64_t delay = std::chrono::duration_cast<std::chrono::nanoseconds>(next - now).count();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), callbackQueue(), ^{
                drainProgress(state);
            });
            return;
        }
    }

    analysisProgress snapshot{};
    std::uint64_t sequence = 0;
    void (^block)(similarityBridgeProgress *) = nil;
    {
        std::lock_guard<std::mutex> lock(state->progressMutex);
        if (!state->progressOpen || !state->hasPending) {
            state->drainScheduled = false;
            return;
        }
        snapshot = state->latest;
        sequence = state->sequence;
        state->hasPending = false;
        block = state->progressBlock;
    }
    if (block == nil) {
        std::lock_guard<std::mutex> lock(state->progressMutex);
        state->drainScheduled = false;
        return;
    }

    state->lastDelivery = std::chrono::steady_clock::now();
    state->deliveredCount += 1;
    @autoreleasepool {
        try {
            similarityBridgeProgress *event = [[similarityBridgeProgress alloc] initWithRequestId:state->requestId
                                                                                        libraryId:toNSString(state->libraryId)
                                                                                 manifestRevision:state->manifestRevision
                                                                                            stage:similarityBridgeStageAnalysis
                                                                                         sequence:sequence
                                                                                        daysTotal:snapshot.daysTotal
                                                                                         daysDone:snapshot.daysDone
                                                                                      photosTotal:snapshot.photosTotal
                                                                                       photosDone:snapshot.photosDone
                                                                                       pairsTotal:snapshot.pairsTotal
                                                                                        pairsDone:snapshot.pairsDone
                                                                              comparedPairsTotal:snapshot.comparedPairsTotal
                                                                               comparedPairsDone:snapshot.comparedPairsDone
                                                                                    skippedPairs:snapshot.skippedPairs];
#if defined(appFlowCheck)
            traceAnalysis(state->requestId, "progress", sequence);
#endif
            block(event);
        } catch (...) {
        }
    }

    bool more = false;
    {
        std::lock_guard<std::mutex> lock(state->progressMutex);
        if (state->progressOpen && state->hasPending) {
            more = true;
        } else {
            state->drainScheduled = false;
        }
    }
    if (more) {
        dispatch_async(callbackQueue(), ^{
            drainProgress(state);
        });
    }
}

#pragma mark - 峰值预算

struct peakEstimate {
    bool overflow = false;
    std::uint64_t bytes = 0;
    std::uint64_t totalPairs = 0;
};

bool featureBytes(const analysisConfig &config, std::uint64_t &bytes) {
    byteTotal total;
    const std::uint64_t keypoints = config.feature.maxKeypoints > 0 ? static_cast<std::uint64_t>(config.feature.maxKeypoints) : 0;
    total.addProduct(keypoints, 128 * sizeof(float) + kKeyPointBytes);
    const std::uint64_t registerEdge = static_cast<std::uint64_t>(config.preprocess.registerLongEdge);
    total.addProduct(registerEdge, registerEdge);
    total.add(21 * (100 + 36) * sizeof(float));
    total.add(64 * 1024);
    bytes = total.value;
    return !total.overflow;
}

bool coreFeatureEstimate(const analysisConfig &config, std::uint64_t &bytes) {
    const std::uint64_t keypoints = config.feature.maxKeypoints > 0 ? static_cast<std::uint64_t>(config.feature.maxKeypoints) : 0;
    std::uint64_t local = 0;
    if (!checkedMultiply(keypoints, 128 * sizeof(float) + kKeyPointBytes, local)) {
        return false;
    }
    const double registerPixels = 0.4 * config.preprocess.registerLongEdge * config.preprocess.registerLongEdge;
    if (!std::isfinite(registerPixels) || registerPixels > 4.0e18) {
        return false;
    }
    bytes = local + static_cast<std::uint64_t>(registerPixels) + 64 * 1024;
    return true;
}

bool tileSizeOf(const analysisConfig &config, std::uint64_t &tile) {
    std::uint64_t estimate = 0;
    if (!coreFeatureEstimate(config, estimate)) {
        return false;
    }
    estimate = std::max<std::uint64_t>(1, estimate);
    if (estimate > std::numeric_limits<std::uint64_t>::max() / 2) {
        tile = 1;
        return true;
    }
    const std::uint64_t perTile = std::max<std::uint64_t>(1, config.execution.memoryBudgetBytes / (2 * estimate));
    tile = std::min<std::uint64_t>(perTile, static_cast<std::uint64_t>(config.execution.tilePhotos));
    return true;
}

bool metalPairBytes(const analysisConfig &config, std::uint64_t &bytes) {
    const std::uint64_t keypoints = config.feature.maxKeypoints > 0 ? static_cast<std::uint64_t>(config.feature.maxKeypoints) : 0;
    byteTotal total;
    // 两张输入描述子（行步长拷贝到连续缓冲）与双向各 9 槽候选输出；一对在途一个命令缓冲
    total.addProduct(keypoints, 2ull * 128 * sizeof(float));
    total.addProduct(keypoints, 2ull * 9 * (sizeof(int) + sizeof(float)));
    // 线程组片上临时区、命令缓冲与分配器余量
    total.add(512ull * 1024);
    if (total.overflow) {
        return false;
    }
    bytes = total.value;
    return true;
}

peakEstimate estimatePeak(const requestInput &input, const std::vector<expectedDay> &days, const analysisConfig &config,
                          const std::string &rootPath, const std::string &evidenceFingerprintText, bool includeMetal) {
    peakEstimate estimate;
    const std::uint64_t photoCount = input.photos.size();
    const std::uint64_t sourceCount = input.sourceCount;
    const std::uint64_t idAlloc = stringAllocation(input.maxIdBytes + 1);
    const std::uint64_t pathAlloc = stringAllocation(input.maxPathBytes + 1);
    const std::uint64_t libraryAlloc = stringAllocation(input.maxLibraryIdBytes + 1);
    const std::uint64_t relativeAlloc = stringAllocation(input.maxRelativeNameBytes + 1);
    const std::uint64_t perPair =
        sizeof(pairRecord) + 2 * idAlloc + stringAllocation(evidenceFingerprintText.size() + 1) + kPairFailureAllowance;

    std::uint64_t perFeature = 0;
    std::uint64_t tile = 0;
    if (!featureBytes(config, perFeature) || !tileSizeOf(config, tile)) {
        estimate.overflow = true;
        return estimate;
    }

    byteTotal base;
    base.addProduct(sourceCount, pathAlloc + sizeof(fileStamp) + 64);
    base.add(stringAllocation(rootPath.size() + 1) + 128);
    base.addProduct(photoCount, sizeof(photoAsset) + idAlloc + libraryAlloc);
    base.addProduct(sourceCount, sizeof(sourceFile) + pathAlloc);
    base.addProduct(photoCount, idAlloc + kIndexBytesPerPhoto);
    base.addProduct(days.size(), 64);
    base.addProduct(sourceCount + 1, pathAlloc + idAlloc + relativeAlloc + kMarkerBytesPerSource);
    const bool candidateMode = config.retrieval.mode != retrievalMode::full;
    const bool layoutActive = config.retrieval.layoutTopK > 0 ||
                              (config.retrieval.layoutMinColor < 1.0 && config.retrieval.layoutMinGradient < 1.0);
    if (candidateMode) {
        const std::uint64_t signatureBytesPerPhoto = 64ull * 128ull * sizeof(float) + 128;
        base.addProduct(photoCount, signatureBytesPerPhoto);
    }
    if (base.overflow) {
        estimate.overflow = true;
        return estimate;
    }

    const std::uint64_t budget = config.execution.memoryBudgetBytes;
    const std::uint64_t featureCacheBudget = candidateMode && !layoutActive ? std::max<std::uint64_t>(1, budget / 2) : budget;
    const std::uint64_t featureWindowCount =
        candidateMode && !layoutActive
            ? std::min<std::uint64_t>(photoCount, static_cast<std::uint64_t>(std::max(1, config.retrieval.featureWindow)))
            : 0;
    const std::uint64_t pairThreads = static_cast<std::uint64_t>(std::max(1, config.execution.pairThreads));
    const std::uint64_t featureThreads = static_cast<std::uint64_t>(std::max(1, config.execution.featureThreads));

    byteTotal retained;
    std::uint64_t peak = 0;
    byteTotal totalPairs;
    for (const expectedDay &day : days) {
        const std::uint64_t count = day.ids.size();
        std::uint64_t pairs = 0;
        if (!pairCountOf(count, pairs)) {
            estimate.overflow = true;
            return estimate;
        }
        totalPairs.add(pairs);
        std::uint64_t estimatedRecords = pairs;
        if (candidateMode) {
            const double ratio = std::min(1.0, std::max(0.0, config.retrieval.maxCandidateRatio));
            const double allowed = ratio * static_cast<double>(pairs);
            const std::uint64_t allowedPairs = allowed >= static_cast<double>(pairs) ? pairs : static_cast<std::uint64_t>(std::floor(allowed));
            estimatedRecords = std::min(pairs, allowedPairs);
        }
        byteTotal dayPairs;
        dayPairs.addProduct(estimatedRecords, perPair + sizeof(std::size_t));
        // 候选标记、已比较位图与稀疏排序临时表
        dayPairs.addProduct(pairs, 3);
        if (dayPairs.overflow || totalPairs.overflow) {
            estimate.overflow = true;
            return estimate;
        }
        const std::uint64_t pairBytes = dayPairs.value;

        std::uint64_t cacheBytes = 0;
        if (!checkedMultiply(count, perFeature, cacheBytes)) {
            estimate.overflow = true;
            return estimate;
        }
        const bool evictionPossible = cacheBytes > featureCacheBudget;
        cacheBytes = std::max(perFeature, std::min(featureCacheBudget, cacheBytes));
        const std::uint64_t pinnedCount = std::min<std::uint64_t>(count, 2 * tile);

        byteTotal stage;
        stage.add(base.value);
        stage.add(retained.value);
        stage.add(pairBytes);
        stage.add(cacheBytes);
        if (featureWindowCount > 0) {
            stage.addProduct(featureWindowCount, perFeature);
        }
        if (evictionPossible && !(candidateMode && !layoutActive)) {
            stage.addProduct(pinnedCount, perFeature);
            stage.addProduct(pinnedCount, perFeature);
        }
        std::uint64_t tileSquared = 0;
        if (!checkedMultiply(tile, tile, tileSquared)) {
            estimate.overflow = true;
            return estimate;
        }
        stage.addProduct(tileSquared, 16);  // 块内照片对下标
        stage.addProduct(pairThreads, kPairThreadBytes);
        if (includeMetal) {
            std::uint64_t metalBytes = 0;
            if (!metalPairBytes(config, metalBytes)) {
                estimate.overflow = true;
                return estimate;
            }
            stage.addProduct(pairThreads, metalBytes);
        }
        stage.addProduct(featureThreads, kFeatureThreadBytes);
        stage.addProduct(kConcurrentDecodes, kDecodeCopyBytes);
        if (stage.overflow) {
            estimate.overflow = true;
            return estimate;
        }
        peak = std::max(peak, stage.value);

        byteTotal clusterStage;
        clusterStage.add(base.value);
        clusterStage.add(retained.value);
        clusterStage.add(pairBytes);
        std::uint64_t countSquared = 0;
        if (!checkedMultiply(count, count, countSquared)) {
            estimate.overflow = true;
            return estimate;
        }
        clusterStage.addProduct(countSquared, sizeof(double) + sizeof(char));
        clusterStage.addProduct(count, 64);
        if (clusterStage.overflow) {
            estimate.overflow = true;
            return estimate;
        }
        peak = std::max(peak, clusterStage.value);

        byteTotal assembleStage;
        assembleStage.add(base.value);
        assembleStage.add(retained.value);
        assembleStage.add(pairBytes);
        assembleStage.add(pairBytes);
        assembleStage.addProduct(count, kDayResultBytesPerPhoto);
        if (assembleStage.overflow) {
            estimate.overflow = true;
            return estimate;
        }
        peak = std::max(peak, assembleStage.value);

        retained.add(pairBytes);
        retained.addProduct(count, kDayResultBytesPerPhoto);
        if (retained.overflow) {
            estimate.overflow = true;
            return estimate;
        }
    }

    byteTotal convertStage;
    convertStage.add(retained.value);
    convertStage.addProduct(photoCount, sizeof(photoAsset) + idAlloc + libraryAlloc);
    convertStage.addProduct(sourceCount, sizeof(sourceFile) + pathAlloc);
    convertStage.addProduct(photoCount, kResultDtoBytesPerPhoto);
    convertStage.addProduct(days.size(), 256);
    if (convertStage.overflow) {
        estimate.overflow = true;
        return estimate;
    }
    peak = std::max(peak, convertStage.value);

    byteTotal total;
    total.add(peak);
    total.add(peak / 8);
    total.add(kHeadroomBytes);
    if (total.overflow) {
        estimate.overflow = true;
        return estimate;
    }
    estimate.bytes = total.value;
    estimate.totalPairs = totalPairs.value;
    return estimate;
}

#pragma mark - 结果校验与转换

struct pairDiagnosticRecord {
    std::string first;
    std::string second;
    similarityBridgePairReason reason = similarityBridgePairReasonSourceUnavailable;
    std::string details;
};

struct dayScan {
    std::vector<std::string> errors;
    std::uint64_t totalPairs = 0;
    std::uint64_t comparedPairs = 0;
    std::uint64_t skippedPairs = 0;
    std::uint64_t sourceUnavailable = 0;
    std::uint64_t computeFailed = 0;
    std::size_t sourceUnavailableDiagnostics = 0;
    std::size_t computeFailedDiagnostics = 0;
    std::vector<pairDiagnosticRecord> diagnostics;
};

void accumulatePair(dayScan &scan, const pairRecord &record) {
    if (record.decision.verdict != pairVerdict::unavailable) {
        return;
    }
    pairDiagnosticRecord diagnostic;
    diagnostic.first = record.first;
    diagnostic.second = record.second;
    diagnostic.details = truncateUtf8(record.evidence.failureReason, kDiagnosticBytes);
    if (record.decision.reason == pairReason::sourceUnavailable) {
        scan.sourceUnavailable += 1;
        if (scan.sourceUnavailableDiagnostics < kDiagnosticsPerReason) {
            scan.sourceUnavailableDiagnostics += 1;
            diagnostic.reason = similarityBridgePairReasonSourceUnavailable;
            scan.diagnostics.push_back(std::move(diagnostic));
        }
    } else if (record.decision.reason == pairReason::computeFailed) {
        scan.computeFailed += 1;
        if (scan.computeFailedDiagnostics < kDiagnosticsPerReason) {
            scan.computeFailedDiagnostics += 1;
            diagnostic.reason = similarityBridgePairReasonComputeFailed;
            scan.diagnostics.push_back(std::move(diagnostic));
        }
    }
}

similarityBridgePairSummary *makePairSummary(const dayScan &scan) {
    NSMutableArray<similarityBridgePairDiagnostic *> *diagnostics = [NSMutableArray arrayWithCapacity:scan.diagnostics.size()];
    for (const pairDiagnosticRecord &record : scan.diagnostics) {
        [diagnostics addObject:[[similarityBridgePairDiagnostic alloc] initWithFirst:toNSString(record.first)
                                                                              second:toNSString(record.second)
                                                                              reason:record.reason
                                                                             details:toNSString(record.details)]];
    }
    return [[similarityBridgePairSummary alloc] initWithTotalPairs:scan.totalPairs
                                                     comparedPairs:scan.comparedPairs
                                                      skippedPairs:scan.skippedPairs
                                           sourceUnavailableCount:scan.sourceUnavailable
                                               computeFailedCount:scan.computeFailed
                                                      diagnostics:[diagnostics copy]];
}

bool mapSourceKind(sourceKind kind, similarityBridgeSourceKind &out) {
    switch (kind) {
        case sourceKind::jpeg:
            out = similarityBridgeSourceKindJpeg;
            return true;
        case sourceKind::rawPreview:
            out = similarityBridgeSourceKindRawPreview;
            return true;
        case sourceKind::rawDecode:
            out = similarityBridgeSourceKindRawDecode;
            return true;
    }
    return false;
}

similarityBridgeDay *validateAndConvertDay(const dayResult &day, const expectedDay &expected, const std::string &evidenceFingerprintText,
                                           std::unordered_set<std::string> &groupIds, dayScan &scan) {
    const std::size_t count = expected.ids.size();
    const std::string prefix = expected.dayKey + ": ";

    if (day.photos.size() != count) {
        scan.errors.push_back(prefix + "首次摘要数量 " + std::to_string(day.photos.size()) + " 与输入 " + std::to_string(count) + " 不一致");
    }
    for (std::size_t index = 0; index < count && index < day.photos.size(); ++index) {
        if (day.photos[index].photoId != expected.ids[index]) {
            scan.errors.push_back(prefix + "首次摘要顺序与日内有序 ID 不一致: " + day.photos[index].photoId);
            break;
        }
    }
    if (day.timeFallbackCount != expected.timeFallbackCount) {
        scan.errors.push_back(prefix + "时间回退数 " + std::to_string(day.timeFallbackCount) + " 与输入 " +
                              std::to_string(expected.timeFallbackCount) + " 不一致");
    }

    std::unordered_map<PhotoId, std::size_t> indexOf;
    indexOf.reserve(count);
    for (std::size_t index = 0; index < count; ++index) {
        indexOf.emplace(expected.ids[index], index);
    }

    std::vector<int> groupOf(count, -1);
    std::vector<std::size_t> normalIndices;
    normalIndices.reserve(day.normalMembers.size());
    for (const PhotoId &id : day.normalMembers) {
        const auto found = indexOf.find(id);
        if (found == indexOf.end()) {
            scan.errors.push_back(prefix + "正常组成员不在当日输入中: " + id);
            continue;
        }
        if (groupOf[found->second] != -1) {
            scan.errors.push_back(prefix + "照片重复归组: " + id);
            continue;
        }
        groupOf[found->second] = -2;
        normalIndices.push_back(found->second);
    }
    for (std::size_t position = 1; position < normalIndices.size(); ++position) {
        if (normalIndices[position] <= normalIndices[position - 1]) {
            scan.errors.push_back(prefix + "正常组成员未按日内顺序排列");
            break;
        }
    }

    std::size_t previousFirst = 0;
    bool hasPreviousGroup = false;
    std::vector<std::size_t> groupSizes;
    groupSizes.reserve(day.similarGroups.size());
    for (std::size_t groupIndex = 0; groupIndex < day.similarGroups.size(); ++groupIndex) {
        const similarGroup &group = day.similarGroups[groupIndex];
        if (group.groupId.empty()) {
            scan.errors.push_back(prefix + "相似组 ID 为空");
        } else if (!groupIds.insert(group.groupId).second) {
            scan.errors.push_back(prefix + "相似组 ID 重复: " + group.groupId);
        }
        if (group.members.size() < 2) {
            scan.errors.push_back(prefix + "相似组 " + group.groupId + " 成员不足两张");
        }
        std::size_t firstIndex = count;
        std::size_t previousIndex = 0;
        bool first = true;
        for (const PhotoId &id : group.members) {
            const auto found = indexOf.find(id);
            if (found == indexOf.end()) {
                scan.errors.push_back(prefix + "相似组成员不在当日输入中: " + id);
                continue;
            }
            if (groupOf[found->second] != -1) {
                scan.errors.push_back(prefix + "照片重复归组: " + id);
                continue;
            }
            groupOf[found->second] = static_cast<int>(groupIndex);
            if (first) {
                firstIndex = found->second;
                first = false;
            } else if (found->second <= previousIndex) {
                scan.errors.push_back(prefix + "相似组 " + group.groupId + " 成员未按日内顺序排列");
            }
            previousIndex = found->second;
        }
        if (hasPreviousGroup && firstIndex <= previousFirst) {
            scan.errors.push_back(prefix + "相似组未按首张下标递增排列");
        }
        previousFirst = firstIndex;
        hasPreviousGroup = true;
        groupSizes.push_back(group.members.size());
    }
    for (std::size_t index = 0; index < count; ++index) {
        if (groupOf[index] == -1) {
            scan.errors.push_back(prefix + "照片未归入任何组: " + expected.ids[index]);
        }
    }

    std::vector<char> firstFailed(count, 0);
    std::size_t failedCount = 0;
    for (std::size_t index = 0; index < count && index < day.photos.size(); ++index) {
        if (!day.photos[index].analyzed) {
            firstFailed[index] = 1;
            failedCount += 1;
        }
    }
    std::vector<char> hasFailure(count, 0);
    for (const failedPhoto &failure : day.failures) {
        const auto found = indexOf.find(failure.photoId);
        if (found == indexOf.end()) {
            scan.errors.push_back(prefix + "失败记录不在当日输入中: " + failure.photoId);
            continue;
        }
        if (hasFailure[found->second] != 0) {
            scan.errors.push_back(prefix + "失败记录重复: " + failure.photoId);
            continue;
        }
        hasFailure[found->second] = 1;
        if (firstFailed[found->second] == 0) {
            scan.errors.push_back(prefix + "照片 " + failure.photoId + " 首次提取成功却有失败记录（" + failure.reason + "），按分块重取失败拒绝");
        }
    }
    for (std::size_t index = 0; index < count; ++index) {
        if (firstFailed[index] != 0 && hasFailure[index] == 0) {
            scan.errors.push_back(prefix + "首次提取失败的照片缺少失败记录: " + expected.ids[index]);
        }
    }

    std::uint64_t expectedPairs = 0;
    if (!pairCountOf(count, expectedPairs)) {
        scan.errors.push_back(prefix + "照片对数量溢出");
    }
    scan.totalPairs = expectedPairs;
    const std::size_t comparedPairs = day.pairs.size();
    scan.comparedPairs = comparedPairs;
    scan.skippedPairs = day.retrieval.skippedPairs;
    if (day.pairSlots.size() != comparedPairs) {
        scan.errors.push_back(prefix + "稀疏照片对记录与下标表长度不一致: 记录 " + std::to_string(comparedPairs) +
                              "，下标 " + std::to_string(day.pairSlots.size()));
    }
    if (day.retrieval.totalPairs != expectedPairs) {
        scan.errors.push_back(prefix + "检索诊断照片对总数 " + std::to_string(day.retrieval.totalPairs) + " 与输入 " +
                              std::to_string(expectedPairs) + " 不一致");
    }
    if (day.retrieval.comparedPairs != comparedPairs) {
        scan.errors.push_back(prefix + "检索诊断已比较对数 " + std::to_string(day.retrieval.comparedPairs) +
                              " 与稀疏记录数 " + std::to_string(comparedPairs) + " 不一致");
    }
    if (comparedPairs > expectedPairs || day.retrieval.skippedPairs != expectedPairs - comparedPairs) {
        scan.errors.push_back(prefix + "检索诊断跳过对数 " + std::to_string(day.retrieval.skippedPairs) +
                              " 与输入总对数 " + std::to_string(expectedPairs) + "、已比较 " + std::to_string(comparedPairs) + " 不一致");
    }
    if (day.retrieval.mode != "full" && day.retrieval.mode != "timeLayout" && day.retrieval.mode != "hybrid") {
        scan.errors.push_back(prefix + "检索模式非法: " + day.retrieval.mode);
    }
    if (day.retrieval.indexMode != "exact" && day.retrieval.indexMode != "hnsw") {
        scan.errors.push_back(prefix + "检索索引模式非法: " + day.retrieval.indexMode);
    }
    if (day.retrieval.indexVersion.empty()) {
        scan.errors.push_back(prefix + "检索索引版本为空");
    }
    std::vector<std::uint64_t> groupPairCounts(day.similarGroups.size(), 0);
    std::vector<char> groupMinFound(day.similarGroups.size(), 0);
    std::vector<double> groupMinScore(day.similarGroups.size(), 0);
    std::vector<PhotoId> groupMinFirst(day.similarGroups.size());
    std::vector<PhotoId> groupMinSecond(day.similarGroups.size());
    std::size_t previousSlot = 0;
    bool hasPreviousSlot = false;
    for (std::size_t recordIndex = 0; recordIndex < comparedPairs; ++recordIndex) {
        const pairRecord &record = day.pairs[recordIndex];
        const std::size_t slot = recordIndex < day.pairSlots.size() ? day.pairSlots[recordIndex] : expectedPairs;
        if (slot >= expectedPairs) {
            scan.errors.push_back(prefix + "稀疏照片对下标越界: " + record.first + " / " + record.second);
            continue;
        }
        if (hasPreviousSlot && slot <= previousSlot) {
            scan.errors.push_back(prefix + "稀疏照片对下标未严格递增: slot=" + std::to_string(slot));
        }
        hasPreviousSlot = true;
        previousSlot = slot;
        const auto firstFound = indexOf.find(record.first);
        const auto secondFound = indexOf.find(record.second);
        if (firstFound == indexOf.end() || secondFound == indexOf.end() || firstFound->second == secondFound->second) {
            scan.errors.push_back(prefix + "照片对记录引用未知或相同照片: " + record.first + " / " + record.second);
            continue;
        }
        const std::size_t first = firstFound->second;
        const std::size_t second = secondFound->second;
        const std::size_t lowIndex = std::min(first, second);
        const std::size_t highIndex = std::max(first, second);
        if (pairIndex(lowIndex, highIndex, count) != slot) {
            scan.errors.push_back(prefix + "稀疏照片对下标与记录成员不一致: slot=" + std::to_string(slot));
            continue;
        }
        const PhotoId &lowId = expected.ids[first] < expected.ids[second] ? expected.ids[first] : expected.ids[second];
        const PhotoId &highId = expected.ids[first] < expected.ids[second] ? expected.ids[second] : expected.ids[first];
        if (record.first != lowId || record.second != highId) {
            scan.errors.push_back(prefix + "照片对记录顺序与上三角不符: " + record.first + " / " + record.second);
            continue;
        }
        accumulatePair(scan, record);
        if (record.evidenceFingerprint != evidenceFingerprintText) {
            scan.errors.push_back(prefix + "照片对证据指纹与本次配置不一致: " + record.first + " / " + record.second);
        }
        if (record.decision.verdict == pairVerdict::skipped) {
            scan.errors.push_back(prefix + "稀疏记录中不允许出现候选跳过占位: " + record.first + " / " + record.second);
            continue;
        }
        if (!acceptableScore(record.decision.score)) {
            scan.errors.push_back(prefix + "照片对分值非法: " + record.first + " / " + record.second);
        }
        const bool unavailable = record.decision.verdict == pairVerdict::unavailable;
        const bool sourceUnavailable = record.decision.reason == pairReason::sourceUnavailable;
        const bool computeFailed = record.decision.reason == pairReason::computeFailed;
        if (unavailable != (sourceUnavailable || computeFailed)) {
            scan.errors.push_back(prefix + "照片对判定与原因组合非法: " + record.first + " / " + record.second);
        }
        const bool involvesFailure = firstFailed[first] != 0 || firstFailed[second] != 0;
        if (involvesFailure && !(unavailable && sourceUnavailable)) {
            scan.errors.push_back(prefix + "涉及首次失败照片的照片对未归为来源不可用: " + record.first + " / " + record.second);
        }
        if (unavailable && sourceUnavailable && !involvesFailure) {
            scan.errors.push_back(prefix + "来源不可用的照片对未关联首次失败照片: " + record.first + " / " + record.second);
        }
        if (groupOf[first] >= 0 && groupOf[first] == groupOf[second]) {
            const std::size_t groupIndex = static_cast<std::size_t>(groupOf[first]);
            groupPairCounts[groupIndex] += 1;
            if (record.decision.verdict != pairVerdict::similar) {
                scan.errors.push_back(prefix + "相似组内照片对判定不是 similar: " + record.first + " / " + record.second);
            }
            if (groupMinFound[groupIndex] == 0 || record.decision.score < groupMinScore[groupIndex]) {
                groupMinFound[groupIndex] = 1;
                groupMinScore[groupIndex] = record.decision.score;
                groupMinFirst[groupIndex] = record.first;
                groupMinSecond[groupIndex] = record.second;
            }
        }
    }
    for (std::size_t groupIndex = 0; groupIndex < day.similarGroups.size(); ++groupIndex) {
        const similarGroup &group = day.similarGroups[groupIndex];
        std::uint64_t groupPairs = 0;
        if (!pairCountOf(groupSizes[groupIndex], groupPairs) || groupPairCounts[groupIndex] != groupPairs) {
            scan.errors.push_back(prefix + "相似组 " + group.groupId + " 已核对照片对数不足");
            continue;
        }
        if (groupMinFound[groupIndex] == 0 || groupMinScore[groupIndex] != group.minPairScore || groupMinFirst[groupIndex] != group.minPairFirst ||
            groupMinSecond[groupIndex] != group.minPairSecond) {
            scan.errors.push_back(prefix + "相似组 " + group.groupId + " 的最低分记录与组内照片对不一致");
        }
    }
    std::uint64_t comparable = 0;
    if (!pairCountOf(count - failedCount, comparable)) {
        scan.errors.push_back(prefix + "照片对数量溢出");
    } else if (scan.sourceUnavailable != expectedPairs - comparable) {
        scan.errors.push_back(prefix + "来源不可用对数 " + std::to_string(scan.sourceUnavailable) + " 与首次失败照片数 " +
                              std::to_string(failedCount) + " 不一致");
    }

    NSMutableArray<similarityBridgeGroup *> *groups = [NSMutableArray arrayWithCapacity:day.similarGroups.size()];
    for (const similarGroup &group : day.similarGroups) {
        NSMutableArray<NSString *> *members = [NSMutableArray arrayWithCapacity:group.members.size()];
        for (const PhotoId &id : group.members) {
            [members addObject:toNSString(id)];
        }
        [groups addObject:[[similarityBridgeGroup alloc] initWithGroupId:toNSString(group.groupId)
                                                                 members:[members copy]
                                                            minPairScore:outwardScore(group.minPairScore)
                                                            minPairFirst:toNSString(group.minPairFirst)
                                                           minPairSecond:toNSString(group.minPairSecond)]];
    }
    NSMutableArray<similarityBridgePhotoFailure *> *failures = [NSMutableArray arrayWithCapacity:day.failures.size()];
    for (const failedPhoto &failure : day.failures) {
        [failures addObject:[[similarityBridgePhotoFailure alloc] initWithPhotoId:toNSString(failure.photoId) reason:toNSString(failure.reason)]];
    }
    NSMutableArray<similarityBridgePhotoSummary *> *summaries = [NSMutableArray arrayWithCapacity:day.photos.size()];
    for (const photoSummary &summary : day.photos) {
        NSNumber *usedSource = nil;
        if (summary.analyzed) {
            similarityBridgeSourceKind kind = similarityBridgeSourceKindJpeg;
            if (mapSourceKind(summary.usedSource, kind)) {
                usedSource = @(static_cast<NSInteger>(kind));
            } else {
                scan.errors.push_back(prefix + "首次摘要的来源枚举无效: " + summary.photoId);
            }
        }
        similarityBridgePhotoQuality *quality = [[similarityBridgePhotoQuality alloc] initWithExposureGood:summary.quality.exposureGood
                                                                                               medianLuma:summary.quality.medianLuma
                                                                                               activeCells:summary.quality.activeCells
                                                                                                sharpness:summary.quality.sharpness];
        [summaries addObject:[[similarityBridgePhotoSummary alloc] initWithPhotoId:toNSString(summary.photoId)
                                                                          analyzed:summary.analyzed
                                                                        usedSource:usedSource
                                                                       sourceWidth:summary.sourceWidth
                                                                      sourceHeight:summary.sourceHeight
                                                                        keypoints:summary.keypoints
                                                                    weakKeypoints:summary.weakKeypoints
                                                                           quality:quality]];
    }
    NSMutableArray<NSString *> *normalMembers = [NSMutableArray arrayWithCapacity:day.normalMembers.size()];
    for (const PhotoId &id : day.normalMembers) {
        [normalMembers addObject:toNSString(id)];
    }
    return [[similarityBridgeDay alloc] initWithDayKey:toNSString(day.dayKey)
                                         normalMembers:[normalMembers copy]
                                         similarGroups:[groups copy]
                                               failures:[failures copy]
                                        photoSummaries:[summaries copy]
                                      timeFallbackCount:day.timeFallbackCount
                                            pairSummary:makePairSummary(scan)];
}

struct resultConversion {
    bool ok = false;
    int code = 0;
    std::string message;
    NSArray<similarityBridgePairFailure *> *pairFailures = nil;
    NSArray<similarityBridgeDay *> *days = nil;
    std::string algorithmVersion;
    std::string featureFingerprint;
    std::string evidenceFingerprint;
    std::string configFingerprint;
};

resultConversion convertResult(const analysisResult &result, const std::vector<expectedDay> &expected, const analysisConfig &config) {
    resultConversion conversion;
    conversion.algorithmVersion = result.algorithmVersion;
    conversion.featureFingerprint = result.featureFingerprint;
    conversion.evidenceFingerprint = result.evidenceFingerprint;
    conversion.configFingerprint = result.configFingerprint;

    std::vector<std::string> errors;
    const std::string expectedFeature = featureFingerprint(config);
    const std::string expectedEvidence = evidenceFingerprint(config);
    const std::string expectedConfig = configFingerprint(config);
    const std::string expectedRetrieval = retrievalFingerprint(config);
    if (result.algorithmVersion != kAlgorithmVersion) {
        errors.push_back("算法版本与链接的核心不一致: " + result.algorithmVersion);
    }
    if (result.featureFingerprint != expectedFeature) {
        errors.push_back("特征指纹与本次配置不一致");
    }
    if (result.evidenceFingerprint != expectedEvidence) {
        errors.push_back("证据指纹与本次配置不一致");
    }
    if (result.configFingerprint != expectedConfig) {
        errors.push_back("配置指纹与本次配置不一致");
    }
    if (result.retrievalFingerprint != expectedRetrieval) {
        errors.push_back("检索指纹与本次配置不一致");
    }
    if (result.days.size() != expected.size()) {
        errors.push_back("原生日期数 " + std::to_string(result.days.size()) + " 与提交的已知日期数 " + std::to_string(expected.size()) + " 不一致");
    }

    std::unordered_set<std::string> groupIds;
    NSMutableArray<similarityBridgeDay *> *days = [NSMutableArray arrayWithCapacity:result.days.size()];
    NSMutableArray<similarityBridgePairFailure *> *pairFailures = [NSMutableArray array];
    std::uint64_t totalComputeFailed = 0;
    for (std::size_t index = 0; index < result.days.size(); ++index) {
        const dayResult &day = result.days[index];
        if (index >= expected.size()) {
            errors.push_back("原生日期未按升序覆盖提交的已知日期: " + day.dayKey);
            continue;
        }
        if (day.dayKey != expected[index].dayKey) {
            errors.push_back("原生日期未按升序覆盖提交的已知日期: " + day.dayKey);
        }
        dayScan scan;
        similarityBridgeDay *converted = validateAndConvertDay(day, expected[index], expectedEvidence, groupIds, scan);
        for (const std::string &error : scan.errors) {
            if (errors.size() < 16) {
                errors.push_back(error);
            }
        }
        if (scan.computeFailed > 0) {
            totalComputeFailed += scan.computeFailed;
            [pairFailures addObject:[[similarityBridgePairFailure alloc] initWithDayKey:toNSString(day.dayKey)
                                                                              pairSummary:makePairSummary(scan)]];
        }
        [days addObject:converted];
    }

    if (totalComputeFailed > 0) {
        conversion.code = 5;
        conversion.message = "相似度计算失败，" + std::to_string(totalComputeFailed) + " 对未能完成计算";
        conversion.pairFailures = [pairFailures copy];
        return conversion;
    }
    if (!errors.empty()) {
        conversion.code = 6;
        conversion.message = "原生结果校验失败: " + errors.front();
        return conversion;
    }
    conversion.ok = true;
    conversion.days = [days copy];
    return conversion;
}

#pragma mark - 检查目标落盘

#if defined(appFlowCheck)

struct checkRegistration {
    void (^observer)(NSString *, NSString *) = nil;
    std::string outputDirectory;
    similarityBridgeConfig config = similarityBridgeConfigCoreDefault;
    similarityBridgeCheckDerivation derivation = similarityBridgeCheckDerivationNone;
};

std::mutex &checkMutex() {
    static std::mutex mutex;
    return mutex;
}

std::unordered_map<std::string, checkRegistration> &checkRegistrations() {
    static std::unordered_map<std::string, checkRegistration> registrations;
    return registrations;
}

std::string requestIdText(NSUUID *requestId) {
    return toStdString(requestId.UUIDString);
}

bool lookupCheckRegistration(NSUUID *requestId, checkRegistration &registration) {
    std::lock_guard<std::mutex> lock(checkMutex());
    const auto found = checkRegistrations().find(requestIdText(requestId));
    if (found == checkRegistrations().end()) {
        return false;
    }
    registration = std::move(found->second);
    checkRegistrations().erase(found);
    return true;
}

const char *configName(similarityBridgeConfig config) {
    switch (config) {
        case similarityBridgeConfigCoreDefault:
            return "coreDefault";
        case similarityBridgeConfigJpegOnly:
            return "jpegOnly";
        case similarityBridgeConfigRawPreviewOnly:
            return "rawPreviewOnly";
        case similarityBridgeConfigRawDecodeOnly:
            return "rawDecodeOnly";
        case similarityBridgeConfigRawHighMinimum:
            return "rawHighMinimum";
        case similarityBridgeConfigEmptySourceOrder:
            return "emptySourceOrder";
    }
    return "unknown";
}

const char *retrievalModeName(retrievalMode mode) {
    switch (mode) {
        case retrievalMode::full:
            return "full";
        case retrievalMode::timeLayout:
            return "timeLayout";
        case retrievalMode::hybrid:
            return "hybrid";
    }
    return "unknown";
}

const char *sourceKindName(sourceKind kind) {
    switch (kind) {
        case sourceKind::jpeg:
            return "jpeg";
        case sourceKind::rawPreview:
            return "rawPreview";
        case sourceKind::rawDecode:
            return "rawDecode";
    }
    return "unknown";
}

const char *derivationName(similarityBridgeCheckDerivation derivation) {
    switch (derivation) {
        case similarityBridgeCheckDerivationNone:
            return "none";
        case similarityBridgeCheckDerivationScoreOneUlp:
            return "scoreOneUlp";
        case similarityBridgeCheckDerivationScoreBeyondUlp:
            return "scoreBeyondUlp";
        case similarityBridgeCheckDerivationScoreNegative:
            return "scoreNegative";
        case similarityBridgeCheckDerivationScoreNonFinite:
            return "scoreNonFinite";
        case similarityBridgeCheckDerivationScoreInfinite:
            return "scoreInfinite";
        case similarityBridgeCheckDerivationGroupVerdictDifferent:
            return "groupVerdictDifferent";
        case similarityBridgeCheckDerivationMinScoreOnly:
            return "minScoreOnly";
        case similarityBridgeCheckDerivationMinPairOnly:
            return "minPairOnly";
        case similarityBridgeCheckDerivationEvidenceFingerprint:
            return "evidenceFingerprint";
        case similarityBridgeCheckDerivationComputeFailed:
            return "computeFailed";
        case similarityBridgeCheckDerivationRefetchFailure:
            return "refetchFailure";
        case similarityBridgeCheckDerivationSummaryOrder:
            return "summaryOrder";
        case similarityBridgeCheckDerivationFallbackCount:
            return "fallbackCount";
        case similarityBridgeCheckDerivationPairCount:
            return "pairCount";
        case similarityBridgeCheckDerivationUnavailableWithoutFailure:
            return "unavailableWithoutFailure";
    }
    return "unknown";
}

struct groupLocation {
    std::size_t dayIndex = 0;
    std::size_t groupIndex = 0;
    std::vector<std::size_t> memberIndices;
};

bool locateGroup(const analysisResult &result, const std::vector<expectedDay> &expected, std::size_t minMembers, std::size_t maxMembers,
                 groupLocation &location) {
    for (std::size_t dayIndex = 0; dayIndex < result.days.size() && dayIndex < expected.size(); ++dayIndex) {
        std::unordered_map<PhotoId, std::size_t> indexOf;
        for (std::size_t index = 0; index < expected[dayIndex].ids.size(); ++index) {
            indexOf.emplace(expected[dayIndex].ids[index], index);
        }
        const dayResult &day = result.days[dayIndex];
        for (std::size_t groupIndex = 0; groupIndex < day.similarGroups.size(); ++groupIndex) {
            const similarGroup &group = day.similarGroups[groupIndex];
            if (group.members.size() < minMembers || group.members.size() > maxMembers) {
                continue;
            }
            std::vector<std::size_t> indices;
            bool resolved = true;
            for (const PhotoId &id : group.members) {
                const auto found = indexOf.find(id);
                if (found == indexOf.end()) {
                    resolved = false;
                    break;
                }
                indices.push_back(found->second);
            }
            if (!resolved) {
                continue;
            }
            location.dayIndex = dayIndex;
            location.groupIndex = groupIndex;
            location.memberIndices = std::move(indices);
            return true;
        }
    }
    return false;
}

bool applyDerivation(analysisResult &result, similarityBridgeCheckDerivation derivation, const std::vector<expectedDay> &expected,
                     std::string &error) {
    if (derivation == similarityBridgeCheckDerivationNone) {
        return true;
    }
    groupLocation location;
    const auto groupPair = [&](std::size_t first, std::size_t second) -> pairRecord * {
        dayResult &day = result.days[location.dayIndex];
        const std::size_t slot = pairIndex(first, second, expected[location.dayIndex].ids.size());
        const auto found = std::lower_bound(day.pairSlots.begin(), day.pairSlots.end(), slot);
        if (found == day.pairSlots.end() || *found != slot) {
            return nullptr;
        }
        const std::size_t index = static_cast<std::size_t>(found - day.pairSlots.begin());
        return index < day.pairs.size() ? &day.pairs[index] : nullptr;
    };

    switch (derivation) {
        case similarityBridgeCheckDerivationScoreOneUlp:
        case similarityBridgeCheckDerivationScoreBeyondUlp:
        case similarityBridgeCheckDerivationScoreNegative:
        case similarityBridgeCheckDerivationScoreNonFinite:
        case similarityBridgeCheckDerivationScoreInfinite:
        case similarityBridgeCheckDerivationMinScoreOnly: {
            if (!locateGroup(result, expected, 2, 2, location)) {
                error = "没有两张成员的相似组";
                return false;
            }
            similarGroup &group = result.days[location.dayIndex].similarGroups[location.groupIndex];
            pairRecord *record = groupPair(location.memberIndices[0], location.memberIndices[1]);
            if (record == nullptr) {
                error = "相似组内缺少照片对记录";
                return false;
            }
            if (derivation == similarityBridgeCheckDerivationMinScoreOnly) {
                group.minPairScore = group.minPairScore > 0.5 ? group.minPairScore - 0.25 : group.minPairScore + 0.25;
                return true;
            }
            double score = 0;
            switch (derivation) {
                case similarityBridgeCheckDerivationScoreOneUlp:
                    score = std::nextafter(1.0, 2.0);
                    break;
                case similarityBridgeCheckDerivationScoreBeyondUlp:
                    score = std::nextafter(std::nextafter(1.0, 2.0), 2.0);
                    break;
                case similarityBridgeCheckDerivationScoreNegative:
                    score = -0.25;
                    break;
                case similarityBridgeCheckDerivationScoreInfinite:
                    score = std::numeric_limits<double>::infinity();
                    break;
                default:
                    score = std::numeric_limits<double>::quiet_NaN();
                    break;
            }
            record->decision.score = score;
            group.minPairScore = score;
            return true;
        }
        case similarityBridgeCheckDerivationMinPairOnly: {
            if (locateGroup(result, expected, 3, std::numeric_limits<std::size_t>::max(), location)) {
                similarGroup &group = result.days[location.dayIndex].similarGroups[location.groupIndex];
                for (std::size_t first = 0; first < location.memberIndices.size(); ++first) {
                    for (std::size_t second = first + 1; second < location.memberIndices.size(); ++second) {
                        const pairRecord *other = groupPair(location.memberIndices[first], location.memberIndices[second]);
                        if (other == nullptr) {
                            error = "相似组内缺少照片对记录";
                            return false;
                        }
                        if (other->first != group.minPairFirst || other->second != group.minPairSecond) {
                            group.minPairFirst = other->first;
                            group.minPairSecond = other->second;
                            return true;
                        }
                    }
                }
            }
            if (!locateGroup(result, expected, 2, 2, location)) {
                error = "没有可用的相似组";
                return false;
            }
            similarGroup &group = result.days[location.dayIndex].similarGroups[location.groupIndex];
            std::swap(group.minPairFirst, group.minPairSecond);
            return true;
        }
        case similarityBridgeCheckDerivationGroupVerdictDifferent:
        case similarityBridgeCheckDerivationEvidenceFingerprint:
        case similarityBridgeCheckDerivationComputeFailed: {
            if (!locateGroup(result, expected, 2, std::numeric_limits<std::size_t>::max(), location)) {
                error = "没有可用的相似组";
                return false;
            }
            pairRecord *record = groupPair(location.memberIndices[0], location.memberIndices[1]);
            if (record == nullptr) {
                error = "相似组内缺少照片对记录";
                return false;
            }
            if (derivation == similarityBridgeCheckDerivationGroupVerdictDifferent) {
                record->decision.verdict = pairVerdict::different;
            } else if (derivation == similarityBridgeCheckDerivationEvidenceFingerprint) {
                record->evidenceFingerprint = "0000000000000000";
            } else {
                record->evidence.available = false;
                record->evidence.failureReason = "派生输入";
                record->evidence.steps.preparation = stepState::done;
                record->decision.verdict = pairVerdict::unavailable;
                record->decision.reason = pairReason::computeFailed;
            }
            return true;
        }
        case similarityBridgeCheckDerivationRefetchFailure: {
            dayResult &day = result.days.front();
            for (const photoSummary &summary : day.photos) {
                if (summary.analyzed) {
                    day.failures.push_back(failedPhoto{summary.photoId, "派生输入"});
                    return true;
                }
            }
            error = "没有首次提取成功的照片";
            return false;
        }
        case similarityBridgeCheckDerivationSummaryOrder: {
            dayResult &day = result.days.front();
            if (day.photos.size() < 2) {
                error = "当日照片不足两张";
                return false;
            }
            std::swap(day.photos[0], day.photos[1]);
            return true;
        }
        case similarityBridgeCheckDerivationFallbackCount: {
            result.days.front().timeFallbackCount += 1;
            return true;
        }
        case similarityBridgeCheckDerivationPairCount: {
            dayResult &day = result.days.front();
            if (day.pairs.empty()) {
                error = "当日没有照片对";
                return false;
            }
            day.pairs.pop_back();
            if (!day.pairSlots.empty()) {
                day.pairSlots.pop_back();
            }
            return true;
        }
        case similarityBridgeCheckDerivationUnavailableWithoutFailure: {
            dayResult &day = result.days.front();
            const std::size_t count = expected.front().ids.size();
            std::unordered_map<PhotoId, std::size_t> position;
            position.reserve(count);
            for (std::size_t index = 0; index < expected.front().ids.size(); ++index) {
                position.emplace(expected.front().ids[index], index);
            }
            for (pairRecord &record : day.pairs) {
                const auto firstFound = position.find(record.first);
                const auto secondFound = position.find(record.second);
                if (firstFound == position.end() || secondFound == position.end()) {
                    continue;
                }
                if (firstFound->second >= day.photos.size() || secondFound->second >= day.photos.size()) {
                    continue;
                }
                if (!day.photos[firstFound->second].analyzed || !day.photos[secondFound->second].analyzed) {
                    continue;
                }
                record.evidence.available = false;
                record.evidence.failureReason = "派生输入";
                record.evidence.steps.preparation = stepState::failed;
                record.decision.verdict = pairVerdict::unavailable;
                record.decision.reason = pairReason::sourceUnavailable;
                return true;
            }
            error = "没有可用的照片对";
            return false;
        }
        default:
            error = "未知的派生输入";
            return false;
    }
}

void appendJsonString(std::string &out, const std::string &text) {
    out.push_back('"');
    for (const char raw : text) {
        const unsigned char byte = static_cast<unsigned char>(raw);
        switch (byte) {
            case '"':
                out += "\\\"";
                break;
            case '\\':
                out += "\\\\";
                break;
            case '\b':
                out += "\\b";
                break;
            case '\f':
                out += "\\f";
                break;
            case '\n':
                out += "\\n";
                break;
            case '\r':
                out += "\\r";
                break;
            case '\t':
                out += "\\t";
                break;
            default:
                if (byte < 0x20) {
                    char buffer[8];
                    std::snprintf(buffer, sizeof(buffer), "\\u%04x", byte);
                    out += buffer;
                } else {
                    out.push_back(raw);
                }
                break;
        }
    }
    out.push_back('"');
}

void appendJsonUnsigned(std::string &out, std::uint64_t value) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%llu", static_cast<unsigned long long>(value));
    out += buffer;
}

void appendJsonSigned(std::string &out, std::int64_t value) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%lld", static_cast<long long>(value));
    out += buffer;
}

void appendJsonDouble(std::string &out, double value) {
    char buffer[40];
    std::snprintf(buffer, sizeof(buffer), "%.17g", value);
    out += buffer;
}

void appendPairSummaryJson(std::string &out, const dayScan &scan) {
    out += "{\"totalPairs\":";
    appendJsonUnsigned(out, scan.totalPairs);
    out += ",\"comparedPairs\":";
    appendJsonUnsigned(out, scan.comparedPairs);
    out += ",\"skippedPairs\":";
    appendJsonUnsigned(out, scan.skippedPairs);
    out += ",\"sourceUnavailableCount\":";
    appendJsonUnsigned(out, scan.sourceUnavailable);
    out += ",\"computeFailedCount\":";
    appendJsonUnsigned(out, scan.computeFailed);
    out += ",\"diagnostics\":[";
    bool first = true;
    for (const pairDiagnosticRecord &record : scan.diagnostics) {
        if (!first) {
            out.push_back(',');
        }
        first = false;
        out += "{\"first\":";
        appendJsonString(out, record.first);
        out += ",\"second\":";
        appendJsonString(out, record.second);
        out += ",\"reason\":";
        appendJsonString(out, record.reason == similarityBridgePairReasonComputeFailed ? "computeFailed" : "sourceUnavailable");
        out += ",\"details\":";
        appendJsonString(out, record.details);
        out.push_back('}');
    }
    out += "]}";
}

std::string buildNativeDump(const analysisResult &result, const std::shared_ptr<taskState> &state, const analysisConfig &config,
                            similarityBridgeConfig identifier, const peakEstimate &estimate,
                            similarityBridgeCheckDerivation derivation) {
    std::string out;
    out.reserve(4096);
    out += "{\"requestId\":";
    appendJsonString(out, requestIdText(state->requestId));
    out += ",\"libraryId\":";
    appendJsonString(out, state->libraryId);
    out += ",\"manifestRevision\":";
    appendJsonString(out, requestIdText(state->manifestRevision));
    out += ",\"configIdentifier\":";
    appendJsonString(out, configName(identifier));
    if (derivation != similarityBridgeCheckDerivationNone) {
        out += ",\"checkDerivation\":";
        appendJsonString(out, derivationName(derivation));
    }
    out += ",\"algorithmVersion\":";
    appendJsonString(out, result.algorithmVersion);
    out += ",\"featureFingerprint\":";
    appendJsonString(out, result.featureFingerprint);
    out += ",\"evidenceFingerprint\":";
    appendJsonString(out, result.evidenceFingerprint);
    out += ",\"configFingerprint\":";
    appendJsonString(out, result.configFingerprint);
    out += ",\"retrievalFingerprint\":";
    appendJsonString(out, result.retrievalFingerprint);
    out += ",\"matcher\":";
    out += "{\"requestedBackend\":";
    appendJsonString(out, result.matcher.requestedBackend);
    out += ",\"backend\":";
    appendJsonString(out, result.matcher.backend);
    out += ",\"version\":";
    appendJsonString(out, result.matcher.version);
    out += ",\"shaderSource\":";
    appendJsonString(out, result.matcher.shaderSource);
    out += ",\"device\":";
    appendJsonString(out, result.matcher.device);
    out += ",\"fallbackReason\":";
    appendJsonString(out, result.matcher.fallbackReason);
    out += ",\"commandBuffers\":";
    appendJsonUnsigned(out, result.matcher.commandBuffers);
    out += ",\"dispatches\":";
    appendJsonUnsigned(out, result.matcher.dispatches);
    out += ",\"pairsProcessed\":";
    appendJsonUnsigned(out, result.matcher.pairsProcessed);
    out += ",\"gpuPairs\":";
    appendJsonUnsigned(out, result.matcher.gpuPairs);
    out += ",\"fallbackPairs\":";
    appendJsonUnsigned(out, result.matcher.fallbackPairs);
    out += ",\"rowsProcessed\":";
    appendJsonUnsigned(out, result.matcher.rowsProcessed);
    out += ",\"gpuRows\":";
    appendJsonUnsigned(out, result.matcher.gpuRows);
    out += ",\"verifiedRows\":";
    appendJsonUnsigned(out, result.matcher.verifiedRows);
    out += ",\"cpuFallbackRows\":";
    appendJsonUnsigned(out, result.matcher.cpuFallbackRows);
    out += ",\"cpuFallbackRatio\":";
    appendJsonDouble(out, result.matcher.cpuFallbackRatio);
    out.push_back('}');
    out += ",\"peakEstimateBytes\":";
    appendJsonUnsigned(out, estimate.bytes);
    out += ",\"totalPairs\":";
    appendJsonUnsigned(out, estimate.totalPairs);
    out += ",\"config\":{\"detailLongEdge\":";
    appendJsonSigned(out, config.preprocess.detailLongEdge);
    out += ",\"minSourceLongEdge\":";
    appendJsonSigned(out, config.preprocess.minSourceLongEdge);
    out += ",\"sourceOrder\":[";
    for (std::size_t index = 0; index < config.preprocess.sourceOrder.size(); ++index) {
        if (index > 0) {
            out.push_back(',');
        }
        appendJsonString(out, sourceKindName(config.preprocess.sourceOrder[index]));
    }
    out += "],\"featureThreads\":";
    appendJsonSigned(out, config.execution.featureThreads);
    out += ",\"pairThreads\":";
    appendJsonSigned(out, config.execution.pairThreads);
    out += ",\"memoryBudgetBytes\":";
    appendJsonUnsigned(out, config.execution.memoryBudgetBytes);
    out += ",\"tilePhotos\":";
    appendJsonSigned(out, config.execution.tilePhotos);
    out += ",\"retrieval\":{\"mode\":";
    appendJsonString(out, retrievalModeName(config.retrieval.mode));
    out += ",\"timeNeighborsPerSide\":";
    appendJsonSigned(out, config.retrieval.timeNeighborsPerSide);
    out += ",\"timeWindowSeconds\":";
    appendJsonSigned(out, config.retrieval.timeWindowSeconds);
    out += ",\"vladTopK\":";
    appendJsonSigned(out, config.retrieval.vladTopK);
    out += ",\"vladMutualOnly\":";
    out += config.retrieval.vladMutualOnly ? "true" : "false";
    out += ",\"componentCompletion\":";
    out += config.retrieval.componentCompletion ? "true" : "false";
    out += ",\"maxCandidateRatio\":";
    appendJsonDouble(out, config.retrieval.maxCandidateRatio);
    out += ",\"featureWindow\":";
    appendJsonSigned(out, config.retrieval.featureWindow);
    out += ",\"codebookVersion\":";
    appendJsonString(out, config.retrieval.codebookVersion);
    out += "}";
    out += "},\"days\":[";
    for (std::size_t dayIndex = 0; dayIndex < result.days.size(); ++dayIndex) {
        if (dayIndex > 0) {
            out.push_back(',');
        }
        const dayResult &day = result.days[dayIndex];
        out += "{\"dayKey\":";
        appendJsonString(out, day.dayKey);
        out += ",\"timeFallbackCount\":";
        appendJsonUnsigned(out, day.timeFallbackCount);
        out += ",\"normalMembers\":[";
        for (std::size_t index = 0; index < day.normalMembers.size(); ++index) {
            if (index > 0) {
                out.push_back(',');
            }
            appendJsonString(out, day.normalMembers[index]);
        }
        out += "],\"similarGroups\":[";
        for (std::size_t groupIndex = 0; groupIndex < day.similarGroups.size(); ++groupIndex) {
            if (groupIndex > 0) {
                out.push_back(',');
            }
            const similarGroup &group = day.similarGroups[groupIndex];
            out += "{\"groupId\":";
            appendJsonString(out, group.groupId);
            out += ",\"members\":[";
            for (std::size_t index = 0; index < group.members.size(); ++index) {
                if (index > 0) {
                    out.push_back(',');
                }
                appendJsonString(out, group.members[index]);
            }
            out += "],\"minPairScore\":";
            appendJsonDouble(out, group.minPairScore);
            out += ",\"minPairScoreNormalized\":";
            out += outwardScore(group.minPairScore) != group.minPairScore ? "true" : "false";
            out += ",\"minPairFirst\":";
            appendJsonString(out, group.minPairFirst);
            out += ",\"minPairSecond\":";
            appendJsonString(out, group.minPairSecond);
            out.push_back('}');
        }
        out += "],\"failures\":[";
        for (std::size_t index = 0; index < day.failures.size(); ++index) {
            if (index > 0) {
                out.push_back(',');
            }
            out += "{\"photoId\":";
            appendJsonString(out, day.failures[index].photoId);
            out += ",\"reason\":";
            appendJsonString(out, day.failures[index].reason);
            out.push_back('}');
        }
        out += "],\"photos\":[";
        for (std::size_t index = 0; index < day.photos.size(); ++index) {
            if (index > 0) {
                out.push_back(',');
            }
            const photoSummary &summary = day.photos[index];
            out += "{\"photoId\":";
            appendJsonString(out, summary.photoId);
            out += ",\"analyzed\":";
            out += summary.analyzed ? "true" : "false";
            out += ",\"usedSource\":";
            appendJsonString(out, sourceKindName(summary.usedSource));
            out += ",\"sourceWidth\":";
            appendJsonSigned(out, summary.sourceWidth);
            out += ",\"sourceHeight\":";
            appendJsonSigned(out, summary.sourceHeight);
            out += ",\"keypoints\":";
            appendJsonSigned(out, summary.keypoints);
            out += ",\"weakKeypoints\":";
            appendJsonSigned(out, summary.weakKeypoints);
            out += ",\"quality\":{\"exposureGood\":";
            appendJsonDouble(out, summary.quality.exposureGood);
            out += ",\"medianLuma\":";
            appendJsonDouble(out, summary.quality.medianLuma);
            out += ",\"activeCells\":";
            appendJsonSigned(out, summary.quality.activeCells);
            out += ",\"sharpness\":";
            appendJsonDouble(out, summary.quality.sharpness);
            out += "}}";
        }
        out += "],\"pairSummary\":";
        dayScan scan;
        scan.totalPairs = day.retrieval.totalPairs;
        scan.comparedPairs = day.retrieval.comparedPairs;
        scan.skippedPairs = day.retrieval.skippedPairs;
        if (scan.totalPairs == 0 && !day.photos.empty()) {
            pairCountOf(day.photos.size(), scan.totalPairs);
        }
        for (const pairRecord &record : day.pairs) {
            accumulatePair(scan, record);
        }
        appendPairSummaryJson(out, scan);
        out += ",\"retrieval\":{\"mode\":";
        appendJsonString(out, day.retrieval.mode);
        out += ",\"totalPairs\":";
        appendJsonUnsigned(out, day.retrieval.totalPairs);
        out += ",\"comparedPairs\":";
        appendJsonUnsigned(out, day.retrieval.comparedPairs);
        out += ",\"skippedPairs\":";
        appendJsonUnsigned(out, day.retrieval.skippedPairs);
        out += ",\"candidatePairs\":";
        appendJsonUnsigned(out, day.retrieval.candidatePairs);
        out += ",\"componentCompletionPairs\":";
        appendJsonUnsigned(out, day.retrieval.componentCompletionPairs);
        out += ",\"auditPairs\":";
        appendJsonUnsigned(out, day.retrieval.auditPairs);
        out += ",\"timePairs\":";
        appendJsonUnsigned(out, day.retrieval.timePairs);
        out += ",\"layoutPairs\":";
        appendJsonUnsigned(out, day.retrieval.layoutPairs);
        out += ",\"vladPairs\":";
        appendJsonUnsigned(out, day.retrieval.vladPairs);
        out += ",\"pHashPairs\":";
        appendJsonUnsigned(out, day.retrieval.pHashPairs);
        out += ",\"indexMode\":";
        appendJsonString(out, day.retrieval.indexMode);
        out += ",\"indexVersion\":";
        appendJsonString(out, day.retrieval.indexVersion);
        out += ",\"fallbackReason\":";
        appendJsonString(out, day.retrieval.fallbackReason);
        out += "}";
        out.push_back('}');
    }
    out += "]}";
    return out;
}

[[noreturn]] void failNativeDump(const std::string &path, const char *reason) {
    std::fprintf(stderr, "相似度原生结果落盘失败: %s（%s）\n", path.c_str(), reason);
    std::exit(EXIT_FAILURE);
}

void writeNativeDump(const std::string &outputDirectory, const std::shared_ptr<taskState> &state, const analysisResult &result,
                     const analysisConfig &config, similarityBridgeConfig identifier, const peakEstimate &estimate,
                     similarityBridgeCheckDerivation derivation) {
    const std::string directory = outputDirectory + "/native";
    const std::string path = directory + "/" + requestIdText(state->requestId) + ".json";
    if (::mkdir(outputDirectory.c_str(), 0755) != 0 && errno != EEXIST) {
        failNativeDump(path, "无法创建输出目录");
    }
    if (::mkdir(directory.c_str(), 0755) != 0 && errno != EEXIST) {
        failNativeDump(path, "无法创建 native 目录");
    }
    const std::string payload = buildNativeDump(result, state, config, identifier, estimate, derivation);
    std::FILE *file = std::fopen(path.c_str(), "wb");
    if (file == nullptr) {
        failNativeDump(path, "无法打开文件");
    }
    const std::size_t written = std::fwrite(payload.data(), 1, payload.size(), file);
    const bool flushed = std::fflush(file) == 0;
    const bool closed = std::fclose(file) == 0;
    if (written != payload.size() || !flushed || !closed) {
        failNativeDump(path, "写入不完整");
    }
}

#endif  // defined(appFlowCheck)

#pragma mark - 终态

struct terminalOutcome {
    bool success = false;
    NSArray<similarityBridgeDay *> *days = nil;
    std::string algorithmVersion;
    std::string featureFingerprint;
    std::string evidenceFingerprint;
    std::string configFingerprint;
    int code = 0;
    std::string message;
    NSArray<similarityBridgeInputChange *> *inputChanges = nil;
    NSArray<similarityBridgePairFailure *> *pairFailures = nil;
    NSNumber *estimate = nil;
};

NSArray<similarityBridgeInputChange *> *collectInputChanges(const std::shared_ptr<taskState> &state) {
    NSMutableArray<similarityBridgeInputChange *> *changes = [NSMutableArray array];
    try {
        std::vector<char> flags;
        std::vector<changeMarker> markers;
        {
            std::lock_guard<std::mutex> lock(state->fatalMutex);
            flags = state->changedFlags;
            markers = state->markers;
        }
        for (std::size_t index = 0; index < markers.size() && index < flags.size(); ++index) {
            if (flags[index] == 0) {
                continue;
            }
            const changeMarker &marker = markers[index];
            [changes addObject:[[similarityBridgeInputChange alloc]
                                   initWithRequestId:state->requestId
                                          libraryId:toNSString(state->libraryId)
                                   manifestRevision:state->manifestRevision
                                       rootIdentity:state->rootIdentity
                                              scope:marker.root ? similarityBridgeInputChangeScopeRoot : similarityBridgeInputChangeScopeSource
                                            photoId:marker.root ? nil : toNSString(marker.photoId)
                                       relativeName:marker.root ? nil : toNSString(marker.relativeName)
                                     contentVersion:marker.root ? 0 : marker.contentVersion]];
        }
    } catch (...) {
        [changes removeAllObjects];
    }
    return [changes copy];
}

NSError *makeError(const terminalOutcome &outcome) {
    try {
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        NSString *description = toNSString(outcome.message);
        info[NSLocalizedDescriptionKey] = description.length > 0 ? description : @"相似度分析失败";
        if (outcome.inputChanges.count > 0) {
            info[similarityBridgeInputChangesKey] = outcome.inputChanges;
        }
        if (outcome.pairFailures.count > 0) {
            info[similarityBridgePairFailuresKey] = outcome.pairFailures;
        }
        if (outcome.code == 4 && outcome.estimate != nil) {
            info[similarityBridgePeakEstimateKey] = outcome.estimate;
        }
        return [NSError errorWithDomain:similarityBridgeErrorDomain code:outcome.code userInfo:[info copy]];
    } catch (...) {
        return [NSError errorWithDomain:similarityBridgeErrorDomain
                                   code:outcome.code
                               userInfo:@{NSLocalizedDescriptionKey : @"相似度分析失败"}];
    }
}

void releaseState(const std::shared_ptr<taskState> &state) {
    {
        std::lock_guard<std::mutex> lock(state->progressMutex);
        state->progressBlock = nil;
    }
    state->completionBlock = nil;
    {
        std::lock_guard<std::mutex> lock(state->fatalMutex);
        state->markers.clear();
        state->markerIndex.clear();
        state->changedFlags.clear();
    }
    std::unique_ptr<requestInput> input = takeInput(state);
}

void deliverTerminal(std::shared_ptr<taskState> state, const terminalOutcome &outcome) {
    bool expected = false;
    if (!state->terminalDelivered.compare_exchange_strong(expected, true)) {
        return;
    }
    NSError *error = nil;
    similarityBridgeResult *result = nil;
    if (outcome.success) {
        try {
            result = [[similarityBridgeResult alloc] initWithRequestId:state->requestId
                                                            libraryId:toNSString(state->libraryId)
                                                     manifestRevision:state->manifestRevision
                                                                 days:outcome.days
                                                      algorithmVersion:toNSString(outcome.algorithmVersion)
                                                    featureFingerprint:toNSString(outcome.featureFingerprint)
                                                   evidenceFingerprint:toNSString(outcome.evidenceFingerprint)
                                                     configFingerprint:toNSString(outcome.configFingerprint)];
        } catch (...) {
            result = nil;
        }
        if (result == nil) {
            terminalOutcome fallback;
            fallback.code = 4;
            fallback.message = "结果 DTO 构造失败";
            error = makeError(fallback);
        }
    } else {
        error = makeError(outcome);
    }
    __block similarityBridgeResult *strongResult = result;
    __block NSError *strongError = error;
    dispatch_async(callbackQueue(), ^{
        @autoreleasepool {
            void (^completion)(similarityBridgeResult *_Nullable, NSError *_Nullable) = state->completionBlock;
            state->completionBlock = nil;
            if (completion != nil) {
#if defined(appFlowCheck)
                traceAnalysis(state->requestId, "completion", 0);
#endif
                completion(strongResult, strongError);
            }
        }
        strongResult = nil;
        strongError = nil;
        releaseState(state);
        id<similarityBridgeResources> resources = nil;
        {
            std::lock_guard<std::mutex> lock(state->resourceMutex);
            resources = state->resources;
            state->resources = nil;
        }
        state->finished.store(true);
        if (resources != nil) {
            [resources finishCallbacks:state->reservationId];
        }
    });
}

#pragma mark - 执行路径

void schedulePump(id<similarityBridgeResources> resources);

void verifyBatch(const std::shared_ptr<taskState> &state, platformImageSource &source) {
    try {
        source.verifyBatch();
    } catch (const std::bad_alloc &) {
        recordFatal(state, 4, "整批复核分配失败");
    } catch (const std::exception &error) {
        recordFatal(state, 6, std::string("整批复核失败: ") + error.what());
    } catch (...) {
        recordFatal(state, 6, "整批复核出现未知异常");
    }
}

terminalOutcome executeAnalysis(const std::shared_ptr<taskState> &state) {
    terminalOutcome outcome;
    std::unique_ptr<requestInput> input = takeInput(state);
    if (!input) {
        outcome.code = 6;
        outcome.message = "请求内容已释放";
        return outcome;
    }

    int deferredCode = 0;
    std::string deferredMessage;
    NSArray<similarityBridgePairFailure *> *pairFailures = nil;
    NSArray<similarityBridgeDay *> *days = nil;
    resultConversion conversion;
    bool cancelled = false;
    NSNumber *estimateNumber = nil;

    try {
        std::string validationError;
        if (state->token.cancelled()) {
        } else if (!validateInput(*input, state->libraryId, toStdString(state->rootIdentity.path), validationError)) {
            recordFatal(state, 2, validationError);
        } else {
            similarityBridgeConfig identifier = input->configIdentifier;
#if defined(appFlowCheck)
            checkRegistration registration;
            const bool registered = lookupCheckRegistration(state->requestId, registration);
            if (registered) {
                identifier = registration.config;
            }
#endif
            analysisConfig config;
            std::string configError;
            if (!makeConfig(identifier, config, configError)) {
                recordFatal(state, 2, configError);
            } else {
                config.validate();
                const neighborMatcherSelection matcherSelection = selectNeighborMatcherFromEnvironment();
                const bool includeMetalEstimate = matcherSelection.requestedBackend == "metal";

                const std::vector<expectedDay> expected = partitionExpected(input->photos);
                const std::string rootPath = toStdString(state->rootIdentity.path);

                sourceManifest manifest;
#if defined(appFlowCheck)
                if (registration.observer != nil) {
                    manifest.observe = [observer = registration.observer](const char *stage, const std::string &path) {
                        @autoreleasepool { observer([NSString stringWithUTF8String:stage], toNSString(path)); }
                    };
                }
#endif
                manifest.rootPath = rootPath;
                manifest.rootDevice = state->rootIdentity.device;
                manifest.rootInode = state->rootIdentity.inode;
                manifest.stampsByPath.reserve(input->sourceCount);
                for (const photoRecord &record : input->photos) {
                    for (const sourceRecord &source : record.sources) {
                        manifest.stampsByPath.emplace(source.path, source.stamp);
                    }
                }

                id<similarityBridgeResources> resources = currentResources(state);
                if (resources == nil) {
                    recordFatal(state, 6, "资源协调器已释放");
                } else {
                    std::shared_ptr<platformImageSource> source = makePlatformSource(
                        std::move(manifest), state->requestId, resources, [state]() { return state->token.cancelled(); },
                        [state](int code, const std::string &message, const std::string &changedPath) {
                            reportFailure(state, code, message, changedPath);
                        });
                    if (!source) {
                        recordFatal(state, 6, "平台图像来源创建失败");
                    } else {
                        verifyBatch(state, *source);

                        const std::string evidenceText = evidenceFingerprint(config);
                        const peakEstimate estimate = estimatePeak(*input, expected, config, rootPath, evidenceText, includeMetalEstimate);
#if defined(appFlowCheck)
                        const bool dumpRequested = registered && !registration.outputDirectory.empty();
#endif
                        if (currentFatalCode(state) == 0 && !state->token.cancelled()) {
                            if (estimate.overflow) {
                                recordFatal(state, 4, "峰值预算估算溢出");
                            } else {
                                estimateNumber = @(static_cast<unsigned long long>(estimate.bytes));
                                if (![resources reserveExecutionBytes:estimate.bytes reservationId:state->reservationId]) {
                                    recordFatal(state, 4, "分析预算不足，估算峰值 " + std::to_string(estimate.bytes) + " 字节，照片对 " +
                                                              std::to_string(estimate.totalPairs));
                                }
                            }
                        }

                        if (currentFatalCode(state) == 0 && !state->token.cancelled()) {
                            analysisRequest request;
                            request.photos.reserve(input->photos.size());
                            for (photoRecord &record : input->photos) {
                                request.photos.push_back(std::move(record.asset));
                            }
                            request.config = config;
                            request.source = source;
                            request.matcher = matcherSelection;
                            request.cancel = &state->token;
                            request.progress = [state](const analysisProgress &progress) { forwardProgress(state, progress); };

#if defined(appFlowCheck)
                            analysisResult result = [&] {
                                analysisTimer timer(state->requestId);
                                return analyze(request);
                            }();
                            if (registration.observer != nil) {
                                registration.observer(@"afterCore", state->rootIdentity.path);
                            }
                            if (dumpRequested) {
                                writeNativeDump(registration.outputDirectory, state, result, config, identifier, estimate,
                                                registration.derivation);
                            }
                            if (registered && registration.derivation != similarityBridgeCheckDerivationNone) {
                                std::string derivationError;
                                if (!applyDerivation(result, registration.derivation, expected, derivationError)) {
                                    recordFatal(state, 6, "检查派生输入无法构造: " + derivationError);
                                }
                            }
#else
                            analysisResult result = analyze(request);
#endif
                            verifyBatch(state, *source);
                            if (currentFatalCode(state) == 0 && !state->token.cancelled()) {
                                conversion = convertResult(result, expected, config);
                                if (conversion.ok) {
                                    days = conversion.days;
                                } else {
                                    deferredCode = conversion.code;
                                    deferredMessage = conversion.message;
                                    pairFailures = conversion.pairFailures;
                                }
                            }
                        }
                    }
                }
            }
        }
    } catch (const analysisCancelled &) {
        cancelled = true;
    } catch (const std::bad_alloc &) {
        deferredCode = 4;
        deferredMessage = "桥接分配失败";
    } catch (const std::invalid_argument &error) {
        deferredCode = 2;
        deferredMessage = error.what();
    } catch (const std::exception &error) {
        deferredCode = 5;
        deferredMessage = error.what();
    } catch (...) {
        deferredCode = 6;
        deferredMessage = "未知异常";
    }

    int fatalCode = 0;
    std::string fatalMessage;
    {
        std::lock_guard<std::mutex> lock(state->fatalMutex);
        fatalCode = state->fatalCode;
        fatalMessage = state->fatalMessage;
    }
    outcome.estimate = estimateNumber;
    if (fatalCode != 0) {
        outcome.code = fatalCode;
        outcome.message = fatalMessage;
        outcome.inputChanges = collectInputChanges(state);
        if (outcome.code == 3 && outcome.inputChanges.count == 0) {
            outcome.code = 6;
        }
    } else if (state->userCancelled.load() || cancelled || state->cancelReported.load()) {
        outcome.code = 1;
        outcome.message = "相似度分析已取消";
    } else if (deferredCode != 0) {
        outcome.code = deferredCode;
        outcome.message = deferredMessage;
        outcome.pairFailures = pairFailures;
    } else if (days != nil) {
        outcome.success = true;
        outcome.days = days;
        outcome.algorithmVersion = conversion.algorithmVersion;
        outcome.featureFingerprint = conversion.featureFingerprint;
        outcome.evidenceFingerprint = conversion.evidenceFingerprint;
        outcome.configFingerprint = conversion.configFingerprint;
    } else {
        outcome.code = 6;
        outcome.message = "原生结果未生成";
    }
    return outcome;
}

void runTask(const std::shared_ptr<taskState> &state) {
    state->phase.store(1);
    @autoreleasepool {
        terminalOutcome outcome;
        try {
            outcome = executeAnalysis(state);
        } catch (...) {
            outcome = terminalOutcome{};
            outcome.code = 6;
            outcome.message = "桥接执行出现未知异常";
        }
        closeProgress(state);
        state->phase.store(2);
        finishAnalysisOnce(state);
        schedulePump(currentResources(state));
        deliverTerminal(state, outcome);
    }
}

void finishQueuedCancel(const std::shared_ptr<taskState> &state) {
    state->phase.store(2);
    closeProgress(state);
    std::unique_ptr<requestInput> input = takeInput(state);
    finishAnalysisOnce(state);
    schedulePump(currentResources(state));
    terminalOutcome outcome;
    outcome.code = 1;
    try {
        outcome.message = "相似度分析已取消";
    } catch (...) {
    }
    deliverTerminal(state, outcome);
}

void cancelTask(const std::shared_ptr<taskState> &state) {
    if (!state || state->finished.load() || state->phase.load() >= 2) {
        return;
    }
    state->userCancelled.store(true);
    state->token.cancel();
    cancelWaits(state);
    if (state->phase.load() != 0) {
        return;
    }
    id<similarityBridgeResources> resources = currentResources(state);
    if (resources == nil) {
        return;
    }
    if ([resources cancelQueuedAnalysis:state->reservationId]) {
        finishQueuedCancel(state);
    }
}

#pragma mark - 串行分析队列

void schedulePump(id<similarityBridgeResources> resources) {
    if (resources == nil) {
        return;
    }
    static std::atomic<bool> pending{false};
    if (pending.exchange(true)) {
        return;
    }
    dispatch_async(analysisQueue(), ^{
        pending.store(false);
        similarityBridgeTask *task = [resources takeReadyAnalysis];
        if (task == nil) {
            return;
        }
        runTask([task bridgeState]);
    });
}

}  // namespace

#pragma mark - DTO

@implementation similarityBridgeRootIdentity
- (instancetype)initWithPath:(NSString *)path device:(uint64_t)device inode:(uint64_t)inode {
    self = [super init];
    if (self) {
        _path = [path copy];
        _device = device;
        _inode = inode;
    }
    return self;
}
@end

@implementation similarityBridgeSourceFile
- (instancetype)initWithPath:(NSString *)path
                relativeName:(NSString *)relativeName
                         raw:(BOOL)raw
                    byteSize:(uint64_t)byteSize
              contentVersion:(uint64_t)contentVersion
                 pixelWidth:(NSInteger)pixelWidth
                pixelHeight:(NSInteger)pixelHeight
             exifOrientation:(NSInteger)exifOrientation
                     device:(uint64_t)device
                     inode:(uint64_t)inode
                   fileType:(uint32_t)fileType
                hasModified:(BOOL)hasModified
            modifiedSeconds:(int64_t)modifiedSeconds
        modifiedNanoseconds:(NSInteger)modifiedNanoseconds
                 hasChanged:(BOOL)hasChanged
             changedSeconds:(int64_t)changedSeconds
         changedNanoseconds:(NSInteger)changedNanoseconds {
    self = [super init];
    if (self) {
        _path = [path copy];
        _relativeName = [relativeName copy];
        _raw = raw;
        _byteSize = byteSize;
        _contentVersion = contentVersion;
        _pixelWidth = pixelWidth;
        _pixelHeight = pixelHeight;
        _exifOrientation = exifOrientation;
        _device = device;
        _inode = inode;
        _fileType = fileType;
        _hasModified = hasModified;
        _modifiedSeconds = modifiedSeconds;
        _modifiedNanoseconds = modifiedNanoseconds;
        _hasChanged = hasChanged;
        _changedSeconds = changedSeconds;
        _changedNanoseconds = changedNanoseconds;
    }
    return self;
}
@end

@implementation similarityBridgeCaptureTime
- (instancetype)initWithSource:(similarityBridgeTimeSource)source
                          year:(NSInteger)year
                         month:(NSInteger)month
                           day:(NSInteger)day
                          hour:(NSInteger)hour
                        minute:(NSInteger)minute
                        second:(NSInteger)second
                    nanosecond:(NSInteger)nanosecond
                  hasUtcOffset:(BOOL)hasUtcOffset
               utcOffsetMinutes:(NSInteger)utcOffsetMinutes {
    self = [super init];
    if (self) {
        _source = source;
        _year = year;
        _month = month;
        _day = day;
        _hour = hour;
        _minute = minute;
        _second = second;
        _nanosecond = nanosecond;
        _hasUtcOffset = hasUtcOffset;
        _utcOffsetMinutes = utcOffsetMinutes;
    }
    return self;
}
@end

@implementation similarityBridgePhoto
- (instancetype)initWithPhotoId:(NSString *)photoId
                      libraryId:(NSString *)libraryId
                          files:(NSArray<similarityBridgeSourceFile *> *)files
                       captured:(similarityBridgeCaptureTime *)captured {
    self = [super init];
    if (self) {
        _photoId = [photoId copy];
        _libraryId = [libraryId copy];
        _files = [files copy];
        _captured = captured;
    }
    return self;
}
@end

@implementation similarityBridgeRequest
- (instancetype)initWithRequestId:(NSUUID *)requestId
                        libraryId:(NSString *)libraryId
                 manifestRevision:(NSUUID *)manifestRevision
                     rootIdentity:(similarityBridgeRootIdentity *)rootIdentity
                          photos:(NSArray<similarityBridgePhoto *> *)photos
                configIdentifier:(similarityBridgeConfig)configIdentifier {
    self = [super init];
    if (self) {
        _requestId = requestId;
        _libraryId = [libraryId copy];
        _manifestRevision = manifestRevision;
        _rootIdentity = rootIdentity;
        _configIdentifier = configIdentifier;
        // 逐层重建嵌套对象，避免浅拷贝遗留可变引用
        NSMutableArray<similarityBridgePhoto *> *copied = [NSMutableArray arrayWithCapacity:photos.count];
        for (similarityBridgePhoto *photo in photos) {
            if (![photo isKindOfClass:[similarityBridgePhoto class]]) {
                continue;
            }
            NSMutableArray<similarityBridgeSourceFile *> *files = [NSMutableArray arrayWithCapacity:photo.files.count];
            for (similarityBridgeSourceFile *file in photo.files) {
                if (![file isKindOfClass:[similarityBridgeSourceFile class]]) {
                    continue;
                }
                [files addObject:[[similarityBridgeSourceFile alloc] initWithPath:file.path
                                                                    relativeName:file.relativeName
                                                                             raw:file.raw
                                                                        byteSize:file.byteSize
                                                                  contentVersion:file.contentVersion
                                                                     pixelWidth:file.pixelWidth
                                                                    pixelHeight:file.pixelHeight
                                                                 exifOrientation:file.exifOrientation
                                                                         device:file.device
                                                                         inode:file.inode
                                                                       fileType:file.fileType
                                                                    hasModified:file.hasModified
                                                                modifiedSeconds:file.modifiedSeconds
                                                            modifiedNanoseconds:file.modifiedNanoseconds
                                                                     hasChanged:file.hasChanged
                                                                 changedSeconds:file.changedSeconds
                                                             changedNanoseconds:file.changedNanoseconds]];
            }
            [copied addObject:[[similarityBridgePhoto alloc] initWithPhotoId:photo.photoId
                                                                  libraryId:photo.libraryId
                                                                      files:[files copy]
                                                                   captured:photo.captured]];
        }
        _photos = [copied copy];
    }
    return self;
}
@end

@implementation similarityBridgeProgress
- (instancetype)initWithRequestId:(NSUUID *)requestId
                        libraryId:(NSString *)libraryId
                 manifestRevision:(NSUUID *)manifestRevision
                            stage:(similarityBridgeStage)stage
                         sequence:(uint64_t)sequence
                        daysTotal:(uint64_t)daysTotal
                         daysDone:(uint64_t)daysDone
                      photosTotal:(uint64_t)photosTotal
                       photosDone:(uint64_t)photosDone
                       pairsTotal:(uint64_t)pairsTotal
                        pairsDone:(uint64_t)pairsDone
              comparedPairsTotal:(uint64_t)comparedPairsTotal
               comparedPairsDone:(uint64_t)comparedPairsDone
                    skippedPairs:(uint64_t)skippedPairs {
    self = [super init];
    if (self) {
        _requestId = requestId;
        _libraryId = [libraryId copy];
        _manifestRevision = manifestRevision;
        _stage = stage;
        _sequence = sequence;
        _daysTotal = daysTotal;
        _daysDone = daysDone;
        _photosTotal = photosTotal;
        _photosDone = photosDone;
        _pairsTotal = pairsTotal;
        _pairsDone = pairsDone;
        _comparedPairsTotal = comparedPairsTotal;
        _comparedPairsDone = comparedPairsDone;
        _skippedPairs = skippedPairs;
    }
    return self;
}
@end

@implementation similarityBridgePhotoQuality
- (instancetype)initWithExposureGood:(double)exposureGood
                           medianLuma:(double)medianLuma
                           activeCells:(NSInteger)activeCells
                            sharpness:(double)sharpness {
    self = [super init];
    if (self) {
        _exposureGood = exposureGood;
        _medianLuma = medianLuma;
        _activeCells = activeCells;
        _sharpness = sharpness;
    }
    return self;
}
@end

@implementation similarityBridgePhotoSummary
- (instancetype)initWithPhotoId:(NSString *)photoId
                       analyzed:(BOOL)analyzed
                     usedSource:(nullable NSNumber *)usedSource
                    sourceWidth:(NSInteger)sourceWidth
                   sourceHeight:(NSInteger)sourceHeight
                     keypoints:(NSInteger)keypoints
                 weakKeypoints:(NSInteger)weakKeypoints
                        quality:(similarityBridgePhotoQuality *)quality {
    self = [super init];
    if (self) {
        _photoId = [photoId copy];
        _analyzed = analyzed;
        _usedSource = [usedSource copy];
        _sourceWidth = sourceWidth;
        _sourceHeight = sourceHeight;
        _keypoints = keypoints;
        _weakKeypoints = weakKeypoints;
        _quality = quality;
    }
    return self;
}
@end

@implementation similarityBridgePhotoFailure
- (instancetype)initWithPhotoId:(NSString *)photoId reason:(NSString *)reason {
    self = [super init];
    if (self) {
        _photoId = [photoId copy];
        _reason = [reason copy];
    }
    return self;
}
@end

@implementation similarityBridgeGroup
- (instancetype)initWithGroupId:(NSString *)groupId
                        members:(NSArray<NSString *> *)members
                   minPairScore:(double)minPairScore
                   minPairFirst:(NSString *)minPairFirst
                  minPairSecond:(NSString *)minPairSecond {
    self = [super init];
    if (self) {
        _groupId = [groupId copy];
        _members = [members copy];
        _minPairScore = minPairScore;
        _minPairFirst = [minPairFirst copy];
        _minPairSecond = [minPairSecond copy];
    }
    return self;
}
@end

@implementation similarityBridgePairDiagnostic
- (instancetype)initWithFirst:(NSString *)first
                       second:(NSString *)second
                       reason:(similarityBridgePairReason)reason
                      details:(NSString *)details {
    self = [super init];
    if (self) {
        _first = [first copy];
        _second = [second copy];
        _reason = reason;
        _details = [details copy];
    }
    return self;
}
@end

@implementation similarityBridgePairSummary
- (instancetype)initWithTotalPairs:(uint64_t)totalPairs
                     comparedPairs:(uint64_t)comparedPairs
                      skippedPairs:(uint64_t)skippedPairs
            sourceUnavailableCount:(uint64_t)sourceUnavailableCount
                computeFailedCount:(uint64_t)computeFailedCount
                       diagnostics:(NSArray<similarityBridgePairDiagnostic *> *)diagnostics {
    self = [super init];
    if (self) {
        _totalPairs = totalPairs;
        _comparedPairs = comparedPairs;
        _skippedPairs = skippedPairs;
        _sourceUnavailableCount = sourceUnavailableCount;
        _computeFailedCount = computeFailedCount;
        _diagnostics = [diagnostics copy];
    }
    return self;
}
@end

@implementation similarityBridgeDay
- (instancetype)initWithDayKey:(NSString *)dayKey
                 normalMembers:(NSArray<NSString *> *)normalMembers
                 similarGroups:(NSArray<similarityBridgeGroup *> *)similarGroups
                      failures:(NSArray<similarityBridgePhotoFailure *> *)failures
               photoSummaries:(NSArray<similarityBridgePhotoSummary *> *)photoSummaries
             timeFallbackCount:(uint64_t)timeFallbackCount
                   pairSummary:(similarityBridgePairSummary *)pairSummary {
    self = [super init];
    if (self) {
        _dayKey = [dayKey copy];
        _normalMembers = [normalMembers copy];
        _similarGroups = [similarGroups copy];
        _failures = [failures copy];
        _photoSummaries = [photoSummaries copy];
        _timeFallbackCount = timeFallbackCount;
        _pairSummary = pairSummary;
    }
    return self;
}
@end

@implementation similarityBridgeResult
- (instancetype)initWithRequestId:(NSUUID *)requestId
                        libraryId:(NSString *)libraryId
                 manifestRevision:(NSUUID *)manifestRevision
                             days:(NSArray<similarityBridgeDay *> *)days
                  algorithmVersion:(NSString *)algorithmVersion
                featureFingerprint:(NSString *)featureFingerprint
               evidenceFingerprint:(NSString *)evidenceFingerprint
                 configFingerprint:(NSString *)configFingerprint {
    self = [super init];
    if (self) {
        _requestId = requestId;
        _libraryId = [libraryId copy];
        _manifestRevision = manifestRevision;
        _days = [days copy];
        _algorithmVersion = [algorithmVersion copy];
        _featureFingerprint = [featureFingerprint copy];
        _evidenceFingerprint = [evidenceFingerprint copy];
        _configFingerprint = [configFingerprint copy];
    }
    return self;
}
@end

@implementation similarityBridgeInputChange
- (instancetype)initWithRequestId:(NSUUID *)requestId
                        libraryId:(NSString *)libraryId
                 manifestRevision:(NSUUID *)manifestRevision
                     rootIdentity:(similarityBridgeRootIdentity *)rootIdentity
                            scope:(similarityBridgeInputChangeScope)scope
                          photoId:(nullable NSString *)photoId
                     relativeName:(nullable NSString *)relativeName
                   contentVersion:(uint64_t)contentVersion {
    self = [super init];
    if (self) {
        _requestId = requestId;
        _libraryId = [libraryId copy];
        _manifestRevision = manifestRevision;
        _rootIdentity = rootIdentity;
        _scope = scope;
        _photoId = [photoId copy];
        _relativeName = [relativeName copy];
        _contentVersion = contentVersion;
    }
    return self;
}
@end

@implementation similarityBridgePairFailure
- (instancetype)initWithDayKey:(NSString *)dayKey pairSummary:(similarityBridgePairSummary *)pairSummary {
    self = [super init];
    if (self) {
        _dayKey = [dayKey copy];
        _pairSummary = pairSummary;
    }
    return self;
}
@end

#pragma mark - 任务句柄与桥接入口

@implementation similarityBridgeTask {
    std::shared_ptr<taskState> _bridgeState;
}

- (instancetype)initWithBridgeState:(std::shared_ptr<taskState>)state {
    self = [super init];
    if (self) {
        _bridgeState = std::move(state);
    }
    return self;
}

- (std::shared_ptr<taskState>)bridgeState {
    return _bridgeState;
}

- (void)cancel {
    cancelTask(_bridgeState);
}

@end

@implementation similarityBridge

+ (nullable similarityBridgeTask *)startRequest:(similarityBridgeRequest *)request
                                     resources:(id<similarityBridgeResources>)resources
                                 reservationId:(NSUUID *)reservationId
                                      progress:(void (NS_SWIFT_SENDABLE ^)(similarityBridgeProgress *event))progress
                                    completion:(void (NS_SWIFT_SENDABLE ^)(similarityBridgeResult *_Nullable result,
                                                                          NSError *_Nullable error))completion {
    if (request == nil || resources == nil || reservationId == nil || progress == nil || completion == nil ||
        request.requestId == nil || request.manifestRevision == nil || request.rootIdentity == nil) {
        return nil;
    }

    std::shared_ptr<taskState> state;
    try {
        state = std::make_shared<taskState>();
        state->requestId = request.requestId;
        state->manifestRevision = request.manifestRevision;
        state->reservationId = reservationId;
        state->libraryId = toStdString(request.libraryId);
        state->rootIdentity = request.rootIdentity;
        state->resources = resources;
        state->progressBlock = [progress copy];
        state->completionBlock = [completion copy];
        state->input = convertRequest(request, state->markers, state->markerIndex);
        state->changedFlags.assign(state->markers.size(), 0);
    } catch (const std::bad_alloc &) {
        return nil;
    } catch (...) {
        return nil;
    }

    similarityBridgeTask *task = [[similarityBridgeTask alloc] initWithBridgeState:state];
    if (![resources claimAnalysis:reservationId requestId:state->requestId task:task]) {
        return nil;
    }
    schedulePump(resources);
    return task;
}

#if defined(appFlowCheck)

+ (void)observeRequest:(NSUUID *)requestId block:(void (NS_SWIFT_SENDABLE ^)(NSString *, NSString *))block {
    std::lock_guard<std::mutex> lock(checkMutex());
    checkRegistrations()[requestIdText(requestId)].observer = [block copy];
}

+ (void)discardCheckRequest:(NSUUID *)requestId {
    std::lock_guard<std::mutex> lock(checkMutex());
    checkRegistrations().erase(requestIdText(requestId));
}

+ (void)registerCheckRequest:(NSUUID *)requestId outputDirectory:(NSString *)outputDirectory config:(similarityBridgeConfig)config {
    [self registerCheckRequest:requestId outputDirectory:outputDirectory config:config derivation:similarityBridgeCheckDerivationNone];
}

+ (void)registerCheckRequest:(NSUUID *)requestId
            outputDirectory:(NSString *)outputDirectory
                     config:(similarityBridgeConfig)config
                 derivation:(similarityBridgeCheckDerivation)derivation {
    if (requestId == nil) {
        return;
    }
    checkRegistration registration;
    registration.outputDirectory = toStdString(outputDirectory);
    registration.config = config;
    registration.derivation = derivation;
    std::lock_guard<std::mutex> lock(checkMutex());
    checkRegistrations()[requestIdText(requestId)] = registration;
}

#endif

@end
