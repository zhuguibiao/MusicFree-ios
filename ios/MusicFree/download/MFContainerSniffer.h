//
//  MFContainerSniffer.h
//  MusicFree —— 下载音频文件头魔数嗅探与错误文本拦截（对齐 Android ContainerSniffer.kt）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MFSniffKind) {
    /// 识别出已知音频容器，extension 为小写无点扩展名（如 mp3 / flac / m4a / opus）
    MFSniffKindAudio = 0,
    /// 明确不是音频（HTTP 200 但实际返回 JSON / HTML / XML / 纯文本错误页）
    MFSniffKindNotAudio = 1,
    /// 未命中已知魔数但亦非纯文本，交由调用方按 Content-Type / URL 后缀回退
    MFSniffKindUnknown = 2,
};

@interface MFSniffOutcome : NSObject
@property(nonatomic, assign, readonly) MFSniffKind kind;
@property(nonatomic, copy, nullable, readonly) NSString *extension;
+ (instancetype)audioWithExtension:(NSString *)extension;
+ (instancetype)notAudio;
+ (instancetype)unknown;
@end

@interface MFContainerSniffer : NSObject
/// 读取文件前 64 字节（遇到前置 ID3v2 先按 synchsafe 跳过整个 tag 再嗅探真实容器）
+ (MFSniffOutcome *)sniffFileAtPath:(NSString *)path;
@end

NS_ASSUME_NONNULL_END
