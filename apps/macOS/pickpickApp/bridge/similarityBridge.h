// version: 1.2
// author: wilbur
// decription: pickpick 与 similarityCore 的 Objective-C++ 桥接：不可变输入输出 DTO、任务句柄、限频进度与唯一终态

#import <Foundation/Foundation.h>

#import "similarityResources.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const similarityBridgeErrorDomain;

FOUNDATION_EXPORT NSString *const similarityBridgeInputChangesKey;

FOUNDATION_EXPORT NSString *const similarityBridgePairFailuresKey;

FOUNDATION_EXPORT NSString *const similarityBridgePeakEstimateKey;

typedef NS_ENUM(NSInteger, similarityBridgeErrorCode) {
    similarityBridgeErrorCancelled = 1,
    similarityBridgeErrorInvalidInput = 2,
    similarityBridgeErrorInputChanged = 3,
    similarityBridgeErrorResourceUnavailable = 4,
    similarityBridgeErrorComputationFailed = 5,
    similarityBridgeErrorInvalidResult = 6,
};

typedef NS_ENUM(NSInteger, similarityBridgeSourceKind) {
    similarityBridgeSourceKindJpeg = 0,
    similarityBridgeSourceKindRawPreview = 1,
    similarityBridgeSourceKindRawDecode = 2,
};

typedef NS_ENUM(NSInteger, similarityBridgeTimeSource) {
    similarityBridgeTimeSourceRawCapture = 0,
    similarityBridgeTimeSourceJpegCapture = 1,
    similarityBridgeTimeSourceOtherMetadata = 2,
    similarityBridgeTimeSourceFileModified = 3,
    similarityBridgeTimeSourceMissing = 4,
};

typedef NS_ENUM(NSInteger, similarityBridgeConfig) {
    similarityBridgeConfigCoreDefault = 0,
    similarityBridgeConfigJpegOnly = 1,
    similarityBridgeConfigRawPreviewOnly = 2,
    similarityBridgeConfigRawDecodeOnly = 3,
    similarityBridgeConfigRawHighMinimum = 4,
    similarityBridgeConfigEmptySourceOrder = 5,
};

typedef NS_ENUM(NSInteger, similarityBridgeStage) {
    similarityBridgeStageAnalysis = 0,
};

typedef NS_ENUM(NSInteger, similarityBridgeInputChangeScope) {
    similarityBridgeInputChangeScopeSource = 0,
    similarityBridgeInputChangeScopeRoot = 1,
};

typedef NS_ENUM(NSInteger, similarityBridgePairReason) {
    similarityBridgePairReasonSourceUnavailable = 0,
    similarityBridgePairReasonComputeFailed = 1,
};

#pragma mark - 输入

@interface similarityBridgeRootIdentity : NSObject
@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly) uint64_t device;
@property (nonatomic, readonly) uint64_t inode;
- (instancetype)initWithPath:(NSString *)path
                      device:(uint64_t)device
                      inode:(uint64_t)inode NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgeSourceFile : NSObject
@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly, copy) NSString *relativeName;
@property (nonatomic, readonly) BOOL raw;
@property (nonatomic, readonly) uint64_t byteSize;
@property (nonatomic, readonly) uint64_t contentVersion;
@property (nonatomic, readonly) NSInteger pixelWidth;
@property (nonatomic, readonly) NSInteger pixelHeight;
@property (nonatomic, readonly) NSInteger exifOrientation;
@property (nonatomic, readonly) uint64_t device;
@property (nonatomic, readonly) uint64_t inode;
@property (nonatomic, readonly) uint32_t fileType;
@property (nonatomic, readonly) BOOL hasModified;
@property (nonatomic, readonly) int64_t modifiedSeconds;
@property (nonatomic, readonly) NSInteger modifiedNanoseconds;
@property (nonatomic, readonly) BOOL hasChanged;
@property (nonatomic, readonly) int64_t changedSeconds;
@property (nonatomic, readonly) NSInteger changedNanoseconds;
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
         changedNanoseconds:(NSInteger)changedNanoseconds NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgeCaptureTime : NSObject
@property (nonatomic, readonly) similarityBridgeTimeSource source;
@property (nonatomic, readonly) NSInteger year;
@property (nonatomic, readonly) NSInteger month;
@property (nonatomic, readonly) NSInteger day;
@property (nonatomic, readonly) NSInteger hour;
@property (nonatomic, readonly) NSInteger minute;
@property (nonatomic, readonly) NSInteger second;
@property (nonatomic, readonly) NSInteger nanosecond;
@property (nonatomic, readonly) BOOL hasUtcOffset;
@property (nonatomic, readonly) NSInteger utcOffsetMinutes;
- (instancetype)initWithSource:(similarityBridgeTimeSource)source
                          year:(NSInteger)year
                         month:(NSInteger)month
                           day:(NSInteger)day
                          hour:(NSInteger)hour
                        minute:(NSInteger)minute
                        second:(NSInteger)second
                    nanosecond:(NSInteger)nanosecond
                  hasUtcOffset:(BOOL)hasUtcOffset
               utcOffsetMinutes:(NSInteger)utcOffsetMinutes NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgePhoto : NSObject
