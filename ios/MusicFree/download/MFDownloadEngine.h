//
//  MFDownloadEngine.h
//  MusicFree —— iOS 原生下载引擎（对齐 Android DownloadEngine.kt）
//

#import <Foundation/Foundation.h>
#import "MFReceiptStore.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MFConflictStrategy) {
    MFConflictStrategyFail = 0,
    MFConflictStrategyOverwrite = 1,
    MFConflictStrategyRename = 2,
};

typedef NS_ENUM(NSInteger, MFDownloadStartStatus) {
    MFDownloadStartStatusOk = 0,
    MFDownloadStartStatusAlreadyActive = 1,
    MFDownloadStartStatusCapacity = 2,
};

@interface MFDownloadTagsSpec : NSObject
@property(nonatomic, copy, readonly) NSDictionary<NSString *, NSArray<NSString *> *> *fields;
@property(nonatomic, copy, nullable, readonly) NSString *coverUrl;
@property(nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *coverHeaders;

- (instancetype)initWithFields:(NSDictionary<NSString *, NSArray<NSString *> *> *)fields
                      coverUrl:(nullable NSString *)coverUrl
                  coverHeaders:(NSDictionary<NSString *, NSString *> *)coverHeaders;
@end

@interface MFActiveDownloadSnapshot : NSObject
@property(nonatomic, copy, readonly) NSString *taskId;
@property(nonatomic, assign, readonly) int attemptId;
@property(nonatomic, copy, readonly) NSString *state;
@property(nonatomic, assign, readonly) long long downloadedBytes;
@property(nonatomic, assign, readonly) long long totalBytes;

- (instancetype)initWithTaskId:(NSString *)taskId
                     attemptId:(int)attemptId
                         state:(NSString *)state
               downloadedBytes:(long long)downloadedBytes
                    totalBytes:(long long)totalBytes;
- (NSDictionary<NSString *, id> *)toDictionary;
@end

@protocol MFDownloadEngineListener <NSObject>
- (void)onBeginWithTaskId:(NSString *)taskId
                attemptId:(int)attemptId
              disposition:(NSString *)disposition
               totalBytes:(long long)totalBytes;
- (void)onProgressWithTaskId:(NSString *)taskId
                   attemptId:(int)attemptId
             downloadedBytes:(long long)downloadedBytes
                  totalBytes:(long long)totalBytes;
- (void)onFinalizingWithTaskId:(NSString *)taskId attemptId:(int)attemptId;
- (void)onCompleteWithTaskId:(NSString *)taskId
                   attemptId:(int)attemptId
                  contentKey:(NSString *)contentKey
                        path:(NSString *)path
                   extension:(NSString *)extension
                   sizeBytes:(long long)sizeBytes
                    taggedOk:(BOOL)taggedOk;
- (void)onErrorWithTaskId:(NSString *)taskId
                attemptId:(int)attemptId
                     code:(NSString *)code
                    phase:(NSString *)phase
               httpStatus:(int)httpStatus
                retryable:(BOOL)retryable
          partialRetained:(BOOL)partialRetained
                  message:(NSString *)message;
- (void)onCanceledWithTaskId:(NSString *)taskId attemptId:(int)attemptId;
- (void)onPausedWithTaskId:(NSString *)taskId attemptId:(int)attemptId;
@end

@interface MFDownloadEngine : NSObject

+ (instancetype)shared;

- (void)setListener:(nullable id<MFDownloadEngineListener>)listener;
- (void)clearListener:(id<MFDownloadEngineListener>)listener;
- (void)setProgressIntervalMs:(long long)ms;

- (MFDownloadStartStatus)startWithTaskId:(NSString *)taskId
                               attemptId:(int)attemptId
                              contentKey:(NSString *)contentKey
                                     url:(NSString *)url
                                 headers:(NSDictionary<NSString *, NSString *> *)headers
                                 destDir:(NSString *)destDir
                              stagingKey:(NSString *)stagingKey
                               finalName:(NSString *)finalName
                                    tags:(nullable MFDownloadTagsSpec *)tags
                        conflictStrategy:(MFConflictStrategy)conflictStrategy
                        existingBytesOut:(long long *)existingBytesOut;

- (void)pauseTaskId:(NSString *)taskId;
- (void)cancelTaskId:(NSString *)taskId;

- (NSArray<MFActiveDownloadSnapshot *> *)snapshotActive;
- (NSArray<MFCompletionReceipt *> *)unackedReceipts;
- (void)ackCompletion:(NSString *)taskId;
- (int)cleanupOrphansInRoot:(NSString *)downloadRoot liveStagingKeys:(NSSet<NSString *> *)liveStagingKeys;

@end

NS_ASSUME_NONNULL_END
