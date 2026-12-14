//
//  MFDownloadEngine.mm
//  MusicFree —— iOS 原生下载引擎实现（流式断点续传 + 容器嗅探 + 冲突策略发布 + TagLib 标签封面内嵌 + 后台保活）
//

#import "MFDownloadEngine.h"
#import "MFContainerSniffer.h"

#import <UIKit/UIKit.h>

#include <TagLibEngine/TagEngine.h>

#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <atomic>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace tags = musicfree::tags;

namespace {

constexpr NSUInteger kMaxActive = 64;
constexpr NSInteger kMaxConcurrentPerHost = 6;
constexpr long kFinalizeConcurrency = 4;
constexpr NSUInteger kCoverMaxBytes = 2U * 1024U * 1024U;
constexpr int kMaxRenameSuffix = 9999;

typedef NS_ENUM(NSInteger, MFPhase) {
    MFPhaseActive = 0,
    MFPhasePausing = 1,
    MFPhasePaused = 2,
    MFPhaseFinalizing = 3,
    MFPhaseDone = 4,
};

typedef NS_ENUM(NSInteger, MFOutcomeKind) {
    MFOutcomeNone = 0,
    MFOutcomeCompleted = 1,
    MFOutcomeFailed = 2,
    MFOutcomeCanceled = 3,
};

typedef NS_ENUM(NSInteger, MFMoveResult) {
    MFMoveResultSuccess = 0,
    MFMoveResultTargetExists = 1,
    MFMoveResultIoError = 2,
};

struct MFContentRange {
    long long start = 0;
    long long end = 0;
    bool hasTotal = false;
    long long total = -1;
};

struct MFErrorClass {
    NSString *code = @"unknown";
    BOOL retryable = NO;
};

uint64_t monotonicNowMs() {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL;
}

long long fileLengthAtPath(NSString *path) {
    if (path.length == 0) return 0;
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return 0;
    return st.st_size > 0 ? (long long)st.st_size : 0;
}

BOOL unlinkQuietly(NSString *path) {
    if (path.length == 0) return YES;
    if (unlink(path.fileSystemRepresentation) == 0) return YES;
    return errno == ENOENT;
}

bool fsyncPath(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    bool ok = (fsync(fd) == 0);
    close(fd);
    return ok;
}

NSString *siblingTempPath(NSString *target, NSString *tag) {
    NSString *name = [NSString stringWithFormat:@".%@.%@.%llu.tmp",
                                                target.lastPathComponent,
                                                tag,
                                                clock_gettime_nsec_np(CLOCK_UPTIME_RAW)];
    return [target.stringByDeletingLastPathComponent stringByAppendingPathComponent:name];
}

std::string utf8FromString(NSString *s) {
    const char *c = s.UTF8String;
    return c ? std::string(c) : std::string();
}

BOOL isEngineOwnedHeader(NSString *key) {
    NSString *lower = key.lowercaseString;
    return [lower isEqualToString:@"range"] || [lower isEqualToString:@"accept-encoding"];
}

NSDictionary<NSString *, NSString *> *sanitizeHeaders(NSDictionary<NSString *, NSString *> *headers) {
    if (headers.count == 0) return @{};
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionaryWithCapacity:headers.count];
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *) {
        if (!isEngineOwnedHeader(k)) {
            out[k] = v;
        }
    }];
    return [out copy];
}

BOOL hasExplicitCookieHeader(NSDictionary<NSString *, NSString *> *headers) {
    for (NSString *k in headers) {
        if ([k caseInsensitiveCompare:@"Cookie"] == NSOrderedSame) return YES;
    }
    return NO;
}

BOOL isValidHttpUrl(NSString *raw) {
    if (raw.length == 0) return NO;
    NSURLComponents *comp = [NSURLComponents componentsWithString:raw];
    if (!comp || !comp.URL) return NO;
    NSString *scheme = comp.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return NO;
    return comp.host.length > 0;
}

BOOL isRetryableHttp(int status) {
    return status == 408 || status == 429 || (status >= 500 && status <= 599);
}

MFErrorClass classifyErrno(int err) {
    switch (err) {
        case ENOSPC:
            return {@"diskFull", NO};
        case EACCES:
        case EPERM:
        case EROFS:
            return {@"permission", NO};
        default:
            return {@"io", NO};
    }
}

MFErrorClass classifyNSError(NSError *error) {
    NSError *cur = error;
    while (cur != nil) {
        if ([cur.domain isEqualToString:NSPOSIXErrorDomain]) {
            return classifyErrno((int)cur.code);
        }
        if ([cur.domain isEqualToString:NSCocoaErrorDomain]) {
            if (cur.code == NSFileWriteOutOfSpaceError) return {@"diskFull", NO};
            if (cur.code == NSFileWriteNoPermissionError || cur.code == NSFileReadNoPermissionError ||
                cur.code == NSFileWriteVolumeReadOnlyError) {
                return {@"permission", NO};
            }
        }
        if ([cur.domain isEqualToString:NSURLErrorDomain]) {
            switch (cur.code) {
                case NSURLErrorBadURL:
                case NSURLErrorUnsupportedURL:
                case NSURLErrorAppTransportSecurityRequiresSecureConnection:
                case NSURLErrorSecureConnectionFailed:
                case NSURLErrorServerCertificateHasBadDate:
                case NSURLErrorServerCertificateUntrusted:
                case NSURLErrorServerCertificateHasUnknownRoot:
                case NSURLErrorServerCertificateNotYetValid:
                case NSURLErrorClientCertificateRejected:
                case NSURLErrorClientCertificateRequired:
                    return {@"network", NO};
                default:
                    return {@"network", YES};
            }
        }
        id underlying = cur.userInfo[NSUnderlyingErrorKey];
        cur = [underlying isKindOfClass:[NSError class]] ? (NSError *)underlying : nil;
    }
    return {@"unknown", NO};
}

NSString *safeErrorMessage(NSError *error) {
    if (!error) return @"unknown";
    return [NSString stringWithFormat:@"%@:%ld", error.domain ?: @"error", (long)error.code];
}

bool parseNonNegInt64(NSString *raw, long long *out) {
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (s.length == 0) return false;
    long long acc = 0;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return false;
        int digit = (int)(c - '0');
        if (acc > (LLONG_MAX - digit) / 10) return false;
        acc = acc * 10 + digit;
    }
    *out = acc;
    return true;
}

