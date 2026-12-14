//
//  NativeDownloadEngine.mm
//  MusicFree —— 下载引擎 TurboModule 纯桥实现（对齐 Android NativeDownloadEngineModule.kt）
//

#import "NativeDownloadEngine.h"
#import "MFDownloadEngine.h"

#include <cmath>
#include <climits>

namespace {

BOOL isValidHttpUrl(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return NO;
    NSURLComponents *comp = [NSURLComponents componentsWithString:raw];
    if (!comp || !comp.URL) return NO;
    NSString *scheme = comp.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return NO;
    return comp.host.length > 0;
}

BOOL isSafeName(NSString *name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0) return NO;
    if ([name isEqualToString:@"."] || [name isEqualToString:@".."]) return NO;
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (c == '/' || c == '\\' || c < 0x20) return NO;
    }
    return YES;
}

NSDictionary<NSString *, NSString *> *_Nullable parseStringMap(id<NSObject> _Nullable raw, BOOL *outOk) {
    if (!raw || [raw isEqual:[NSNull null]]) {
        *outOk = YES;
        return @{};
    }
    if (![(id)raw isKindOfClass:[NSDictionary class]]) {
        *outOk = NO;
        return nil;
    }
    NSDictionary *dict = (NSDictionary *)raw;
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionaryWithCapacity:dict.count];
    for (id key in dict) {
        id val = dict[key];
        if (![key isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) {
            *outOk = NO;
            return nil;
        }
        out[(NSString *)key] = (NSString *)val;
    }
    *outOk = YES;
    return out;
}

MFDownloadTagsSpec *_Nullable parseTags(const std::optional<JS::NativeDownloadEngine::DownloadTags> &optTags,
                                        BOOL *outOk) {
    if (!optTags.has_value()) {
        *outOk = YES;
        return nil;
    }
    id fieldsRaw = optTags->fields();
    // JS 显式传 tags: null 时 _v 为 NSNull，取属性前需防崩；若整体为空则按无 tags 处理
    if (!fieldsRaw || [fieldsRaw isEqual:[NSNull null]]) {
        *outOk = NO;
        return nil;
    }
    if (![fieldsRaw isKindOfClass:[NSDictionary class]]) {
        *outOk = NO;
        return nil;
    }
    NSDictionary *fieldsDict = (NSDictionary *)fieldsRaw;
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *parsedFields =
        [NSMutableDictionary dictionaryWithCapacity:fieldsDict.count];
    for (id key in fieldsDict) {
        id arrRaw = fieldsDict[key];
        if (![key isKindOfClass:[NSString class]] || ![arrRaw isKindOfClass:[NSArray class]]) {
            *outOk = NO;
            return nil;
        }
        NSArray *arr = (NSArray *)arrRaw;
        NSMutableArray<NSString *> *strList = [NSMutableArray arrayWithCapacity:arr.count];
        for (id item in arr) {
            if (![item isKindOfClass:[NSString class]]) {
                *outOk = NO;
                return nil;
            }
            [strList addObject:(NSString *)item];
        }
        parsedFields[(NSString *)key] = strList;
    }

    BOOL headersOk = NO;
    NSDictionary<NSString *, NSString *> *coverHeaders = parseStringMap(optTags->coverHeaders(), &headersOk);
    if (!headersOk) {
        *outOk = NO;
        return nil;
    }

    NSString *coverUrl = optTags->coverUrl();
    if (coverUrl != nil && ![coverUrl isKindOfClass:[NSString class]]) {
        *outOk = NO;
        return nil;
    }
    *outOk = YES;
    return [[MFDownloadTagsSpec alloc] initWithFields:parsedFields coverUrl:coverUrl coverHeaders:coverHeaders];
}