@property (nonatomic, readonly, copy) NSString *photoId;
@property (nonatomic, readonly, copy) NSString *libraryId;
@property (nonatomic, readonly, copy) NSArray<similarityBridgeSourceFile *> *files;
@property (nonatomic, readonly, strong) similarityBridgeCaptureTime *captured;
- (instancetype)initWithPhotoId:(NSString *)photoId
                      libraryId:(NSString *)libraryId
                          files:(NSArray<similarityBridgeSourceFile *> *)files
                       captured:(similarityBridgeCaptureTime *)captured NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgeRequest : NSObject
@property (nonatomic, readonly, strong) NSUUID *requestId;
@property (nonatomic, readonly, copy) NSString *libraryId;
@property (nonatomic, readonly, strong) NSUUID *manifestRevision;
@property (nonatomic, readonly, strong) similarityBridgeRootIdentity *rootIdentity;
@property (nonatomic, readonly, copy) NSArray<similarityBridgePhoto *> *photos;
@property (nonatomic, readonly) similarityBridgeConfig configIdentifier;
- (instancetype)initWithRequestId:(NSUUID *)requestId
                        libraryId:(NSString *)libraryId
                 manifestRevision:(NSUUID *)manifestRevision
                     rootIdentity:(similarityBridgeRootIdentity *)rootIdentity
                          photos:(NSArray<similarityBridgePhoto *> *)photos
                configIdentifier:(similarityBridgeConfig)configIdentifier
    NS_DESIGNATED_INITIALIZER
    NS_SWIFT_NAME(init(requestId:libraryId:manifestRevision:rootIdentity:photos:configIdentifier:));
- (instancetype)init NS_UNAVAILABLE;
@end

#pragma mark - 进度

@interface similarityBridgeProgress : NSObject
@property (nonatomic, readonly, strong) NSUUID *requestId;
@property (nonatomic, readonly, copy) NSString *libraryId;
@property (nonatomic, readonly, strong) NSUUID *manifestRevision;
@property (nonatomic, readonly) similarityBridgeStage stage;
@property (nonatomic, readonly) uint64_t sequence;
@property (nonatomic, readonly) uint64_t daysTotal;
@property (nonatomic, readonly) uint64_t daysDone;
@property (nonatomic, readonly) uint64_t photosTotal;
@property (nonatomic, readonly) uint64_t photosDone;
@property (nonatomic, readonly) uint64_t pairsTotal;
@property (nonatomic, readonly) uint64_t pairsDone;
@property (nonatomic, readonly) uint64_t comparedPairsTotal;
@property (nonatomic, readonly) uint64_t comparedPairsDone;
@property (nonatomic, readonly) uint64_t skippedPairs;
- (instancetype)init NS_UNAVAILABLE;
@end

#pragma mark - 结果

@interface similarityBridgePhotoQuality : NSObject
@property (nonatomic, readonly) double exposureGood;
@property (nonatomic, readonly) double medianLuma;
@property (nonatomic, readonly) NSInteger activeCells;
@property (nonatomic, readonly) double sharpness;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgePhotoSummary : NSObject
@property (nonatomic, readonly, copy) NSString *photoId;
@property (nonatomic, readonly) BOOL analyzed;
@property (nonatomic, readonly, copy, nullable) NSNumber *usedSource;
@property (nonatomic, readonly) NSInteger sourceWidth;
@property (nonatomic, readonly) NSInteger sourceHeight;
@property (nonatomic, readonly) NSInteger keypoints;
@property (nonatomic, readonly) NSInteger weakKeypoints;
@property (nonatomic, readonly, strong) similarityBridgePhotoQuality *quality;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgePhotoFailure : NSObject
@property (nonatomic, readonly, copy) NSString *photoId;
@property (nonatomic, readonly, copy) NSString *reason;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgeGroup : NSObject
@property (nonatomic, readonly, copy) NSString *groupId;
@property (nonatomic, readonly, copy) NSArray<NSString *> *members;
@property (nonatomic, readonly) double minPairScore;
@property (nonatomic, readonly, copy) NSString *minPairFirst;
@property (nonatomic, readonly, copy) NSString *minPairSecond;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgePairDiagnostic : NSObject
@property (nonatomic, readonly, copy) NSString *first;
@property (nonatomic, readonly, copy) NSString *second;
@property (nonatomic, readonly) similarityBridgePairReason reason;
@property (nonatomic, readonly, copy) NSString *details;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgePairSummary : NSObject
@property (nonatomic, readonly) uint64_t totalPairs;
@property (nonatomic, readonly) uint64_t comparedPairs;
@property (nonatomic, readonly) uint64_t skippedPairs;
@property (nonatomic, readonly) uint64_t sourceUnavailableCount;
@property (nonatomic, readonly) uint64_t computeFailedCount;
@property (nonatomic, readonly, copy) NSArray<similarityBridgePairDiagnostic *> *diagnostics;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgeDay : NSObject
@property (nonatomic, readonly, copy) NSString *dayKey;
@property (nonatomic, readonly, copy) NSArray<NSString *> *normalMembers;
@property (nonatomic, readonly, copy) NSArray<similarityBridgeGroup *> *similarGroups;
@property (nonatomic, readonly, copy) NSArray<similarityBridgePhotoFailure *> *failures;
@property (nonatomic, readonly, copy) NSArray<similarityBridgePhotoSummary *> *photoSummaries;
@property (nonatomic, readonly) uint64_t timeFallbackCount;
@property (nonatomic, readonly, strong) similarityBridgePairSummary *pairSummary;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgeResult : NSObject
@property (nonatomic, readonly, strong) NSUUID *requestId;
@property (nonatomic, readonly, copy) NSString *libraryId;
@property (nonatomic, readonly, strong) NSUUID *manifestRevision;
@property (nonatomic, readonly, copy) NSArray<similarityBridgeDay *> *days;
@property (nonatomic, readonly, copy) NSString *algorithmVersion;
@property (nonatomic, readonly, copy) NSString *featureFingerprint;
@property (nonatomic, readonly, copy) NSString *evidenceFingerprint;
@property (nonatomic, readonly, copy) NSString *configFingerprint;
- (instancetype)init NS_UNAVAILABLE;
@end