/// 严格解析 `bytes start-end/total`（要求 start<=end，且 total 已知时 end<total）
bool parseContentRange(NSString *header, MFContentRange *out) {
    if (header.length == 0) return false;
    NSString *spec = [header stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (spec.length < 5 || [[spec substringToIndex:5] caseInsensitiveCompare:@"bytes"] != NSOrderedSame) {
        return false;
    }
    NSString *body = [[spec substringFromIndex:5]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSRange slash = [body rangeOfString:@"/"];
    if (slash.location == NSNotFound) return false;
    NSString *rangePart = [body substringToIndex:slash.location];
    NSString *totalPart = [[body substringFromIndex:slash.location + 1]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSRange dash = [rangePart rangeOfString:@"-"];
    if (dash.location == NSNotFound) return false;

    long long start = 0, end = 0;
    if (!parseNonNegInt64([rangePart substringToIndex:dash.location], &start)) return false;
    if (!parseNonNegInt64([rangePart substringFromIndex:dash.location + 1], &end)) return false;
    if (start > end) return false;

    out->start = start;
    out->end = end;
    if ([totalPart isEqualToString:@"*"]) {
        out->hasTotal = false;
        out->total = -1;
    } else {
        long long total = 0;
        if (!parseNonNegInt64(totalPart, &total) || end >= total) return false;
        out->hasTotal = true;
        out->total = total;
    }
    return true;
}

/// 解析 416 `bytes */total`
bool parseUnsatisfiedRangeTotal(NSString *header, long long *outTotal) {
    if (header.length == 0) return false;
    NSString *spec = [header stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (spec.length < 5 || [[spec substringToIndex:5] caseInsensitiveCompare:@"bytes"] != NSOrderedSame) {
        return false;
    }
    NSString *body = [[spec substringFromIndex:5]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSRange slash = [body rangeOfString:@"/"];
    if (slash.location == NSNotFound) return false;
    NSString *rangePart = [[body substringToIndex:slash.location]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (![rangePart isEqualToString:@"*"]) return false;
    return parseNonNegInt64([body substringFromIndex:slash.location + 1], outTotal);
}

NSString *deriveExtension(NSString *_Nullable contentType, NSString *url) {
    if (contentType.length > 0) {
        NSString *mime = contentType;
        NSRange semi = [mime rangeOfString:@";"];
        if (semi.location != NSNotFound) mime = [mime substringToIndex:semi.location];
        mime = [[mime stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];
        if ([mime isEqualToString:@"audio/mpeg"] || [mime isEqualToString:@"audio/mp3"]) return @"mp3";
        if ([mime isEqualToString:@"audio/aac"]) return @"aac";
        if ([mime isEqualToString:@"audio/mp4"] || [mime isEqualToString:@"audio/x-m4a"]) return @"m4a";
        if ([mime isEqualToString:@"audio/flac"] || [mime isEqualToString:@"audio/x-flac"]) return @"flac";
        if ([mime isEqualToString:@"audio/ogg"] || [mime isEqualToString:@"application/ogg"]) return @"ogg";
        if ([mime isEqualToString:@"audio/wav"] || [mime isEqualToString:@"audio/x-wav"]) return @"wav";
    }
    NSString *clean = url ?: @"";
    NSRange q = [clean rangeOfString:@"?"];
    if (q.location != NSNotFound) clean = [clean substringToIndex:q.location];
    NSRange h = [clean rangeOfString:@"#"];
    if (h.location != NSNotFound) clean = [clean substringToIndex:h.location];
    NSRange slash = [clean rangeOfString:@"/" options:NSBackwardsSearch];
    NSString *lastSeg = slash.location != NSNotFound ? [clean substringFromIndex:slash.location + 1] : clean;
    NSRange dot = [lastSeg rangeOfString:@"." options:NSBackwardsSearch];
    if (dot.location != NSNotFound && dot.location + 1 < lastSeg.length) {
        NSString *suffix = [[lastSeg substringFromIndex:dot.location + 1] lowercaseString];
        if (suffix.length >= 1 && suffix.length <= 4) {
            BOOL alnum = YES;
            for (NSUInteger i = 0; i < suffix.length; i++) {
                unichar c = [suffix characterAtIndex:i];
                if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))) {
                    alnum = NO;
                    break;
                }
            }
            if (alnum) return suffix;
        }
    }
    return @"mp3";
}

NSString *_Nullable detectImageMime(NSData *data) {
    if (!data || data.length < 3) return nil;
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger n = data.length;
    if (n >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return @"image/jpeg";
    if (n >= 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) return @"image/png";
    if (n >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
        b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
        return @"image/webp";
    }
    if (n >= 6 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return @"image/gif";
    return nil;
}

/// 匹配 `^[0-9a-f]{64}\.part$`
bool isOurPartFileName(const char *name) {
    if (!name || std::strlen(name) != 69) return false;
    if (std::memcmp(name + 64, ".part", 5) != 0) return false;
    for (size_t i = 0; i < 64; i++) {
        char c = name[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return true;
}

bool isSamePhysicalFile(NSString *a, NSString *b) {
    if ([a isEqualToString:b]) return true;
    char realA[PATH_MAX];
    char realB[PATH_MAX];
    // 保护判定：canonical 解析失败时保守视为同一文件，宁留孤儿绝不误删在跑断点
    if (!realpath(a.fileSystemRepresentation, realA)) return true;
    if (!realpath(b.fileSystemRepresentation, realB)) return true;
    return std::strcmp(realA, realB) == 0;
}

MFMoveResult moveNoReplace(NSString *src, NSString *dst, int *outErrno) {
    *outErrno = 0;
    int fd = open(dst.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) {
        int err = errno;
        if (err == EEXIST) return MFMoveResultTargetExists;
        *outErrno = err;
        return MFMoveResultIoError;
    }
    close(fd);
    if (rename(src.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
        *outErrno = errno;
        unlinkQuietly(dst);
        return MFMoveResultIoError;
    }
    return MFMoveResultSuccess;
}

bool writeAllToFd(int fd, const uint8_t *buf, size_t len, int *outErrno) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, buf + written, len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            *outErrno = errno;
            return false;
        }
        written += (size_t)n;
    }
    return true;
}

}  // namespace

#pragma mark - Value Models

@implementation MFDownloadTagsSpec

- (instancetype)initWithFields:(NSDictionary<NSString *, NSArray<NSString *> *> *)fields
                      coverUrl:(nullable NSString *)coverUrl
                  coverHeaders:(NSDictionary<NSString *, NSString *> *)coverHeaders {
    if (self = [super init]) {
        _fields = [fields copy] ?: @{};
        _coverUrl = [coverUrl copy];
        _coverHeaders = [coverHeaders copy] ?: @{};
    }
    return self;
}

@end

@implementation MFActiveDownloadSnapshot

- (instancetype)initWithTaskId:(NSString *)taskId
                     attemptId:(int)attemptId
                         state:(NSString *)state
               downloadedBytes:(long long)downloadedBytes
                    totalBytes:(long long)totalBytes {
    if (self = [super init]) {
        _taskId = [taskId copy];
        _attemptId = attemptId;
        _state = [state copy];
        _downloadedBytes = downloadedBytes;
        _totalBytes = totalBytes;
    }
    return self;
}

- (NSDictionary<NSString *, id> *)toDictionary {
    return @{
        @"taskId" : self.taskId,
        @"attemptId" : @(self.attemptId),
        @"state" : self.state,
        @"downloadedBytes" : @((double)self.downloadedBytes),
        @"totalBytes" : @((double)self.totalBytes),
    };
}

@end

#pragma mark - Internal Attempt & Session Helpers

@interface MFDownloadAttempt : NSObject {
@public
    NSString *taskId;
    int attemptId;
    NSString *contentKey;
    NSString *url;
    NSDictionary<NSString *, NSString *> *headers;
    BOOL explicitCookie;
    NSString *destDir;
    NSString *stagingKey;
    NSString *finalName;
    NSString *partPath;
    NSString *partKey;
    NSString *nameKey;
    MFDownloadTagsSpec *tags;
    MFConflictStrategy conflictStrategy;

    MFPhase phase;
    BOOL terminated;
    NSURLSessionDataTask *dataTask;
    int fd;
    long long startOffset;
    long long downloaded;
    long long total;
    uint64_t lastEmitMs;
    BOOL completedVia416;
    NSString *contentType;
    NSString *committedNameKey;

    MFOutcomeKind outcomeKind;
    NSString *completedPath;
    NSString *completedExt;
    long long completedSize;
    BOOL completedTaggedOk;

    NSString *errorCode;
    NSString *errorPhase;
    int errorHttpStatus;
    BOOL errorRetryable;
    BOOL errorPartialRetained;
    NSString *errorMessage;
}
@end

@implementation MFDownloadAttempt
- (instancetype)init {
    if (self = [super init]) {
        phase = MFPhaseActive;
        fd = -1;
        total = -1;
        outcomeKind = MFOutcomeNone;
    }
    return self;
}
@end

@interface MFCoverTaskState : NSObject {
@public
    NSMutableData *buffer;
    BOOL ok;
    BOOL overflow;
    BOOL explicitCookie;
    dispatch_semaphore_t doneSem;
}
@end

@implementation MFCoverTaskState
- (instancetype)initWithExplicitCookie:(BOOL)cookie {
    if (self = [super init]) {
        buffer = [NSMutableData data];
        explicitCookie = cookie;
        doneSem = dispatch_semaphore_create(0);
    }
    return self;
}
@end

@interface MFCoverFetcher : NSObject <NSURLSessionDataDelegate>
- (nullable NSData *)fetchCoverWithUrl:(NSString *)url headers:(NSDictionary<NSString *, NSString *> *)headers;
@end

@implementation MFCoverFetcher {
    NSURLSession *_session;
    NSOperationQueue *_delegateQueue;
    std::mutex _mu;
    NSMutableDictionary<NSNumber *, MFCoverTaskState *> *_states;
}

- (instancetype)init {
    if (self = [super init]) {
        _states = [NSMutableDictionary dictionary];
        _delegateQueue = [[NSOperationQueue alloc] init];
        _delegateQueue.maxConcurrentOperationCount = 1;
        _delegateQueue.name = @"fun.upup.musicfree.download.cover";

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
        cfg.HTTPShouldSetCookies = NO;
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 30.0;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:_delegateQueue];
    }
    return self;
}

- (nullable NSData *)fetchCoverWithUrl:(NSString *)url headers:(NSDictionary<NSString *, NSString *> *)headers {
    if (!isValidHttpUrl(url)) return nil;
    NSURL *nsUrl = [NSURL URLWithString:url];
    if (!nsUrl) return nil;

    NSDictionary<NSString *, NSString *> *cleanHeaders = sanitizeHeaders(headers);
    BOOL explicitCookie = hasExplicitCookieHeader(cleanHeaders);
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:nsUrl];
    if (explicitCookie) req.HTTPShouldHandleCookies = NO;
    [cleanHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *) {
        [req setValue:v forHTTPHeaderField:k];
    }];

    MFCoverTaskState *state = [[MFCoverTaskState alloc] initWithExplicitCookie:explicitCookie];
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req];
    {
        std::lock_guard<std::mutex> lock(_mu);
        _states[@(task.taskIdentifier)] = state;
    }
    [task resume];

    long waited = dispatch_semaphore_wait(state->doneSem, dispatch_time(DISPATCH_TIME_NOW, 30LL * NSEC_PER_SEC));
    if (waited != 0) {
        [task cancel];
        std::lock_guard<std::mutex> lock(_mu);
        [_states removeObjectForKey:@(task.taskIdentifier)];
        return nil;
    }
    if (!state->ok || state->overflow || state->buffer.length == 0) return nil;
    return [state->buffer copy];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *_Nullable))completionHandler {
    BOOL explicitCookie = NO;
    {
        std::lock_guard<std::mutex> lock(_mu);
        MFCoverTaskState *state = _states[@(task.taskIdentifier)];
        if (state) explicitCookie = state->explicitCookie;
    }
    if (explicitCookie) {
        NSMutableURLRequest *m = [request mutableCopy];
        m.HTTPShouldHandleCookies = NO;
        completionHandler(m);
        return;
    }
    completionHandler(request);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
                           ? ((NSHTTPURLResponse *)response).statusCode
                           : 200;
    long long expected = response.expectedContentLength;
    if (status < 200 || status >= 300 || expected > (long long)kCoverMaxBytes) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    MFCoverTaskState *state = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        state = _states[@(dataTask.taskIdentifier)];
    }
    if (!state) return;
    if (state->buffer.length + data.length > kCoverMaxBytes) {
        state->overflow = YES;
        [dataTask cancel];
        return;
    }
    [state->buffer appendData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    MFCoverTaskState *state = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        NSNumber *key = @(task.taskIdentifier);
        state = _states[key];
        if (state) [_states removeObjectForKey:key];
    }
    if (!state) return;
    state->ok = (error == nil && !state->overflow && state->buffer.length > 0);
    dispatch_semaphore_signal(state->doneSem);
}

