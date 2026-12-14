//
//  MFAudioEqualizer.h
//  MusicFree —— iOS 实时多段均衡器（MTAudioProcessingTap + Apple AUNBandEQ）
//
//  设计要点：
//   - 控制面（主线程）：维护 5 段增益（millibel，[-1500, +1500]）、开关与 9 套 AOSP 标准预设，
//     变更通过静态生命周期 C++ `std::atomic` 状态发布，与 AVPlayerItem / Tap 生命周期完全解耦（零悬挂指针风险）。
//   - 渲染面（实时音频线程）：`MTAudioProcessingTap` 回调内零锁、零堆内存分配、零 ObjC 消息发送；
//     关闭态或全 0 dB 平直曲线直接零开销原样直通；开启且非零时经预分配缓冲喂给 Apple `kAudioUnitSubType_NBandEQ` 滤波。
//   - 挂载策略：在非 HLS 的 `AVPlayerItem` 就绪时为音频轨挂载 `AVAudioMix`（同时覆盖当前曲与预取下一曲无缝晋升）；
//     HLS（.m3u8）无独立本地音频轨，自动跳过挂载、原声直出。
//

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MFAudioEqualizer : NSObject

+ (instancetype)shared;

/// 返回全部频段快照（字典含 index / centerFreq / gain / minGain / maxGain，单位 Hz 与 millibel）
- (NSArray<NSDictionary<NSString *, NSNumber *> *> *)bands;

/// 设置单个频段增益（millibel，自动 clamp 到 [-1500, 1500]）；index 越界返回 NO
- (BOOL)setBandIndex:(NSInteger)index gainMillibel:(NSInteger)millibel;

/// 开启 / 关闭均衡器（状态保留，关闭时实时渲染线程立即旁路直通）
- (void)setEnabled:(BOOL)enabled;

/// 内置预设英文原名列表（对齐 Android AOSP 与 JS useEqualizerPresetLabel 本地化映射表）
- (NSArray<NSString *> *)presets;

/// 按预设名套用曲线；未知预设名为 no-op
- (void)usePreset:(NSString *)name;

/// 为已就绪的 AVPlayerItem 挂载均衡器 audioMix（幂等；HLS 或已挂载过则跳过）
- (void)attachToPlayerItemIfNeeded:(AVPlayerItem *)item isHLS:(BOOL)isHLS;

@end

NS_ASSUME_NONNULL_END
