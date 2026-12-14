//
//  NativeSharedStorage.mm
//  MusicFree —— SharedStorage TurboModule iOS 实现（New Architecture）
//
//  iOS 无 MediaStore，也无公共「下载」目录；且 app 内部状态（mmkv/、plugins/ 等）在 Documents 根下，
//  不宜开启 UIFileSharingEnabled。故导出文件先拷贝到临时目录，再用系统 UIDocumentPickerViewController
//  （forExportingURLs:asCopy:）由用户选择「文件」App 中的保存位置。
//  定位方向上 iOS 无 content://，URI 到路径是平凡映射，只需还原并校验可读。
//

#import "NativeSharedStorage.h"
#import <UIKit/UIKit.h>

static NSString *const kErrSaveToDownloads = @"E_SAVE_TO_DOWNLOADS";
static NSString *const kErrSaveCancelled = @"E_SAVE_CANCELLED";

static UIViewController *_Nullable MFTopMostViewController(void) {
    UIWindow *keyWindow = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        BOOL isActive = windowScene.activationState == UISceneActivationStateForegroundActive;
        for (UIWindow *window in windowScene.windows) {
            if (window.isKeyWindow) {
                keyWindow = window;
                if (isActive) {
                    break;
                }
            }
        }
        if (keyWindow != nil && isActive) {
            break;
        }
    }
    UIViewController *top = keyWindow.rootViewController;
    while (top.presentedViewController != nil && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

static NSString *MFSanitizedFileName(NSString *fileName) {
    NSString *base = fileName.lastPathComponent;
    if (base.length == 0 || [base isEqualToString:@"."] || [base isEqualToString:@".."]) {
        return @"export.bin";
    }
    return base;
}

@interface MFDocumentExportSession : NSObject <UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate>
@property(nonatomic, strong) NSURL *stagingDir;
@property(nonatomic, copy, nullable) RCTPromiseResolveBlock resolve;
@property(nonatomic, copy, nullable) RCTPromiseRejectBlock reject;
@property(nonatomic, copy, nullable) void (^onFinish)(void);
@property(nonatomic, assign) BOOL settled;
@end

@implementation MFDocumentExportSession

- (void)cleanupAndClear {
    if (self.stagingDir != nil) {
        [[NSFileManager defaultManager] removeItemAtURL:self.stagingDir error:nil];
        self.stagingDir = nil;
    }
    void (^finish)(void) = self.onFinish;
    self.onFinish = nil;
    self.resolve = nil;
    self.reject = nil;
    if (finish != nil) {
        finish();
    }
}

- (void)finishWithURLString:(NSString *)urlString {
    if (self.settled) {
        return;
    }
    self.settled = YES;
    RCTPromiseResolveBlock resolve = self.resolve;
    [self cleanupAndClear];
    if (resolve != nil) {
        resolve(urlString ?: @"");
    }
}

- (void)finishWithErrorCode:(NSString *)code message:(NSString *)message {
    if (self.settled) {
        return;
    }
    self.settled = YES;
    RCTPromiseRejectBlock reject = self.reject;
    [self cleanupAndClear];
    if (reject != nil) {
        reject(code, message, nil);
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    [self finishWithURLString:urls.firstObject.absoluteString ?: @""];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    [self finishWithErrorCode:kErrSaveCancelled message:@"export cancelled"];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    [self finishWithErrorCode:kErrSaveCancelled message:@"export cancelled"];
}

@end

@interface NativeSharedStorage ()
@property(nonatomic, strong, nullable) MFDocumentExportSession *activeExport;
@end

@implementation NativeSharedStorage

RCT_EXPORT_MODULE()

- (void)saveToDownloads:(NSString *)sourcePath
               fileName:(NSString *)fileName
               mimeType:(NSString *)mimeType
                resolve:(RCTPromiseResolveBlock)resolve
                 reject:(RCTPromiseRejectBlock)reject {
    // 拷贝可能是数十 MB，先在后台整理出带目标文件名的临时副本，再回到主线程拉起系统导出面板
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:sourcePath]) {
            reject(kErrSaveToDownloads,
                   [NSString stringWithFormat:@"source file not found: %@", sourcePath],
                   nil);
            return;
        }

        NSURL *stagingDir = [[[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:@"MusicFreeExport" isDirectory:YES]
            URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSError *error = nil;
        if (![fm createDirectoryAtURL:stagingDir
          withIntermediateDirectories:YES
                           attributes:nil
                                error:&error]) {
            reject(kErrSaveToDownloads, error.localizedDescription ?: @"staging dir failed", error);
            return;
        }

        NSURL *stagedFile = [stagingDir URLByAppendingPathComponent:MFSanitizedFileName(fileName)];
        if (![fm copyItemAtURL:[NSURL fileURLWithPath:sourcePath]
                         toURL:stagedFile
                         error:&error]) {
            [fm removeItemAtURL:stagingDir error:nil];
            reject(kErrSaveToDownloads, error.localizedDescription ?: @"copy failed", error);
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.activeExport != nil) {
                [fm removeItemAtURL:stagingDir error:nil];
                reject(kErrSaveToDownloads, @"another export is in progress", nil);
                return;
            }
            UIViewController *presenter = MFTopMostViewController();
            if (presenter == nil) {
                [fm removeItemAtURL:stagingDir error:nil];
                reject(kErrSaveToDownloads, @"no active view controller to present exporter", nil);
                return;
            }

            MFDocumentExportSession *session = [MFDocumentExportSession new];
            session.stagingDir = stagingDir;
            session.resolve = resolve;
            session.reject = reject;
            __weak NativeSharedStorage *weakSelf = self;
            __weak MFDocumentExportSession *weakSession = session;
            session.onFinish = ^{
                NativeSharedStorage *strongSelf = weakSelf;
                MFDocumentExportSession *strongSession = weakSession;
                if (strongSelf != nil && strongSelf.activeExport == strongSession) {
                    strongSelf.activeExport = nil;
                }
            };
            self.activeExport = session;

            UIDocumentPickerViewController *picker =
                [[UIDocumentPickerViewController alloc] initForExportingURLs:@[stagedFile] asCopy:YES];
            picker.delegate = session;
            picker.shouldShowFileExtensions = YES;
            picker.presentationController.delegate = session;
            [presenter presentViewController:picker animated:YES completion:nil];
        });
    });
}