@end

@interface MFDownloadEngine () <NSURLSessionDataDelegate>
- (void)onSessionTask:(NSURLSessionTask *)task
    willRedirectResponse:(NSHTTPURLResponse *)response
              newRequest:(NSURLRequest *)request
       completionHandler:(void (^)(NSURLRequest *_Nullable))completionHandler;
- (void)onSessionDataTask:(NSURLSessionDataTask *)dataTask
       didReceiveResponse:(NSURLResponse *)response
        completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler;
- (void)onSessionDataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data;
- (void)onSessionTask:(NSURLSessionTask *)task didCompleteWithError:(nullable NSError *)error;
@end

@interface MFDownloadSessionProxy : NSObject <NSURLSessionDataDelegate>
@property(nonatomic, weak) MFDownloadEngine *engine;
@end

@implementation MFDownloadSessionProxy

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *_Nullable))completionHandler {
    MFDownloadEngine *eng = self.engine;
    if (!eng) {
        completionHandler(nil);
        return;
    }
    [eng onSessionTask:task willRedirectResponse:response newRequest:request completionHandler:completionHandler];
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    MFDownloadEngine *eng = self.engine;
    if (!eng) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    [eng onSessionDataTask:dataTask didReceiveResponse:response completionHandler:completionHandler];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    [self.engine onSessionDataTask:dataTask didReceiveData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    [self.engine onSessionTask:task didCompleteWithError:error];
}

@end

#pragma mark - MFDownloadEngine

@implementation MFDownloadEngine {
    std::mutex _mu;
    __weak id<MFDownloadEngineListener> _listener;
    std::atomic<long long> _progressIntervalMs;

    MFReceiptStore *_receiptStore;
    MFCoverFetcher *_coverFetcher;

    dispatch_queue_t _netSerialQueue;
    NSOperationQueue *_netDelegateQueue;
    MFDownloadSessionProxy *_sessionProxy;
    NSURLSession *_session;

    dispatch_queue_t _finalizeQueue;
    dispatch_semaphore_t _finalizeSlots;

    NSMutableDictionary<NSString *, MFDownloadAttempt *> *_active;
    NSMutableDictionary<NSString *, MFDownloadAttempt *> *_reservedPaths;
    NSMutableDictionary<NSNumber *, MFDownloadAttempt *> *_taskMap;
    NSUInteger _activeCount;

    NSInteger _liveWorkers;
    UIBackgroundTaskIdentifier _bgTask;
}

+ (instancetype)shared {
    static MFDownloadEngine *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[MFDownloadEngine alloc] initPrivate];
    });
    return instance;
}

- (instancetype)initPrivate {
    if (self = [super init]) {
        _progressIntervalMs.store(1000LL);
        _receiptStore = [[MFReceiptStore alloc] init];
        _coverFetcher = [[MFCoverFetcher alloc] init];

        _active = [NSMutableDictionary dictionary];
        _reservedPaths = [NSMutableDictionary dictionary];
        _taskMap = [NSMutableDictionary dictionary];
        _activeCount = 0;
        _liveWorkers = 0;
        _bgTask = UIBackgroundTaskInvalid;

        _netSerialQueue = dispatch_queue_create("fun.upup.musicfree.download.net", DISPATCH_QUEUE_SERIAL);
        _netDelegateQueue = [[NSOperationQueue alloc] init];
        _netDelegateQueue.maxConcurrentOperationCount = 1;
        _netDelegateQueue.underlyingQueue = _netSerialQueue;

        _sessionProxy = [[MFDownloadSessionProxy alloc] init];
        _sessionProxy.engine = self;

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
        cfg.HTTPShouldSetCookies = NO;
        cfg.timeoutIntervalForRequest = 30.0;
        cfg.HTTPMaximumConnectionsPerHost = kMaxConcurrentPerHost;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:_sessionProxy delegateQueue:_netDelegateQueue];

        _finalizeQueue = dispatch_queue_create("fun.upup.musicfree.download.finalize", DISPATCH_QUEUE_CONCURRENT);
        _finalizeSlots = dispatch_semaphore_create(kFinalizeConcurrency);
    }
    return self;
}

- (void)setListener:(nullable id<MFDownloadEngineListener>)listener {
    std::lock_guard<std::mutex> lock(_mu);
    _listener = listener;
}

- (void)clearListener:(id<MFDownloadEngineListener>)listener {
    std::lock_guard<std::mutex> lock(_mu);
    if (_listener == listener) {
        _listener = nil;
    }
}