BOOL parseConflictStrategy(NSString *_Nullable raw, MFConflictStrategy *outStrategy) {
    if (raw == nil || [raw isEqualToString:@"fail"]) {
        *outStrategy = MFConflictStrategyFail;
        return YES;
    }
    if ([raw isEqualToString:@"overwrite"]) {
        *outStrategy = MFConflictStrategyOverwrite;
        return YES;
    }
    if ([raw isEqualToString:@"rename"]) {
        *outStrategy = MFConflictStrategyRename;
        return YES;
    }
    return NO;
}

}  // namespace

@interface NativeDownloadEngine () <MFDownloadEngineListener>
@end

@implementation NativeDownloadEngine {
    dispatch_queue_t _maintenanceQueue;
}

RCT_EXPORT_MODULE()

+ (BOOL)requiresMainQueueSetup {
    return NO;
}

- (instancetype)init {
    if (self = [super init]) {
        _maintenanceQueue = dispatch_queue_create("fun.upup.musicfree.download.maintenance", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)invalidate {
    [[MFDownloadEngine shared] clearListener:self];
}

- (void)dealloc {
    [[MFDownloadEngine shared] clearListener:self];
}

#pragma mark - NativeDownloadEngineSpec

- (void)setup:(JS::NativeDownloadEngine::DownloadSetupOptions &)options
      resolve:(RCTPromiseResolveBlock)resolve
       reject:(RCTPromiseRejectBlock)reject {
    @try {
        [[MFDownloadEngine shared] setListener:self];
        double intervalRaw = options.progressIntervalMs();
        if (std::isfinite(intervalRaw) && intervalRaw > 0) {
            [[MFDownloadEngine shared] setProgressIntervalMs:(long long)intervalRaw];
        }
        resolve(nil);
    } @catch (NSException *e) {
        reject(@"invalidRequest", e.reason ?: @"setup failed", nil);
    }
}

- (void)start:(JS::NativeDownloadEngine::DownloadRequest &)request
      resolve:(RCTPromiseResolveBlock)resolve
       reject:(RCTPromiseRejectBlock)reject {
    @try {
        NSString *taskId = request.taskId();
        NSString *contentKey = request.contentKey();
        NSString *url = request.url();
        NSString *destDir = request.destDir();
        NSString *stagingKey = request.stagingKey();
        NSString *finalName = request.finalName();

        if (![taskId isKindOfClass:[NSString class]] || taskId.length == 0 ||
            ![contentKey isKindOfClass:[NSString class]] || contentKey.length == 0 ||
            ![url isKindOfClass:[NSString class]] || url.length == 0 ||
            ![destDir isKindOfClass:[NSString class]] || destDir.length == 0 ||
            ![stagingKey isKindOfClass:[NSString class]] || stagingKey.length == 0 ||
            ![finalName isKindOfClass:[NSString class]] || finalName.length == 0) {
            reject(@"invalidRequest", @"missing required field", nil);
            return;
        }

        double attemptIdRaw = request.attemptId();
        if (!std::isfinite(attemptIdRaw) || attemptIdRaw < 0.0 ||
            attemptIdRaw > (double)INT_MAX || attemptIdRaw != std::floor(attemptIdRaw)) {
            reject(@"invalidRequest", @"attemptId must be a non-negative integer", nil);
            return;
        }
        int attemptId = (int)attemptIdRaw;

        if (!isValidHttpUrl(url)) {
            reject(@"invalidRequest", @"url must be a valid http(s) url", nil);
            return;
        }
        if (![destDir hasPrefix:@"/"]) {
            reject(@"invalidRequest", @"destDir must be absolute", nil);
            return;
        }
        if (!isSafeName(taskId) || !isSafeName(stagingKey) || !isSafeName(finalName)) {
            reject(@"invalidRequest", @"unsafe file name", nil);
            return;
        }

        BOOL headersOk = NO;
        NSDictionary<NSString *, NSString *> *headers = parseStringMap(request.headers(), &headersOk);
        if (!headersOk) {
            reject(@"invalidRequest", @"header must be string", nil);
            return;
        }

        BOOL tagsOk = NO;
        MFDownloadTagsSpec *tags = parseTags(request.tags(), &tagsOk);
        if (!tagsOk) {
            reject(@"invalidRequest", @"invalid tags payload", nil);
            return;
        }

        MFConflictStrategy strategy = MFConflictStrategyFail;
        if (!parseConflictStrategy(request.conflictStrategy(), &strategy)) {
            reject(@"invalidRequest", @"invalid conflictStrategy", nil);
            return;
        }

        long long existingBytes = 0;
        MFDownloadStartStatus status = [[MFDownloadEngine shared] startWithTaskId:taskId
                                                                        attemptId:attemptId
                                                                       contentKey:contentKey
                                                                              url:url
                                                                          headers:headers
                                                                          destDir:destDir
                                                                       stagingKey:stagingKey
                                                                        finalName:finalName
                                                                             tags:tags
                                                                 conflictStrategy:strategy
                                                                 existingBytesOut:&existingBytes];
        switch (status) {
            case MFDownloadStartStatusOk:
                resolve(@{
                    @"taskId" : taskId,
                    @"attemptId" : @(attemptId),
                    @"existingBytes" : @((double)existingBytes),
                });
                return;
            case MFDownloadStartStatusAlreadyActive:
                reject(@"invalidRequest", @"task already active", nil);
                return;
            case MFDownloadStartStatusCapacity:
                reject(@"capacity", @"too many active downloads", nil);
                return;
        }
    } @catch (NSException *e) {
        reject(@"invalidRequest", e.reason ?: @"bad request", nil);
    }
}

- (void)pause:(NSString *)taskId
      resolve:(RCTPromiseResolveBlock)resolve
       reject:(RCTPromiseRejectBlock)reject {
    if ([taskId isKindOfClass:[NSString class]] && taskId.length > 0) {
        [[MFDownloadEngine shared] pauseTaskId:taskId];
    }
    resolve(nil);
}

- (void)cancel:(NSString *)taskId
       resolve:(RCTPromiseResolveBlock)resolve
        reject:(RCTPromiseRejectBlock)reject {
    if ([taskId isKindOfClass:[NSString class]] && taskId.length > 0) {
        [[MFDownloadEngine shared] cancelTaskId:taskId];
    }
    resolve(nil);
}

- (void)getActiveTasks:(RCTPromiseResolveBlock)resolve
                reject:(RCTPromiseRejectBlock)reject {
    NSArray<MFActiveDownloadSnapshot *> *rows = [[MFDownloadEngine shared] snapshotActive];
    NSMutableArray<NSDictionary<NSString *, id> *> *arr = [NSMutableArray arrayWithCapacity:rows.count];
    for (MFActiveDownloadSnapshot *row in rows) {
        [arr addObject:[row toDictionary]];
    }
    resolve(arr);
}

- (void)getUnackedCompletions:(RCTPromiseResolveBlock)resolve
                       reject:(RCTPromiseRejectBlock)reject {
    NSArray<MFCompletionReceipt *> *receipts = [[MFDownloadEngine shared] unackedReceipts];
    NSMutableArray<NSDictionary<NSString *, id> *> *arr = [NSMutableArray arrayWithCapacity:receipts.count];
    for (MFCompletionReceipt *r in receipts) {
        [arr addObject:[r toDictionary]];
    }
    resolve(arr);
}

- (void)ackCompletion:(NSString *)taskId {
    if ([taskId isKindOfClass:[NSString class]] && taskId.length > 0) {
        [[MFDownloadEngine shared] ackCompletion:taskId];
    }
}

- (void)setNotificationContext:(JS::NativeDownloadEngine::NotificationContext &)context {
    // iOS 无 Android 前台常驻下载通知栏服务；活动下载期间通过 beginBackgroundTask 保活并在到期前优雅暂停
    (void)context;
}

- (void)cleanupOrphans:(NSString *)downloadRoot
       liveStagingKeys:(NSArray *)liveStagingKeys
               resolve:(RCTPromiseResolveBlock)resolve
                reject:(RCTPromiseRejectBlock)reject {
    if (![downloadRoot isKindOfClass:[NSString class]] || ![downloadRoot hasPrefix:@"/"]) {
        reject(@"invalidRequest", @"downloadRoot must be absolute", nil);
        return;
    }
    NSMutableSet<NSString *> *keys = [NSMutableSet setWithCapacity:liveStagingKeys.count];
    for (id item in liveStagingKeys) {
        if ([item isKindOfClass:[NSString class]]) {
            [keys addObject:(NSString *)item];
        }
    }
    NSString *rootCopy = [downloadRoot copy];
    NSSet<NSString *> *keysCopy = [keys copy];
    dispatch_async(_maintenanceQueue, ^{
        int unresolved = 1;
        @try {
            unresolved = [[MFDownloadEngine shared] cleanupOrphansInRoot:rootCopy liveStagingKeys:keysCopy];
        } @catch (NSException *) {
            unresolved = 1;
        }
        resolve(@((double)unresolved));
    });
}

#pragma mark - MFDownloadEngineListener

- (void)onBeginWithTaskId:(NSString *)taskId
                attemptId:(int)attemptId
              disposition:(NSString *)disposition
               totalBytes:(long long)totalBytes {
    [self emitOnBegin:@{
        @"taskId" : taskId,
        @"attemptId" : @(attemptId),
        @"disposition" : disposition,
        @"totalBytes" : @((double)totalBytes),
    }];
}

- (void)onProgressWithTaskId:(NSString *)taskId
                   attemptId:(int)attemptId
             downloadedBytes:(long long)downloadedBytes
                  totalBytes:(long long)totalBytes {
    [self emitOnProgress:@{
        @"taskId" : taskId,
        @"attemptId" : @(attemptId),
        @"downloadedBytes" : @((double)downloadedBytes),
        @"totalBytes" : @((double)totalBytes),
    }];
}

- (void)onFinalizingWithTaskId:(NSString *)taskId attemptId:(int)attemptId {
    [self emitOnFinalizing:@{
        @"taskId" : taskId,
        @"attemptId" : @(attemptId),
    }];
}

- (void)onCompleteWithTaskId:(NSString *)taskId
                   attemptId:(int)attemptId
                  contentKey:(NSString *)contentKey
                        path:(NSString *)path
                   extension:(NSString *)extension
                   sizeBytes:(long long)sizeBytes
                    taggedOk:(BOOL)taggedOk {
    [self emitOnComplete:@{
        @"taskId" : taskId,
        @"attemptId" : @(attemptId),
        @"contentKey" : contentKey,
        @"path" : path,
        @"extension" : extension,
        @"sizeBytes" : @((double)sizeBytes),
        @"taggedOk" : @(taggedOk),
    }];
}

- (void)onErrorWithTaskId:(NSString *)taskId
                attemptId:(int)attemptId
                     code:(NSString *)code
                    phase:(NSString *)phase
               httpStatus:(int)httpStatus
                retryable:(BOOL)retryable
          partialRetained:(BOOL)partialRetained
                  message:(NSString *)message {
    [self emitOnError:@{
        @"taskId" : taskId,
        @"attemptId" : @(attemptId),
        @"code" : code,
        @"phase" : phase,
        @"httpStatus" : @(httpStatus),
        @"retryable" : @(retryable),
        @"partialRetained" : @(partialRetained),
        @"message" : message,
    }];
}

- (void)onCanceledWithTaskId:(NSString *)taskId attemptId:(int)attemptId {
    [self emitOnCanceled:@{
        @"taskId" : taskId,
        @"attemptId" : @(attemptId),
    }];
}

- (void)onPausedWithTaskId:(NSString *)taskId attemptId:(int)attemptId {
    [self emitOnPaused:@{
        @"taskId" : taskId,
        @"attemptId" : @(attemptId),
    }];
}

#pragma mark - TurboModule

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params {
    return std::make_shared<facebook::react::NativeDownloadEngineSpecJSI>(params);
}

@end