- (void)findReadableFilePath:(NSString *)fileLocation
                     resolve:(RCTPromiseResolveBlock)resolve
                      reject:(RCTPromiseRejectBlock)reject {
    // 无 provider 可查，纯路径判定，开销极小，不必换线程
    NSString *path = nil;
    if ([fileLocation hasPrefix:@"/"]) {
        path = fileLocation;
    } else {
        NSURL *url = [NSURL URLWithString:fileLocation];
        // 仅 file:// 有对应的本地文件；其余 scheme 无路径可言
        if ([url.scheme.lowercaseString isEqualToString:@"file"]) {
            path = url.path;  // 已解码百分号转义
        }
    }
    if (path.length == 0) {
        resolve(@"");
        return;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isReadableFileAtPath:path]) {
        resolve(@"");
        return;
    }
    // 与 Android 的 isFile 对齐：目录、FIFO、设备节点等都不是可读取的音频文件
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
        resolve(@"");
        return;
    }
    // 与 Android 的 canonicalPath 对齐：解符号链接，使同一文件恒得同一路径
    resolve([path stringByResolvingSymlinksInPath]);
}

- (void)findDisplayName:(NSString *)fileLocation
                resolve:(RCTPromiseResolveBlock)resolve
                 reject:(RCTPromiseRejectBlock)reject {
    // 无 provider 可查：只从路径 / file:// 取末段
    NSString *path = nil;
    if ([fileLocation hasPrefix:@"/"]) {
        path = fileLocation;
    } else {
        NSURL *url = [NSURL URLWithString:fileLocation];
        if ([url.scheme.lowercaseString isEqualToString:@"file"]) {
            path = url.path;  // 已解码百分号转义
        }
    }
    resolve(path.lastPathComponent ?: @"");
}

#pragma mark - TurboModule

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params {
    return std::make_shared<facebook::react::NativeSharedStorageSpecJSI>(params);
}

@end