- (void)setProgressIntervalMs:(long long)ms {
    if (ms >= 250 && ms <= 10000) {
        _progressIntervalMs.store(ms);
    }
}

#pragma mark - Queries & Maintenance

- (NSArray<MFActiveDownloadSnapshot *> *)snapshotActive {
    std::lock_guard<std::mutex> lock(_mu);
    NSMutableArray<MFActiveDownloadSnapshot *> *out = [NSMutableArray arrayWithCapacity:_active.count];
    for (MFDownloadAttempt *a in _active.allValues) {
        NSString *state = nil;
        switch (a->phase) {
            case MFPhaseActive:
                state = @"downloading";
                break;
            case MFPhasePausing:
                state = @"pausing";
                break;
            case MFPhasePaused:
                state = @"paused";
                break;
            case MFPhaseFinalizing:
                state = @"finalizing";
                break;
            case MFPhaseDone:
                break;
        }
        if (state != nil) {
            [out addObject:[[MFActiveDownloadSnapshot alloc] initWithTaskId:a->taskId
                                                                  attemptId:a->attemptId
                                                                      state:state
                                                            downloadedBytes:a->downloaded
                                                                 totalBytes:a->total]];
        }
    }
    return out;
}

- (NSArray<MFCompletionReceipt *> *)unackedReceipts {
    return [_receiptStore listReceipts];
}

- (void)ackCompletion:(NSString *)taskId {
    [_receiptStore removeReceiptForTaskId:taskId];
}

- (BOOL)isPartProtectedAtPath:(NSString *)partPath
                   stagingKey:(NSString *)stagingKey
              liveStagingKeys:(NSSet<NSString *> *)liveStagingKeys {
    if ([liveStagingKeys containsObject:stagingKey]) return YES;
    NSMutableArray<NSString *> *activeCandidatePaths = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        for (MFDownloadAttempt *a in _active.allValues) {
            if ([a->stagingKey isEqualToString:stagingKey]) {
                if (!activeCandidatePaths) activeCandidatePaths = [NSMutableArray array];
                [activeCandidatePaths addObject:a->partPath];
            }
        }
    }
    for (NSString *candidate in activeCandidatePaths) {
        if (isSamePhysicalFile(candidate, partPath)) return YES;
    }
    return NO;
}

- (int)cleanupOrphansInRoot:(NSString *)downloadRoot liveStagingKeys:(NSSet<NSString *> *)liveStagingKeys {
    if (downloadRoot.length == 0) return 1;
    DIR *dir = opendir(downloadRoot.fileSystemRepresentation);
    if (!dir) return 1;

    int unresolved = 0;
    struct dirent *entry = nullptr;
    while ((entry = readdir(dir)) != nullptr) {
        if (!isOurPartFileName(entry->d_name)) continue;
        NSString *name = [NSFileManager.defaultManager stringWithFileSystemRepresentation:entry->d_name
                                                                                   length:std::strlen(entry->d_name)];
        if (name.length != 69) continue;
        NSString *fullPath = [downloadRoot stringByAppendingPathComponent:name];
        struct stat st;
        if (lstat(fullPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) continue;

        NSString *stagingKey = [name substringToIndex:64];
        if (![self isPartProtectedAtPath:fullPath stagingKey:stagingKey liveStagingKeys:liveStagingKeys]) {
            if (!unlinkQuietly(fullPath)) {
                unresolved++;
            }
        }
    }
    closedir(dir);
    return unresolved;
}

#pragma mark - Background Keep-Alive

- (void)acquireWorkerAndBackgroundTask {
    BOOL needBegin = NO;
    {
        std::lock_guard<std::mutex> lock(_mu);
        _liveWorkers++;
        if (_bgTask == UIBackgroundTaskInvalid) {
            needBegin = YES;
        }
    }
    if (!needBegin) return;

    __weak __typeof__(self) weakSelf = self;
    UIBackgroundTaskIdentifier taskId =
        [UIApplication.sharedApplication beginBackgroundTaskWithName:@"MusicFreeDownload"
                                                   expirationHandler:^{
                                                       [weakSelf onBackgroundTimeExpired];
                                                   }];
    if (taskId == UIBackgroundTaskInvalid) return;

    BOOL discardImmediately = NO;
    {
        std::lock_guard<std::mutex> lock(_mu);
        if (_liveWorkers > 0 && _bgTask == UIBackgroundTaskInvalid) {
            _bgTask = taskId;
        } else {
            discardImmediately = YES;
        }
    }
    if (discardImmediately) {
        [UIApplication.sharedApplication endBackgroundTask:taskId];
    }
}

- (void)releaseWorker {
    UIBackgroundTaskIdentifier taskToEnd = UIBackgroundTaskInvalid;
    {
        std::lock_guard<std::mutex> lock(_mu);
        if (_liveWorkers > 0) _liveWorkers--;
        if (_liveWorkers == 0 && _bgTask != UIBackgroundTaskInvalid) {
            taskToEnd = _bgTask;
            _bgTask = UIBackgroundTaskInvalid;
        }
    }
    if (taskToEnd != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:taskToEnd];
    }
}

- (void)onBackgroundTimeExpired {
    UIBackgroundTaskIdentifier taskToEnd = UIBackgroundTaskInvalid;
    NSMutableArray<NSURLSessionDataTask *> *tasksToCancel = [NSMutableArray array];
    {
        std::lock_guard<std::mutex> lock(_mu);
        taskToEnd = _bgTask;
        _bgTask = UIBackgroundTaskInvalid;
        for (MFDownloadAttempt *a in _active.allValues) {
            if (a->phase == MFPhaseActive) {
                a->phase = MFPhasePausing;
                if (a->dataTask != nil) {
                    [tasksToCancel addObject:a->dataTask];
                }
            }
        }
    }
    for (NSURLSessionDataTask *t in tasksToCancel) {
        [t cancel];
    }
    if (taskToEnd != UIBackgroundTaskInvalid) {
        auto ended = std::make_shared<std::atomic<bool>>(false);
        auto finishBg = ^{
            if (!ended->exchange(true)) {
                [UIApplication.sharedApplication endBackgroundTask:taskToEnd];
            }
        };
        dispatch_async(_netSerialQueue, finishBg);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400LL * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                       finishBg);
    }
}

