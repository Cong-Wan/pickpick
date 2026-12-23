// version: 1.0
// author: wilbur
// decription: 原生分析任务与 Swift 资源协调器共用的凭据和执行额度接口

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface similarityBridgeTask : NSObject
- (void)cancel;
@end

typedef NS_ENUM(NSInteger, similarityBridgeResource) {
    batchVerification, imageDecode, rawFullDecode
};

@protocol similarityBridgeResources <NSObject>
- (BOOL)claimAnalysis:(NSUUID *)reservationId requestId:(NSUUID *)requestId
                 task:(similarityBridgeTask *)task;
- (nullable similarityBridgeTask *)takeReadyAnalysis;
- (BOOL)cancelQueuedAnalysis:(NSUUID *)reservationId;
- (BOOL)reserveExecutionBytes:(uint64_t)bytes reservationId:(NSUUID *)reservationId;
- (void)finishAnalysis:(NSUUID *)reservationId;
- (void)finishCallbacks:(NSUUID *)reservationId;
- (nullable NSUUID *)acquireForRequestId:(NSUUID *)requestId
                               resource:(similarityBridgeResource)resource
                              decodeKey:(nullable NSString *)decodeKey
                                  bytes:(uint64_t)bytes;
- (void)cancelWaitsForRequestId:(NSUUID *)requestId;
- (void)releaseLease:(NSUUID *)leaseId;
@end

NS_ASSUME_NONNULL_END