#pragma mark - 错误明细

@interface similarityBridgeInputChange : NSObject
@property (nonatomic, readonly, strong) NSUUID *requestId;
@property (nonatomic, readonly, copy) NSString *libraryId;
@property (nonatomic, readonly, strong) NSUUID *manifestRevision;
@property (nonatomic, readonly, strong) similarityBridgeRootIdentity *rootIdentity;
@property (nonatomic, readonly) similarityBridgeInputChangeScope scope;
@property (nonatomic, readonly, copy, nullable) NSString *photoId;
@property (nonatomic, readonly, copy, nullable) NSString *relativeName;
@property (nonatomic, readonly) uint64_t contentVersion;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface similarityBridgePairFailure : NSObject
@property (nonatomic, readonly, copy) NSString *dayKey;
@property (nonatomic, readonly, strong) similarityBridgePairSummary *pairSummary;
- (instancetype)init NS_UNAVAILABLE;
@end

#pragma mark - 桥接

@interface similarityBridge : NSObject
+ (nullable similarityBridgeTask *)startRequest:(similarityBridgeRequest *)request
                                     resources:(id<similarityBridgeResources>)resources
                                 reservationId:(NSUUID *)reservationId
                                      progress:(void (NS_SWIFT_SENDABLE ^)(similarityBridgeProgress *event))progress
                                    completion:(void (NS_SWIFT_SENDABLE ^)(similarityBridgeResult * _Nullable result,
                                                                          NSError * _Nullable error))completion
    NS_SWIFT_DISABLE_ASYNC
    NS_SWIFT_NAME(start(request:resources:reservationId:progress:completion:));
@end

#if defined(appFlowCheck)
typedef NS_ENUM(NSInteger, similarityBridgeCheckDerivation) {
    similarityBridgeCheckDerivationNone = 0,
    similarityBridgeCheckDerivationScoreOneUlp = 1,
    similarityBridgeCheckDerivationScoreBeyondUlp = 2,
    similarityBridgeCheckDerivationScoreNegative = 3,
    similarityBridgeCheckDerivationScoreNonFinite = 4,
    similarityBridgeCheckDerivationGroupVerdictDifferent = 5,
    similarityBridgeCheckDerivationMinScoreOnly = 6,
    similarityBridgeCheckDerivationMinPairOnly = 7,
    similarityBridgeCheckDerivationEvidenceFingerprint = 8,
    similarityBridgeCheckDerivationComputeFailed = 9,
    similarityBridgeCheckDerivationRefetchFailure = 10,
    similarityBridgeCheckDerivationSummaryOrder = 11,
    similarityBridgeCheckDerivationFallbackCount = 12,
    similarityBridgeCheckDerivationPairCount = 13,
    similarityBridgeCheckDerivationUnavailableWithoutFailure = 14,
    similarityBridgeCheckDerivationScoreInfinite = 15,
};

@interface similarityBridge (checks)
+ (void)discardCheckRequest:(NSUUID *)requestId;
+ (void)observeRequest:(NSUUID *)requestId
                 block:(void (NS_SWIFT_SENDABLE ^)(NSString *stage, NSString *path))block
    NS_SWIFT_NAME(observe(requestId:block:));
+ (void)registerCheckRequest:(NSUUID *)requestId
            outputDirectory:(NSString *)outputDirectory
                     config:(similarityBridgeConfig)config;
+ (void)registerCheckRequest:(NSUUID *)requestId
            outputDirectory:(NSString *)outputDirectory
                     config:(similarityBridgeConfig)config
                 derivation:(similarityBridgeCheckDerivation)derivation;
@end
#endif

NS_ASSUME_NONNULL_END