#pragma mark - Commands (Start / Resume / Pause / Cancel)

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
                        existingBytesOut:(long long *)existingBytesOut {
    NSDictionary<NSString *, NSString *> *cleanHeaders = sanitizeHeaders(headers);
    BOOL explicitCookie = hasExplicitCookieHeader(cleanHeaders);
    NSString *partPath = [destDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.part", stagingKey]];
    long long diskExisting = fileLengthAtPath(partPath);

    MFDownloadAttempt *attemptToRun = nil;
    BOOL needAcquireBg = NO;
    {
        std::lock_guard<std::mutex> lock(_mu);
        MFDownloadAttempt *existingAttempt = _active[taskId];
        if (existingAttempt != nil) {
            if (![contentKey isEqualToString:existingAttempt->contentKey] ||
                ![destDir isEqualToString:existingAttempt->destDir] ||
                ![stagingKey isEqualToString:existingAttempt->stagingKey] ||
                ![finalName isEqualToString:existingAttempt->finalName] ||
                attemptId <= existingAttempt->attemptId ||
                existingAttempt->phase != MFPhasePaused) {
                return MFDownloadStartStatusAlreadyActive;
            }
            existingAttempt->phase = MFPhaseActive;
            existingAttempt->attemptId = attemptId;
            existingAttempt->url = [url copy];
            existingAttempt->headers = cleanHeaders;
            existingAttempt->explicitCookie = explicitCookie;
            existingAttempt->dataTask = nil;
            existingAttempt->fd = -1;
            existingAttempt->completedVia416 = NO;
            existingAttempt->contentType = nil;
            existingAttempt->startOffset = diskExisting;
            existingAttempt->downloaded = diskExisting;

            _liveWorkers++;
            needAcquireBg = (_bgTask == UIBackgroundTaskInvalid);
            attemptToRun = existingAttempt;
        } else {
            if (_activeCount >= kMaxActive) {
                return MFDownloadStartStatusCapacity;
            }
            NSString *partKey = partPath;
            NSString *nameKey = [destDir stringByAppendingPathComponent:finalName];
            if (_reservedPaths[partKey] != nil) {
                return MFDownloadStartStatusAlreadyActive;
            }
            if (conflictStrategy != MFConflictStrategyRename && _reservedPaths[nameKey] != nil) {
                return MFDownloadStartStatusAlreadyActive;
            }

            MFDownloadAttempt *a = [[MFDownloadAttempt alloc] init];
            a->taskId = [taskId copy];
            a->attemptId = attemptId;
            a->contentKey = [contentKey copy];
            a->url = [url copy];
            a->headers = cleanHeaders;
            a->explicitCookie = explicitCookie;
            a->destDir = [destDir copy];
            a->stagingKey = [stagingKey copy];
            a->finalName = [finalName copy];
            a->partPath = [partPath copy];
            a->partKey = [partKey copy];
            a->nameKey = [nameKey copy];
            a->tags = tags;
            a->conflictStrategy = conflictStrategy;
            a->startOffset = diskExisting;
            a->downloaded = diskExisting;

            _activeCount++;
            _active[taskId] = a;
            _reservedPaths[partKey] = a;
            if (conflictStrategy != MFConflictStrategyRename) {
                _reservedPaths[nameKey] = a;
            }

            _liveWorkers++;
            needAcquireBg = (_bgTask == UIBackgroundTaskInvalid);
            attemptToRun = a;
        }
    }

    if (needAcquireBg) {
        __weak __typeof__(self) weakSelf = self;
        UIBackgroundTaskIdentifier bgId =
            [UIApplication.sharedApplication beginBackgroundTaskWithName:@"MusicFreeDownload"
                                                       expirationHandler:^{
                                                           [weakSelf onBackgroundTimeExpired];
                                                       }];
        if (bgId != UIBackgroundTaskInvalid) {
            BOOL discard = NO;
            {
                std::lock_guard<std::mutex> lock(_mu);
                if (_liveWorkers > 0 && _bgTask == UIBackgroundTaskInvalid) {
                    _bgTask = bgId;
                } else {
                    discard = YES;
                }
            }
            if (discard) {
                [UIApplication.sharedApplication endBackgroundTask:bgId];
            }
        }
    }

    if (existingBytesOut) *existingBytesOut = diskExisting;
    dispatch_async(_netSerialQueue, ^{
        [self beginNetworkTransferForAttempt:attemptToRun];
    });
    return MFDownloadStartStatusOk;
}

- (void)pauseTaskId:(NSString *)taskId {
    NSURLSessionDataTask *taskToCancel = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        MFDownloadAttempt *attempt = _active[taskId];
        if (attempt != nil && attempt->phase == MFPhaseActive) {
            attempt->phase = MFPhasePausing;
            taskToCancel = attempt->dataTask;
        }
    }
    [taskToCancel cancel];
}

- (void)cancelTaskId:(NSString *)taskId {
    NSURLSessionDataTask *taskToCancel = nil;
    MFDownloadAttempt *pausedToFinish = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        MFDownloadAttempt *attempt = _active[taskId];
        if (!attempt) return;
        if (attempt->phase == MFPhaseActive || attempt->phase == MFPhasePausing) {
            attempt->phase = MFPhaseDone;
            attempt->outcomeKind = MFOutcomeCanceled;
            taskToCancel = attempt->dataTask;
        } else if (attempt->phase == MFPhasePaused) {
            attempt->phase = MFPhaseDone;
            attempt->outcomeKind = MFOutcomeCanceled;
            pausedToFinish = attempt;
        }
    }
    if (taskToCancel != nil) {
        [taskToCancel cancel];
    }
    if (pausedToFinish != nil) {
        [self finishTerminal:pausedToFinish];
    }
}

#pragma mark - Network Transfer (_netSerialQueue)

- (void)beginNetworkTransferForAttempt:(MFDownloadAttempt *)attempt {
    {
        std::lock_guard<std::mutex> lock(_mu);
        if (attempt->phase != MFPhaseActive) {
            // 入队期间已被 pause / cancel
        } else {
            attempt->completedVia416 = NO;
            attempt->contentType = nil;
        }
    }
    if ([self currentPhaseOf:attempt] != MFPhaseActive) {
        [self handleWorkerExit:attempt];
        return;
    }

    NSError *dirErr = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:attempt->destDir
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:&dirErr]) {
        MFErrorClass cls = classifyNSError(dirErr);
        [self failTransfer:attempt
                      code:cls.code
                     phase:@"transfer"
                httpStatus:0
                 retryable:cls.retryable
                   message:@"mkdir failed"];
        [self handleWorkerExit:attempt];
        return;
    }

    long long startOffset = fileLengthAtPath(attempt->partPath);
    NSURL *nsUrl = [NSURL URLWithString:attempt->url];
    if (!nsUrl) {
        [self failTransfer:attempt
                      code:@"network"
                     phase:@"connect"
                httpStatus:0
                 retryable:NO
                   message:@"invalid url"];
        [self handleWorkerExit:attempt];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:nsUrl];
    if (attempt->explicitCookie) {
        req.HTTPShouldHandleCookies = NO;
    }
    [attempt->headers enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *) {
        [req setValue:v forHTTPHeaderField:k];
    }];
    [req setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    if (startOffset > 0) {
        [req setValue:[NSString stringWithFormat:@"bytes=%lld-", startOffset] forHTTPHeaderField:@"Range"];
    }

    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req];
    BOOL shouldStart = NO;
    {
        std::lock_guard<std::mutex> lock(_mu);
        attempt->startOffset = startOffset;
        attempt->downloaded = startOffset;
        if (attempt->phase == MFPhaseActive) {
            attempt->dataTask = task;
            _taskMap[@(task.taskIdentifier)] = attempt;
            shouldStart = YES;
        }
    }
    if (!shouldStart) {
        [task cancel];
        [self handleWorkerExit:attempt];
        return;
    }
    [task resume];
}

- (void)onSessionTask:(NSURLSessionTask *)task
    willRedirectResponse:(NSHTTPURLResponse *)response
              newRequest:(NSURLRequest *)request
       completionHandler:(void (^)(NSURLRequest *_Nullable))completionHandler {
    BOOL explicitCookie = NO;
    {
        std::lock_guard<std::mutex> lock(_mu);
        MFDownloadAttempt *attempt = _taskMap[@(task.taskIdentifier)];
        if (!attempt || attempt->phase != MFPhaseActive) {
            completionHandler(nil);
            return;
        }
        explicitCookie = attempt->explicitCookie;
    }
    if (explicitCookie) {
        NSMutableURLRequest *m = [request mutableCopy];
        m.HTTPShouldHandleCookies = NO;
        completionHandler(m);
        return;
    }
    completionHandler(request);
}

