//
//  MFReceiptStore.h
//  MusicFree —— 未被 JS 入账的下载完成回执持久化（对齐 Android ReceiptStore.kt）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MFCompletionReceipt : NSObject
@property(nonatomic, copy, readonly) NSString *taskId;
@property(nonatomic, copy, readonly) NSString *contentKey;
@property(nonatomic, copy, readonly) NSString *path;
@property(nonatomic, copy, readonly) NSString *extension;
@property(nonatomic, assign, readonly) long long sizeBytes;
@property(nonatomic, assign, readonly) BOOL taggedOk;

- (instancetype)initWithTaskId:(NSString *)taskId
                    contentKey:(NSString *)contentKey
                          path:(NSString *)path
                     extension:(NSString *)extension
                     sizeBytes:(long long)sizeBytes
                      taggedOk:(BOOL)taggedOk;

- (NSDictionary<NSString *, id> *)toDictionary;
@end

@interface MFReceiptStore : NSObject
/// 默认存储于 <Application Support>/download-receipts（标记不进 iCloud 备份）
- (instancetype)init;
/// 先写 .tmp 再原子 rename；异常静默吞掉，绝不阻塞已发布文件与 onComplete
- (void)writeReceipt:(MFCompletionReceipt *)receipt;
/// 读取所有未入账回执（自动跳过 .tmp 与损坏项，并对 iOS 沙盒容器 UUID 变化做路径重锚定）
- (NSArray<MFCompletionReceipt *> *)listReceipts;
/// JS ackCompletion 后幂等移除回执
- (void)removeReceiptForTaskId:(NSString *)taskId;
@end

NS_ASSUME_NONNULL_END
