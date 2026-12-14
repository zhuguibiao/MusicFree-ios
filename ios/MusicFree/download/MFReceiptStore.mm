//
//  MFReceiptStore.mm
//  MusicFree —— 未被 JS 入账的下载完成回执持久化实现
//

#import "MFReceiptStore.h"

#include <fcntl.h>
#include <unistd.h>

namespace {

NSString *const kDirName = @"download-receipts";
NSString *const kTmpSuffix = @".tmp";
constexpr NSUInteger kMaxNameBytes = 255;

bool isSafeFileName(NSString *taskId) {
    if (taskId.length == 0 || [taskId isEqualToString:@"."] || [taskId isEqualToString:@".."]) {
        return false;
    }
    if ([taskId hasSuffix:kTmpSuffix]) return false;
    NSUInteger utf8Len = [taskId lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (utf8Len == 0 || utf8Len > kMaxNameBytes) return false;
    for (NSUInteger i = 0; i < taskId.length; i++) {
        unichar c = [taskId characterAtIndex:i];
        if (c == '/' || c == '\\' || c < 0x20) return false;
    }
    return true;
}

/// 若回执跨过一次覆盖升级 / 7 天重签才在启动期重放，将旧沙盒 Documents 容器 UUID 重锚定到当前容器
NSString *reanchorSandboxDocumentsPath(NSString *path) {
    NSString *currentDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (currentDocs.length == 0 || path.length == 0) return path;

    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression
            regularExpressionWithPattern:@"^(/.*?/(?:Containers/Data/Application/[0-9A-Fa-f-]{36}/Documents|Library/Containers/[0-9A-Fa-f-]{36}/Data/Documents))(/.*)?$"
                                 options:0
                                   error:nil];
    });
    NSTextCheckingResult *m = [regex firstMatchInString:path options:0 range:NSMakeRange(0, path.length)];
    if (!m || m.numberOfRanges < 2) return path;
    NSString *matchedRoot = [path substringWithRange:[m rangeAtIndex:1]];
    if ([matchedRoot isEqualToString:currentDocs]) return path;
    NSRange suffixRange = [m rangeAtIndex:2];
    NSString *suffix = suffixRange.location != NSNotFound ? [path substringWithRange:suffixRange] : @"";
    return [currentDocs stringByAppendingString:suffix];
}

void fsyncFilePath(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        (void)fsync(fd);
        close(fd);
    }
}

}  // namespace

@implementation MFCompletionReceipt

- (instancetype)initWithTaskId:(NSString *)taskId
                    contentKey:(NSString *)contentKey
                          path:(NSString *)path
                     extension:(NSString *)extension
                     sizeBytes:(long long)sizeBytes
                      taggedOk:(BOOL)taggedOk {
    if (self = [super init]) {
        _taskId = [taskId copy];
        _contentKey = [contentKey copy];
        _path = [path copy];
        _extension = [extension copy];
        _sizeBytes = sizeBytes;
        _taggedOk = taggedOk;
    }
    return self;
}

- (NSDictionary<NSString *, id> *)toDictionary {
    return @{
        @"taskId" : self.taskId,
        @"contentKey" : self.contentKey,
        @"path" : self.path,
        @"extension" : self.extension,
        @"sizeBytes" : @((double)self.sizeBytes),
        @"taggedOk" : @(self.taggedOk),
    };
}

@end

@implementation MFReceiptStore {
    NSString *_dirPath;
}

- (instancetype)init {
    if (self = [super init]) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *appSupport = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *dirURL = [appSupport URLByAppendingPathComponent:kDirName isDirectory:YES];
        if (dirURL != nil) {
            [fm createDirectoryAtURL:dirURL withIntermediateDirectories:YES attributes:nil error:nil];
            [dirURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
            _dirPath = [dirURL.path copy];
        }
    }
    return self;
}

- (nullable NSString *)filePathForTaskId:(NSString *)taskId {
    if (_dirPath.length == 0 || !isSafeFileName(taskId)) return nil;
    return [_dirPath stringByAppendingPathComponent:taskId];
}

- (void)writeReceipt:(MFCompletionReceipt *)receipt {
    NSString *target = [self filePathForTaskId:receipt.taskId];
    if (!target) return;
    @try {
        NSData *json = [NSJSONSerialization dataWithJSONObject:[receipt toDictionary] options:0 error:nil];
        if (json.length == 0) return;
        NSString *tmp = [target stringByAppendingString:kTmpSuffix];
        if (![json writeToFile:tmp options:0 error:nil]) {
            unlink(tmp.fileSystemRepresentation);
            return;
        }
        fsyncFilePath(tmp);
        if (rename(tmp.fileSystemRepresentation, target.fileSystemRepresentation) != 0) {
            unlink(tmp.fileSystemRepresentation);
        }
    } @catch (NSException *) {
        // 回执仅承担跨崩溃补偿，任何异常不影响当次下载成功通知
    }
}

- (NSArray<MFCompletionReceipt *> *)listReceipts {
    if (_dirPath.length == 0) return @[];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:_dirPath error:nil];
    if (names.count == 0) return @[];

    NSMutableArray<MFCompletionReceipt *> *out = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."] || [name hasSuffix:kTmpSuffix]) continue;
        NSString *fullPath = [_dirPath stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:fullPath];
        if (data.length == 0) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *dict = (NSDictionary *)obj;
        NSString *taskId = dict[@"taskId"];
        NSString *contentKey = dict[@"contentKey"];
        NSString *path = dict[@"path"];
        NSString *extension = dict[@"extension"];
        NSNumber *sizeBytes = dict[@"sizeBytes"];
        NSNumber *taggedOk = dict[@"taggedOk"];
        if (![taskId isKindOfClass:[NSString class]] || taskId.length == 0 ||
            ![contentKey isKindOfClass:[NSString class]] || contentKey.length == 0 ||
            ![path isKindOfClass:[NSString class]] || path.length == 0 ||
            ![extension isKindOfClass:[NSString class]] || extension.length == 0 ||
            ![sizeBytes isKindOfClass:[NSNumber class]] ||
            ![taggedOk isKindOfClass:[NSNumber class]]) {
            continue;
        }
        [out addObject:[[MFCompletionReceipt alloc] initWithTaskId:taskId
                                                        contentKey:contentKey
                                                              path:reanchorSandboxDocumentsPath(path)
                                                         extension:extension
                                                         sizeBytes:sizeBytes.longLongValue
                                                          taggedOk:taggedOk.boolValue]];
    }
    return out;
}

- (void)removeReceiptForTaskId:(NSString *)taskId {
    NSString *target = [self filePathForTaskId:taskId];
    if (!target) return;
    unlink(target.fileSystemRepresentation);
}

@end