- (void)onSessionDataTask:(NSURLSessionDataTask *)dataTask
       didReceiveResponse:(NSURLResponse *)response
        completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    MFDownloadAttempt *attempt = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        attempt = _taskMap[@(dataTask.taskIdentifier)];
        if (!attempt || attempt->phase != MFPhaseActive) {
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
    }

    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    int statusCode = http ? (int)http.statusCode : 200;
    NSString *contentRangeHeader = http ? [http valueForHTTPHeaderField:@"Content-Range"] : nil;
    NSString *contentTypeHeader = http ? [http valueForHTTPHeaderField:@"Content-Type"] : response.MIMEType;
    attempt->contentType = [contentTypeHeader copy];

    long long startOffset = attempt->startOffset;
    if (statusCode == 416) {
        long long fullLen = 0;
        if (parseUnsatisfiedRangeTotal(contentRangeHeader, &fullLen) &&
            startOffset > 0 &&
            fullLen == startOffset &&
            fileLengthAtPath(attempt->partPath) == startOffset) {
            std::lock_guard<std::mutex> lock(_mu);
            attempt->total = startOffset;
            attempt->completedVia416 = YES;
        } else {
            [self failTransfer:attempt
                          code:@"http"
                         phase:@"connect"
                    httpStatus:416
                     retryable:NO
                       message:@"range not satisfiable"];
        }
        completionHandler(NSURLSessionResponseCancel);
        return;
    }

    if (statusCode < 200 || statusCode >= 300) {
        [self failTransfer:attempt
                      code:@"http"
                     phase:@"connect"
                httpStatus:statusCode
                 retryable:isRetryableHttp(statusCode)
                   message:[NSString stringWithFormat:@"HTTP %d", statusCode]];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }

    long long contentLen = response.expectedContentLength;
    long long resolvedTotal = -1;
    BOOL resumed = (statusCode == 206);
    if (resumed) {
        MFContentRange range;
        if (!parseContentRange(contentRangeHeader, &range) || range.start != startOffset) {
            [self failTransfer:attempt
                          code:@"http"
                         phase:@"connect"
                    httpStatus:206
                     retryable:NO
                       message:@"range mismatch"];
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
        resolvedTotal = range.hasTotal ? range.total : (contentLen >= 0 ? startOffset + contentLen : -1);
    } else {
        resolvedTotal = contentLen >= 0 ? contentLen : -1;
    }

    int openFlags = O_WRONLY | O_CREAT | O_CLOEXEC | (resumed ? 0 : O_TRUNC);
    int fd = open(attempt->partPath.fileSystemRepresentation, openFlags, 0644);
    if (fd < 0) {
        MFErrorClass cls = classifyErrno(errno);
        [self failTransfer:attempt
                      code:cls.code
                     phase:@"transfer"
                httpStatus:0
                 retryable:cls.retryable
                   message:@"open part failed"];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (resumed && startOffset > 0) {
        if (lseek(fd, (off_t)startOffset, SEEK_SET) != (off_t)startOffset) {
            int err = errno;
            close(fd);
            MFErrorClass cls = classifyErrno(err);
            [self failTransfer:attempt
                          code:cls.code
                         phase:@"transfer"
                    httpStatus:0
                     retryable:cls.retryable
                       message:@"seek part failed"];
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
    }

    int attemptIdSnap = 0;
    NSString *taskIdSnap = attempt->taskId;
    {
        std::lock_guard<std::mutex> lock(_mu);
        if (attempt->phase != MFPhaseActive) {
            close(fd);
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
        attempt->fd = fd;
        attempt->total = resolvedTotal;
        if (!resumed) {
            attempt->downloaded = 0;
        }
        attemptIdSnap = attempt->attemptId;
    }

    NSString *disposition = resumed ? @"resumed" : (startOffset > 0 ? @"restarted" : @"fresh");
    [self emitSafely:^(id<MFDownloadEngineListener> l) {
        [l onBeginWithTaskId:taskIdSnap attemptId:attemptIdSnap disposition:disposition totalBytes:resolvedTotal];
    }];
    completionHandler(NSURLSessionResponseAllow);
}

- (void)onSessionDataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    MFDownloadAttempt *attempt = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        attempt = _taskMap[@(dataTask.taskIdentifier)];
        if (!attempt || attempt->phase != MFPhaseActive || attempt->fd < 0) {
            if (attempt && attempt->phase != MFPhaseActive) {
                [dataTask cancel];
            }
            return;
        }
    }

    int fd = attempt->fd;
    __block int writeErr = 0;
    __block long long chunkWritten = 0;
    [data enumerateByteRangesUsingBlock:^(const void *bytes, NSRange byteRange, BOOL *stop) {
        if (byteRange.length == 0) return;
        if (!writeAllToFd(fd, static_cast<const uint8_t *>(bytes), byteRange.length, &writeErr)) {
            *stop = YES;
            return;
        }
        chunkWritten += (long long)byteRange.length;
    }];

    if (writeErr != 0) {
        close(attempt->fd);
        attempt->fd = -1;
        MFErrorClass cls = classifyErrno(writeErr);
        [self failTransfer:attempt
                      code:cls.code
                     phase:@"transfer"
                httpStatus:0
                 retryable:cls.retryable
                   message:@"write part failed"];
        [dataTask cancel];
        return;
    }

    long long downloadedSnap = 0;
    long long totalSnap = -1;
    int attemptIdSnap = 0;
    BOOL shouldEmit = NO;
    uint64_t nowMs = monotonicNowMs();
    long long intervalMs = _progressIntervalMs.load();
    {
        std::lock_guard<std::mutex> lock(_mu);
        attempt->downloaded += chunkWritten;
        if (attempt->phase == MFPhaseActive && (nowMs - attempt->lastEmitMs >= (uint64_t)intervalMs)) {
            attempt->lastEmitMs = nowMs;
            downloadedSnap = attempt->downloaded;
            totalSnap = attempt->total;
            attemptIdSnap = attempt->attemptId;
            shouldEmit = YES;
        }
    }
    if (shouldEmit) {
        NSString *taskIdSnap = attempt->taskId;
        [self emitSafely:^(id<MFDownloadEngineListener> l) {
            [l onProgressWithTaskId:taskIdSnap
                          attemptId:attemptIdSnap
                    downloadedBytes:downloadedSnap
                         totalBytes:totalSnap];
        }];
    }
}

- (void)onSessionTask:(NSURLSessionTask *)task didCompleteWithError:(nullable NSError *)error {
    MFDownloadAttempt *attempt = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        NSNumber *key = @(task.taskIdentifier);
        attempt = _taskMap[key];
        if (attempt) {
            [_taskMap removeObjectForKey:key];
            if (attempt->dataTask == task) {
                attempt->dataTask = nil;
            }
        }
    }
    if (!attempt) return;

    if (attempt->fd >= 0) {
        int fd = attempt->fd;
        attempt->fd = -1;
        if (error == nil && [self currentPhaseOf:attempt] == MFPhaseActive) {
            if (fsync(fd) != 0) {
                int err = errno;
                close(fd);
                MFErrorClass cls = classifyErrno(err);
                [self failTransfer:attempt
                              code:cls.code
                             phase:@"transfer"
                        httpStatus:0
                         retryable:cls.retryable
                           message:@"fsync part failed"];
                [self handleWorkerExit:attempt];
                return;
            }
        }
        close(fd);
    }

    if (attempt->completedVia416) {
        if ([self tryEnterFinalizing:attempt]) return;
        [self handleWorkerExit:attempt];
        return;
    }

    if (error == nil) {
        long long dl = 0, tot = -1;
        {
            std::lock_guard<std::mutex> lock(_mu);
            dl = attempt->downloaded;
            tot = attempt->total;
        }
        if (dl == 0) {
            [self failTransfer:attempt
                          code:@"network"
                         phase:@"transfer"
                    httpStatus:0
                     retryable:YES
                       message:@"empty response"];
        } else if (tot >= 0 && dl != tot) {
            [self failTransfer:attempt
                          code:@"network"
                         phase:@"transfer"
                    httpStatus:0
                     retryable:YES
                       message:@"incomplete"];
        } else if ([self tryEnterFinalizing:attempt]) {
            return;
        }
        [self handleWorkerExit:attempt];
        return;
    }

    // error != nil：若非 pause / cancel / 前置确定性失败，则按传输异常处理
    if ([self currentPhaseOf:attempt] == MFPhaseActive) {
        MFErrorClass cls = classifyNSError(error);
        [self failTransfer:attempt
                      code:cls.code
                     phase:@"transfer"
                httpStatus:0
                 retryable:cls.retryable
                   message:safeErrorMessage(error)];
    }
    [self handleWorkerExit:attempt];
}

- (BOOL)tryEnterFinalizing:(MFDownloadAttempt *)attempt {
    int attemptIdSnap = 0;
    {
        std::lock_guard<std::mutex> lock(_mu);
        if (attempt->phase != MFPhaseActive) return NO;
        attempt->phase = MFPhaseFinalizing;
        attemptIdSnap = attempt->attemptId;
    }
    NSString *taskIdSnap = attempt->taskId;
    [self emitSafely:^(id<MFDownloadEngineListener> l) {
        [l onFinalizingWithTaskId:taskIdSnap attemptId:attemptIdSnap];
    }];
    dispatch_async(_finalizeQueue, ^{
        dispatch_semaphore_wait(self->_finalizeSlots, DISPATCH_TIME_FOREVER);
        @try {
            @autoreleasepool {
                [self publishAttempt:attempt];
            }
        } @finally {
            dispatch_semaphore_signal(self->_finalizeSlots);
            [self handleWorkerExit:attempt];
        }
    });
    return YES;
}

#pragma mark - Finalize & Tag Embedding (_finalizeQueue)

- (void)publishAttempt:(MFDownloadAttempt *)attempt {
    MFSniffOutcome *sniffed = [MFContainerSniffer sniffFileAtPath:attempt->partPath];
    if (sniffed.kind == MFSniffKindNotAudio) {
        BOOL removed = unlinkQuietly(attempt->partPath);
        [self failPublish:attempt
                     code:@"notAudio"
                    phase:@"finalize"
                  message:@"server returned non-audio content"
          partialRetained:!removed];
        return;
    }
    NSString *ext = (sniffed.kind == MFSniffKindAudio && sniffed.extension.length > 0)
                        ? sniffed.extension
                        : deriveExtension(attempt->contentType, attempt->url);

    NSString *finalPath = [self commitPartForAttempt:attempt extension:ext];
    if (finalPath.length == 0) return;

    BOOL taggedOk = [self embedTagsForAttempt:attempt finalPath:finalPath];
    long long finalSize = fileLengthAtPath(finalPath);
    {
        std::lock_guard<std::mutex> lock(_mu);
        if (attempt->phase == MFPhaseFinalizing) {
            attempt->phase = MFPhaseDone;
            attempt->outcomeKind = MFOutcomeCompleted;
            attempt->completedPath = [finalPath copy];
            attempt->completedExt = [ext copy];
            attempt->completedSize = finalSize;
            attempt->completedTaggedOk = taggedOk;
        }
    }
}

- (nullable NSString *)commitPartForAttempt:(MFDownloadAttempt *)attempt extension:(NSString *)ext {
    NSString *target = [attempt->destDir
        stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", attempt->finalName, ext]];

    switch (attempt->conflictStrategy) {
        case MFConflictStrategyFail: {
            int err = 0;
            MFMoveResult res = moveNoReplace(attempt->partPath, target, &err);
            if (res == MFMoveResultSuccess) return target;
            if (res == MFMoveResultTargetExists) {
                BOOL removed = unlinkQuietly(attempt->partPath);
                [self failPublish:attempt
                             code:@"targetExists"
                            phase:@"publish"
                          message:@"target exists"
                  partialRetained:!removed];
                return nil;
            }
            MFErrorClass cls = classifyErrno(err);
            [self failPublish:attempt
                         code:cls.code
                        phase:@"publish"
                      message:@"commit failed"
              partialRetained:(fileLengthAtPath(attempt->partPath) > 0)];
            return nil;
        }
        case MFConflictStrategyOverwrite: {
            if (rename(attempt->partPath.fileSystemRepresentation, target.fileSystemRepresentation) != 0) {
                MFErrorClass cls = classifyErrno(errno);
                [self failPublish:attempt
                             code:cls.code
                            phase:@"publish"
                          message:@"overwrite failed"
                  partialRetained:(fileLengthAtPath(attempt->partPath) > 0)];
                return nil;
            }
            return target;
        }
        case MFConflictStrategyRename: {
            for (int index = 0; index <= kMaxRenameSuffix; index++) {
                NSString *baseName =
                    (index == 0) ? attempt->finalName
                                 : [NSString stringWithFormat:@"%@ (%d)", attempt->finalName, index];
                NSString *key = [attempt->destDir stringByAppendingPathComponent:baseName];
                NSString *candidate = [attempt->destDir
                    stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", baseName, ext]];
                {
                    std::lock_guard<std::mutex> lock(_mu);
                    if (_reservedPaths[key] != nil) continue;
                    _reservedPaths[key] = attempt;
                }
                int err = 0;
                MFMoveResult res = moveNoReplace(attempt->partPath, candidate, &err);
                if (res == MFMoveResultSuccess) {
                    std::lock_guard<std::mutex> lock(_mu);
                    attempt->committedNameKey = [key copy];
                    return candidate;
                }
                {
                    std::lock_guard<std::mutex> lock(_mu);
                    if (_reservedPaths[key] == attempt) {
                        [_reservedPaths removeObjectForKey:key];
                    }
                }
                if (res == MFMoveResultTargetExists) continue;
                MFErrorClass cls = classifyErrno(err);
                [self failPublish:attempt
                             code:cls.code
                            phase:@"publish"
                          message:@"rename failed"
                  partialRetained:(fileLengthAtPath(attempt->partPath) > 0)];
                return nil;
            }
            BOOL removed = unlinkQuietly(attempt->partPath);
            [self failPublish:attempt
                         code:@"targetExists"
                        phase:@"publish"
                      message:@"rename suffix exhausted"
              partialRetained:!removed];
            return nil;
        }
    }
    return nil;
}

- (BOOL)embedTagsForAttempt:(MFDownloadAttempt *)attempt finalPath:(NSString *)finalPath {
    MFDownloadTagsSpec *tagSpec = attempt->tags;
    if (!tagSpec) return YES;

    BOOL requestedCover = (tagSpec.coverUrl.length > 0);
    NSData *coverData = nil;
    NSString *coverMime = nil;
    if (requestedCover) {
        NSData *fetched = [_coverFetcher fetchCoverWithUrl:tagSpec.coverUrl headers:tagSpec.coverHeaders];
        if (fetched.length > 0) {
            coverMime = detectImageMime(fetched);
            if (coverMime != nil) {
                coverData = fetched;
            }
        }
    }

    std::map<std::string, std::vector<std::string>> setFields;
    for (NSString *key in tagSpec.fields) {
        NSArray<NSString *> *vals = tagSpec.fields[key];
        std::vector<std::string> vec;
        vec.reserve(vals.count);
        for (NSString *v in vals) {
            vec.push_back(utf8FromString(v));
        }
        setFields[utf8FromString(key)] = std::move(vec);
    }
    std::vector<std::string> removeFields;
    tags::CoverOp coverOp = (coverData != nil) ? tags::CoverOp::Replace : tags::CoverOp::Unchanged;

    if (setFields.empty() && coverOp == tags::CoverOp::Unchanged) {
        return !requestedCover;
    }

    struct stat st;
    if (stat(finalPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) {
        return NO;
    }

    NSString *staging = siblingTempPath(finalPath, @"dltag");
    @try {
        if (copyfile(finalPath.fileSystemRepresentation,
                     staging.fileSystemRepresentation,
                     nullptr,
                     COPYFILE_DATA | COPYFILE_XATTR) != 0) {
            return NO;
        }
        int fd = open(staging.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
        if (fd < 0) return NO;

        tags::ErrorCode writeErr = tags::ErrorCode::Io;
        try {
            writeErr = tags::writeTags(fd,
                                       setFields,
                                       removeFields,
                                       coverOp,
                                       coverData ? static_cast<const uint8_t *>(coverData.bytes) : nullptr,
                                       coverData ? coverData.length : 0,
                                       coverMime ? coverMime.UTF8String : nullptr);
        } catch (...) {
            return NO;
        }
        if (writeErr != tags::ErrorCode::Ok && writeErr != tags::ErrorCode::FieldsRejected) {
            return NO;
        }

        int verifyFd = open(staging.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (verifyFd < 0) return NO;
        tags::ErrorCode verifyErr = tags::ErrorCode::Io;
        try {
            verifyErr = tags::readTags(verifyFd).err;
        } catch (...) {
            return NO;
        }
        if (verifyErr != tags::ErrorCode::Ok) return NO;

        if (chmod(staging.fileSystemRepresentation, st.st_mode & 07777) != 0) return NO;
        if (!fsyncPath(staging)) return NO;
        if (rename(staging.fileSystemRepresentation, finalPath.fileSystemRepresentation) != 0) return NO;
        fsyncPath(finalPath.stringByDeletingLastPathComponent);
        return (writeErr == tags::ErrorCode::Ok) && (!requestedCover || coverData != nil);
    } @finally {
        unlinkQuietly(staging);
    }
}

#pragma mark - Terminal Settlement & Events

- (MFPhase)currentPhaseOf:(MFDownloadAttempt *)attempt {
    std::lock_guard<std::mutex> lock(_mu);
    return attempt->phase;
}

- (void)failTransfer:(MFDownloadAttempt *)attempt
                code:(NSString *)code
               phase:(NSString *)phase
          httpStatus:(int)httpStatus
           retryable:(BOOL)retryable
             message:(NSString *)message {
    BOOL partialRetained = (fileLengthAtPath(attempt->partPath) > 0);
    std::lock_guard<std::mutex> lock(_mu);
    if (attempt->phase == MFPhaseActive) {
        attempt->phase = MFPhaseDone;
        attempt->outcomeKind = MFOutcomeFailed;
        attempt->errorCode = [code copy];
        attempt->errorPhase = [phase copy];
        attempt->errorHttpStatus = httpStatus;
        attempt->errorRetryable = retryable;
        attempt->errorPartialRetained = partialRetained;
        attempt->errorMessage = [message copy];
    }
}

- (void)failPublish:(MFDownloadAttempt *)attempt
               code:(NSString *)code
              phase:(NSString *)phase
            message:(NSString *)message
    partialRetained:(BOOL)partialRetained {
    std::lock_guard<std::mutex> lock(_mu);
    if (attempt->phase == MFPhaseFinalizing) {
        attempt->phase = MFPhaseDone;
        attempt->outcomeKind = MFOutcomeFailed;
        attempt->errorCode = [code copy];
        attempt->errorPhase = [phase copy];
        attempt->errorHttpStatus = 0;
        attempt->errorRetryable = NO;
        attempt->errorPartialRetained = partialRetained;
        attempt->errorMessage = [message copy];
    }
}

- (void)handleWorkerExit:(MFDownloadAttempt *)attempt {
    @try {
        BOOL becamePaused = NO;
        BOOL shouldFinish = NO;
        int attemptIdSnap = 0;
        {
            std::lock_guard<std::mutex> lock(_mu);
            if (attempt->phase == MFPhasePausing) {
                attempt->phase = MFPhasePaused;
                attemptIdSnap = attempt->attemptId;
                becamePaused = YES;
            } else if (attempt->phase == MFPhaseDone) {
                shouldFinish = YES;
            }
        }
        if (becamePaused) {
            NSString *taskIdSnap = attempt->taskId;
            [self emitSafely:^(id<MFDownloadEngineListener> l) {
                [l onPausedWithTaskId:taskIdSnap attemptId:attemptIdSnap];
            }];
        } else if (shouldFinish) {
            [self finishTerminal:attempt];
        }
    } @finally {
        [self releaseWorker];
    }
}

- (void)finishTerminal:(MFDownloadAttempt *)attempt {
    MFOutcomeKind outcome = MFOutcomeNone;
    int attemptIdSnap = 0;
    long long downloadedSnap = 0;
    long long totalSnap = -1;
    NSString *completedPath = nil;
    NSString *completedExt = nil;
    long long completedSize = 0;
    BOOL completedTaggedOk = NO;
    NSString *errCode = nil;
    NSString *errPhase = nil;
    int errHttpStatus = 0;
    BOOL errRetryable = NO;
    BOOL errPartialRetained = NO;
    NSString *errMessage = nil;
    NSString *committedKey = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        if (attempt->terminated) return;
        attempt->terminated = YES;
        outcome = attempt->outcomeKind;
        attemptIdSnap = attempt->attemptId;
        downloadedSnap = attempt->downloaded;
        totalSnap = attempt->total;
        completedPath = attempt->completedPath;
        completedExt = attempt->completedExt;
        completedSize = attempt->completedSize;
        completedTaggedOk = attempt->completedTaggedOk;
        errCode = attempt->errorCode ?: @"unknown";
        errPhase = attempt->errorPhase ?: @"transfer";
        errHttpStatus = attempt->errorHttpStatus;
        errRetryable = attempt->errorRetryable;
        errPartialRetained = attempt->errorPartialRetained;
        errMessage = attempt->errorMessage ?: @"internal";
        committedKey = attempt->committedNameKey;
    }

    // 1. 取消终态先清理 .part，再释放路径与 taskId 占用，防止并发 start 抢到正在删除的同一文件
    if (outcome == MFOutcomeCanceled) {
        unlinkQuietly(attempt->partPath);
    }

    // 2. 按 attempt 实例引用释放路径占用、注销 active 并归还容量
    {
        std::lock_guard<std::mutex> lock(_mu);
        if (_reservedPaths[attempt->partKey] == attempt) {
            [_reservedPaths removeObjectForKey:attempt->partKey];
        }
        if (_reservedPaths[attempt->nameKey] == attempt) {
            [_reservedPaths removeObjectForKey:attempt->nameKey];
        }
        if (committedKey != nil && _reservedPaths[committedKey] == attempt) {
            [_reservedPaths removeObjectForKey:committedKey];
        }
        if (_active[attempt->taskId] == attempt) {
            [_active removeObjectForKey:attempt->taskId];
            if (_activeCount > 0) _activeCount--;
        }
    }

    // 3. 发送唯一终态事件（Completed 先落盘回执再通知 JS）
    NSString *taskIdSnap = attempt->taskId;
    switch (outcome) {
        case MFOutcomeCompleted: {
            MFCompletionReceipt *receipt = [[MFCompletionReceipt alloc] initWithTaskId:taskIdSnap
                                                                            contentKey:attempt->contentKey
                                                                                  path:completedPath
                                                                             extension:completedExt
                                                                             sizeBytes:completedSize
                                                                              taggedOk:completedTaggedOk];
            [_receiptStore writeReceipt:receipt];
            [self emitSafely:^(id<MFDownloadEngineListener> l) {
                [l onProgressWithTaskId:taskIdSnap
                              attemptId:attemptIdSnap
                        downloadedBytes:downloadedSnap
                             totalBytes:totalSnap];
                [l onCompleteWithTaskId:taskIdSnap
                              attemptId:attemptIdSnap
                             contentKey:attempt->contentKey
                                   path:completedPath
                              extension:completedExt
                              sizeBytes:completedSize
                               taggedOk:completedTaggedOk];
            }];
            break;
        }
        case MFOutcomeFailed: {
            [self emitSafely:^(id<MFDownloadEngineListener> l) {
                [l onProgressWithTaskId:taskIdSnap
                              attemptId:attemptIdSnap
                        downloadedBytes:downloadedSnap
                             totalBytes:totalSnap];
                [l onErrorWithTaskId:taskIdSnap
                           attemptId:attemptIdSnap
                                code:errCode
                               phase:errPhase
                          httpStatus:errHttpStatus
                           retryable:errRetryable
                     partialRetained:errPartialRetained
                             message:errMessage];
            }];
            break;
        }
        case MFOutcomeCanceled: {
            [self emitSafely:^(id<MFDownloadEngineListener> l) {
                [l onCanceledWithTaskId:taskIdSnap attemptId:attemptIdSnap];
            }];
            break;
        }
        case MFOutcomeNone:
            break;
    }
}

- (void)emitSafely:(void (^)(id<MFDownloadEngineListener> listener))block {
    id<MFDownloadEngineListener> listener = nil;
    {
        std::lock_guard<std::mutex> lock(_mu);
        listener = _listener;
    }
    if (!listener) return;
    @try {
        block(listener);
    } @catch (NSException *) {
        // JS 桥异常与引擎传输终态严格隔离
    }
}

@end
