//
//  MFAudioEqualizer.mm
//  MusicFree —— iOS 实时多段均衡器实现（MTAudioProcessingTap + kAudioUnitSubType_NBandEQ）
//

#import "MFAudioEqualizer.h"

#import <AudioToolbox/AudioToolbox.h>
#import <MediaToolbox/MediaToolbox.h>
#import <objc/runtime.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {

constexpr int kBandCount = 5;
constexpr int32_t kMinGainMb = -1500;  // -15.0 dB
constexpr int32_t kMaxGainMb = 1500;   // +15.0 dB
constexpr UInt32 kMaxSupportedChannels = 8;

/// 对齐 Android 标准 5 段均衡器中心频率（Hz）：60Hz / 230Hz / 910Hz / 3.6k / 14k
constexpr int32_t kBandCenterFreqsHz[kBandCount] = {60, 230, 910, 3600, 14000};
/// 倍频程带宽：覆盖相邻约 2 倍频程间隔的 5 个频段，过渡平滑
constexpr AudioUnitParameterValue kBandWidthOctaves = 1.8f;

struct PresetDef {
    const char *name;
    int32_t gainsMb[kBandCount];
};

/// 对齐 Android AOSP Equalizer 标准预设（英文原名直接命中 JS useEqualizerPresetLabel 本地化映射）
constexpr PresetDef kPresets[] = {
    {"Normal", {300, 0, 0, 0, 300}},
    {"Classical", {500, 300, -200, 400, 400}},
    {"Dance", {600, 0, 200, 400, 100}},
    {"Folk", {300, 0, 0, 200, -100}},
    {"Heavy Metal", {400, 100, 900, 300, 0}},
    {"Hip Hop", {500, 300, 0, 100, 300}},
    {"Jazz", {400, 200, -200, 200, 500}},
    {"Pop", {-100, 200, 500, 100, -200}},
    {"Rock", {500, 300, -100, 300, 500}},
};
constexpr size_t kPresetCount = sizeof(kPresets) / sizeof(kPresets[0]);

/// 静态存储期的全局无锁控制态：永不销毁，彻底隔离 AVPlayerItem / Tap 异步析构时序
struct SharedEqState {
    std::atomic<bool> enabled{false};
    std::atomic<int32_t> gainsMb[kBandCount]{0, 0, 0, 0, 0};
    std::atomic<uint64_t> revision{1};
};

SharedEqState sSharedState;

enum class PcmSampleKind {
    Unsupported = 0,
    Float32NonInterleaved,
    Float32Interleaved,
    Int16NonInterleaved,
    Int16Interleaved,
};

/// 单个 MTAudioProcessingTap 独占的实时上下文（init 创建、prepare 预分配缓冲、finalize 销毁）
struct TapContext {
    AudioUnit au = nullptr;
    bool ready = false;
    bool wasActive = false;
    bool allZero = true;
    uint64_t appliedRevision = 0;
    Float64 sampleTime = 0.0;

    UInt32 channels = 0;
    CMItemCount maxFrames = 0;
    UInt32 currentFrames = 0;
    PcmSampleKind sampleKind = PcmSampleKind::Unsupported;
    bool bandValidForSampleRate[kBandCount]{false, false, false, false, false};

    std::vector<std::vector<float>> inChannels;
    std::vector<std::vector<float>> outChannels;
    AudioBufferList *auOutputABL = nullptr;

    void teardownPrepareState() {
        ready = false;
        wasActive = false;
        if (au != nullptr) {
            AudioUnitUninitialize(au);
            AudioComponentInstanceDispose(au);
            au = nullptr;
        }
        if (auOutputABL != nullptr) {
            std::free(auOutputABL);
            auOutputABL = nullptr;
        }
        inChannels.clear();
        outChannels.clear();
        channels = 0;
        maxFrames = 0;
        currentFrames = 0;
        sampleKind = PcmSampleKind::Unsupported;
    }

    ~TapContext() { teardownPrepareState(); }
};

AudioBufferList *allocAudioBufferList(UInt32 channels) {
    size_t bytes = offsetof(AudioBufferList, mBuffers) + (size_t)channels * sizeof(AudioBuffer);
    auto *abl = static_cast<AudioBufferList *>(std::calloc(1, bytes));
    if (abl != nullptr) {
        abl->mNumberBuffers = channels;
    }
    return abl;
}

OSStatus auInputRenderCallback(void *inRefCon,
                               AudioUnitRenderActionFlags * /*ioActionFlags*/,
                               const AudioTimeStamp * /*inTimeStamp*/,
                               UInt32 /*inBusNumber*/,
                               UInt32 inNumberFrames,
                               AudioBufferList *ioData) {
    auto *ctx = static_cast<TapContext *>(inRefCon);
    if (ctx == nullptr || ioData == nullptr || inNumberFrames > ctx->currentFrames ||
        ioData->mNumberBuffers != ctx->channels) {
        return kAudio_ParamError;
    }
    UInt32 byteCount = inNumberFrames * static_cast<UInt32>(sizeof(float));
    for (UInt32 ch = 0; ch < ctx->channels; ++ch) {
        ioData->mBuffers[ch].mNumberChannels = 1;
        ioData->mBuffers[ch].mDataByteSize = byteCount;
        ioData->mBuffers[ch].mData = ctx->inChannels[ch].data();
    }
    return noErr;
}

void syncParametersIfNeeded(TapContext *ctx) {
    uint64_t rev = sSharedState.revision.load(std::memory_order_acquire);
    if (rev == ctx->appliedRevision) {
        return;
    }
    bool allZero = true;
    for (int i = 0; i < kBandCount; ++i) {
        int32_t mb = sSharedState.gainsMb[i].load(std::memory_order_relaxed);
        if (mb != 0) {
            allZero = false;
        }
        if (ctx->bandValidForSampleRate[i]) {
            auto gainDb = static_cast<AudioUnitParameterValue>(mb) / 100.0f;
            AudioUnitSetParameter(ctx->au,
                                  static_cast<AudioUnitParameterID>(kAUNBandEQParam_Gain + i),
                                  kAudioUnitScope_Global,
                                  0,
                                  gainDb,
                                  0);
        }
    }
    ctx->allZero = allZero;
    ctx->appliedRevision = rev;
}

PcmSampleKind classifyFormat(const AudioStreamBasicDescription &asbd) {
    if (asbd.mFormatID != kAudioFormatLinearPCM) {
        return PcmSampleKind::Unsupported;
    }
    // 仅处理本机字节序紧致 PCM（iOS MediaToolbox 标准解码格式）
    if ((asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0) {
        return PcmSampleKind::Unsupported;
    }
    bool nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    if ((asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && asbd.mBitsPerChannel == 32) {
        return nonInterleaved ? PcmSampleKind::Float32NonInterleaved : PcmSampleKind::Float32Interleaved;
    }
    if ((asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 && asbd.mBitsPerChannel == 16) {
        return nonInterleaved ? PcmSampleKind::Int16NonInterleaved : PcmSampleKind::Int16Interleaved;
    }
    return PcmSampleKind::Unsupported;
}

bool unpackToPlanarFloat(const AudioBufferList *src, TapContext *ctx, UInt32 frames) {
    UInt32 chCount = ctx->channels;
    switch (ctx->sampleKind) {
        case PcmSampleKind::Float32NonInterleaved: {
            if (src->mNumberBuffers < chCount) return false;
            size_t bytes = (size_t)frames * sizeof(float);
            for (UInt32 ch = 0; ch < chCount; ++ch) {
                const void *p = src->mBuffers[ch].mData;
                if (p == nullptr || src->mBuffers[ch].mDataByteSize < bytes) return false;
                std::memcpy(ctx->inChannels[ch].data(), p, bytes);
            }
            return true;
        }
        case PcmSampleKind::Float32Interleaved: {
            if (src->mNumberBuffers < 1 || src->mBuffers[0].mData == nullptr) return false;
            size_t needed = (size_t)frames * chCount * sizeof(float);
            if (src->mBuffers[0].mDataByteSize < needed) return false;
            const auto *interleaved = static_cast<const float *>(src->mBuffers[0].mData);
            for (UInt32 f = 0; f < frames; ++f) {
                size_t base = (size_t)f * chCount;
                for (UInt32 ch = 0; ch < chCount; ++ch) {
                    ctx->inChannels[ch][f] = interleaved[base + ch];
                }
            }
            return true;
        }
        case PcmSampleKind::Int16NonInterleaved: {
            if (src->mNumberBuffers < chCount) return false;
            constexpr float kScale = 1.0f / 32768.0f;
            size_t bytes = (size_t)frames * sizeof(int16_t);
            for (UInt32 ch = 0; ch < chCount; ++ch) {
                const auto *s = static_cast<const int16_t *>(src->mBuffers[ch].mData);
                if (s == nullptr || src->mBuffers[ch].mDataByteSize < bytes) return false;
                float *dst = ctx->inChannels[ch].data();
                for (UInt32 f = 0; f < frames; ++f) {
                    dst[f] = static_cast<float>(s[f]) * kScale;
                }
            }
            return true;
        }
        case PcmSampleKind::Int16Interleaved: {
            if (src->mNumberBuffers < 1 || src->mBuffers[0].mData == nullptr) return false;
            size_t needed = (size_t)frames * chCount * sizeof(int16_t);
            if (src->mBuffers[0].mDataByteSize < needed) return false;
            constexpr float kScale = 1.0f / 32768.0f;
            const auto *interleaved = static_cast<const int16_t *>(src->mBuffers[0].mData);
            for (UInt32 f = 0; f < frames; ++f) {
                size_t base = (size_t)f * chCount;
                for (UInt32 ch = 0; ch < chCount; ++ch) {
                    ctx->inChannels[ch][f] = static_cast<float>(interleaved[base + ch]) * kScale;
                }
            }
            return true;
        }
        case PcmSampleKind::Unsupported:
            return false;
    }
    return false;
}

void packFromPlanarFloat(const TapContext *ctx, AudioBufferList *dst, UInt32 frames) {
    UInt32 chCount = ctx->channels;
    switch (ctx->sampleKind) {
        case PcmSampleKind::Float32NonInterleaved: {
            size_t bytes = (size_t)frames * sizeof(float);
            for (UInt32 ch = 0; ch < chCount; ++ch) {
                std::memcpy(dst->mBuffers[ch].mData, ctx->outChannels[ch].data(), bytes);
            }
            break;
        }
        case PcmSampleKind::Float32Interleaved: {
            auto *interleaved = static_cast<float *>(dst->mBuffers[0].mData);
            for (UInt32 f = 0; f < frames; ++f) {
                size_t base = (size_t)f * chCount;
                for (UInt32 ch = 0; ch < chCount; ++ch) {
                    interleaved[base + ch] = ctx->outChannels[ch][f];
                }
            }
            break;
        }
        case PcmSampleKind::Int16NonInterleaved: {
            for (UInt32 ch = 0; ch < chCount; ++ch) {
                auto *s = static_cast<int16_t *>(dst->mBuffers[ch].mData);
                const float *src = ctx->outChannels[ch].data();
                for (UInt32 f = 0; f < frames; ++f) {
                    float clamped = std::clamp(src[f], -1.0f, 1.0f);
                    s[f] = static_cast<int16_t>(std::lrintf(clamped * 32767.0f));
                }
            }
            break;
        }
        case PcmSampleKind::Int16Interleaved: {
            auto *interleaved = static_cast<int16_t *>(dst->mBuffers[0].mData);
            for (UInt32 f = 0; f < frames; ++f) {
                size_t base = (size_t)f * chCount;
                for (UInt32 ch = 0; ch < chCount; ++ch) {
                    float clamped = std::clamp(ctx->outChannels[ch][f], -1.0f, 1.0f);
                    interleaved[base + ch] = static_cast<int16_t>(std::lrintf(clamped * 32767.0f));
                }
            }
            break;
        }
        case PcmSampleKind::Unsupported:
            break;
    }
}

#pragma mark - MTAudioProcessingTap C 回调（实时线程安全）

void tapInitCallback(MTAudioProcessingTapRef /*tap*/, void * /*clientInfo*/, void **tapStorageOut) {
    *tapStorageOut = new TapContext();
}

void tapFinalizeCallback(MTAudioProcessingTapRef tap) {
    auto *ctx = static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
    delete ctx;
}

void tapPrepareCallback(MTAudioProcessingTapRef tap,
                        CMItemCount maxFrames,
                        const AudioStreamBasicDescription *processingFormat) {
    auto *ctx = static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
    if (ctx == nullptr) return;
    // prepare 在生命周期内可能被系统重入调用：先完整释放旧实例与缓冲
    ctx->teardownPrepareState();

    if (processingFormat == nullptr || maxFrames <= 0 || processingFormat->mSampleRate <= 0.0 ||
        processingFormat->mChannelsPerFrame == 0 || processingFormat->mChannelsPerFrame > kMaxSupportedChannels) {
        return;
    }
    PcmSampleKind kind = classifyFormat(*processingFormat);
    if (kind == PcmSampleKind::Unsupported) {
        return;
    }

    AudioComponentDescription desc = {};
    desc.componentType = kAudioUnitType_Effect;
    desc.componentSubType = kAudioUnitSubType_NBandEQ;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
    if (comp == nullptr) return;

    AudioUnit au = nullptr;
    if (AudioComponentInstanceNew(comp, &au) != noErr || au == nullptr) {
        return;
    }

    UInt32 channels = processingFormat->mChannelsPerFrame;
    // AUNBandEQ 标准流格式：32-bit native float non-interleaved PCM
    AudioStreamBasicDescription auFormat = {};
    auFormat.mSampleRate = processingFormat->mSampleRate;
    auFormat.mFormatID = kAudioFormatLinearPCM;
    auFormat.mFormatFlags = static_cast<AudioFormatFlags>(kAudioFormatFlagsNativeFloatPacked) |
                            static_cast<AudioFormatFlags>(kAudioFormatFlagIsNonInterleaved);
    auFormat.mBytesPerPacket = static_cast<UInt32>(sizeof(float));
    auFormat.mFramesPerPacket = 1;
    auFormat.mBytesPerFrame = static_cast<UInt32>(sizeof(float));
    auFormat.mChannelsPerFrame = channels;
    auFormat.mBitsPerChannel = 32;

    UInt32 bandCountProp = static_cast<UInt32>(kBandCount);
    UInt32 maxFramesProp = static_cast<UInt32>(maxFrames);
    AURenderCallbackStruct renderCb = {};
    renderCb.inputProc = auInputRenderCallback;
    renderCb.inputProcRefCon = ctx;

    bool ok =
        AudioUnitSetProperty(au, kAUNBandEQProperty_NumberOfBands, kAudioUnitScope_Global, 0,
                             &bandCountProp, sizeof(bandCountProp)) == noErr &&
        AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                             &auFormat, sizeof(auFormat)) == noErr &&
        AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                             &auFormat, sizeof(auFormat)) == noErr &&
        AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                             &maxFramesProp, sizeof(maxFramesProp)) == noErr &&
        AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                             &renderCb, sizeof(renderCb)) == noErr;
    if (!ok) {
        AudioComponentInstanceDispose(au);
        return;
    }

    // 初始化各频段：中心频率超出当前采样率 Nyquist（0.48 * sampleRate）的频段自动置 Bypass，防止低采样率有声书报错
    double nyquistGuardHz = processingFormat->mSampleRate * 0.48;
    for (int i = 0; i < kBandCount; ++i) {
        bool valid = static_cast<double>(kBandCenterFreqsHz[i]) < nyquistGuardHz;
        ctx->bandValidForSampleRate[i] = valid;
        if (valid) {
            AudioUnitSetParameter(au, static_cast<AudioUnitParameterID>(kAUNBandEQParam_FilterType + i),
                                  kAudioUnitScope_Global, 0, kAUNBandEQFilterType_Parametric, 0);
            AudioUnitSetParameter(au, static_cast<AudioUnitParameterID>(kAUNBandEQParam_Frequency + i),
                                  kAudioUnitScope_Global, 0, static_cast<AudioUnitParameterValue>(kBandCenterFreqsHz[i]), 0);
            AudioUnitSetParameter(au, static_cast<AudioUnitParameterID>(kAUNBandEQParam_Bandwidth + i),
                                  kAudioUnitScope_Global, 0, kBandWidthOctaves, 0);
            AudioUnitSetParameter(au, static_cast<AudioUnitParameterID>(kAUNBandEQParam_Gain + i),
                                  kAudioUnitScope_Global, 0, 0.0f, 0);
            AudioUnitSetParameter(au, static_cast<AudioUnitParameterID>(kAUNBandEQParam_BypassBand + i),
                                  kAudioUnitScope_Global, 0, 0.0f, 0);
        } else {
            AudioUnitSetParameter(au, static_cast<AudioUnitParameterID>(kAUNBandEQParam_BypassBand + i),
                                  kAudioUnitScope_Global, 0, 1.0f, 0);
        }
    }

    if (AudioUnitInitialize(au) != noErr) {
        AudioComponentInstanceDispose(au);
        return;
    }

    AudioBufferList *outABL = allocAudioBufferList(channels);
    if (outABL == nullptr) {
        AudioUnitUninitialize(au);
        AudioComponentInstanceDispose(au);
        return;
    }

    ctx->au = au;
    ctx->auOutputABL = outABL;
    ctx->channels = channels;
    ctx->maxFrames = maxFrames;
    ctx->sampleKind = kind;
    ctx->appliedRevision = 0;
    ctx->sampleTime = 0.0;
    ctx->inChannels.assign(channels, std::vector<float>((size_t)maxFrames, 0.0f));
    ctx->outChannels.assign(channels, std::vector<float>((size_t)maxFrames, 0.0f));
    ctx->ready = true;
}

void tapUnprepareCallback(MTAudioProcessingTapRef tap) {
    auto *ctx = static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
    if (ctx != nullptr) {
        ctx->teardownPrepareState();
    }
}

void tapProcessCallback(MTAudioProcessingTapRef tap,
                        CMItemCount numberFrames,
                        MTAudioProcessingTapFlags /*flags*/,
                        AudioBufferList *bufferListInOut,
                        CMItemCount *numberFramesOut,
                        MTAudioProcessingTapFlags *flagsOut) {
    if (bufferListInOut == nullptr || numberFramesOut == nullptr) return;
    *numberFramesOut = 0;

    MTAudioProcessingTapFlags srcFlags = 0;
    CMItemCount srcFrames = 0;
    OSStatus status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut,
                                                         &srcFlags, nullptr, &srcFrames);
    if (flagsOut != nullptr) *flagsOut = srcFlags;
    if (status != noErr || srcFrames <= 0) return;
    *numberFramesOut = srcFrames;

    auto *ctx = static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
    if (ctx == nullptr || !ctx->ready || srcFrames > ctx->maxFrames) {
        return;
    }

    bool enabled = sSharedState.enabled.load(std::memory_order_relaxed);
    if (!enabled) {
        if (ctx->wasActive) {
            AudioUnitReset(ctx->au, kAudioUnitScope_Global, 0);
            ctx->wasActive = false;
        }
        return;  // 零开销原声直通
    }

    syncParametersIfNeeded(ctx);
    if (ctx->allZero) {
        if (ctx->wasActive) {
            AudioUnitReset(ctx->au, kAudioUnitScope_Global, 0);
            ctx->wasActive = false;
        }
        return;  // 全 0 dB 平直曲线：同样零开销直通
    }

    // 起播或 seek 后清空滤波器历史延迟线，避免残留采样引起瞬态杂音
    if (!ctx->wasActive || (srcFlags & kMTAudioProcessingTapFlag_StartOfStream) != 0) {
        AudioUnitReset(ctx->au, kAudioUnitScope_Global, 0);
    }
    ctx->wasActive = true;

    auto frames = static_cast<UInt32>(srcFrames);
    if (!unpackToPlanarFloat(bufferListInOut, ctx, frames)) {
        return;
    }
    ctx->currentFrames = frames;

    UInt32 outBytes = frames * static_cast<UInt32>(sizeof(float));
    ctx->auOutputABL->mNumberBuffers = ctx->channels;
    for (UInt32 ch = 0; ch < ctx->channels; ++ch) {
        ctx->auOutputABL->mBuffers[ch].mNumberChannels = 1;
        ctx->auOutputABL->mBuffers[ch].mDataByteSize = outBytes;
        ctx->auOutputABL->mBuffers[ch].mData = ctx->outChannels[ch].data();
    }

    AudioUnitRenderActionFlags actionFlags = 0;
    AudioTimeStamp ts = {};
    ts.mFlags = kAudioTimeStampSampleTimeValid;
    ts.mSampleTime = ctx->sampleTime;
    ctx->sampleTime += static_cast<Float64>(frames);

    if (AudioUnitRender(ctx->au, &actionFlags, &ts, 0, frames, ctx->auOutputABL) == noErr) {
        packFromPlanarFloat(ctx, bufferListInOut, frames);
    }
}

static const void *kMFEqMixLoadingKey = &kMFEqMixLoadingKey;

AVAudioMix *_Nullable buildAudioMixForTracks(NSArray<AVAssetTrack *> *tracks) {
    if (tracks.count == 0) return nil;
    NSMutableArray<AVAudioMixInputParameters *> *inputParams = [NSMutableArray arrayWithCapacity:tracks.count];
    for (AVAssetTrack *track in tracks) {
        if (![track.mediaType isEqualToString:AVMediaTypeAudio]) continue;
        // 按 MTAudioProcessingTap.h 64 位对齐要求：用逐字段赋值初始化回调结构体，禁止全局静态常量初始化
        MTAudioProcessingTapCallbacks callbacks;
        std::memset(&callbacks, 0, sizeof(callbacks));
        callbacks.version = kMTAudioProcessingTapCallbacksVersion_0;
        callbacks.clientInfo = nullptr;
        callbacks.init = tapInitCallback;
        callbacks.finalize = tapFinalizeCallback;
        callbacks.prepare = tapPrepareCallback;
        callbacks.unprepare = tapUnprepareCallback;
        callbacks.process = tapProcessCallback;

        MTAudioProcessingTapRef tap = nullptr;
        OSStatus status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap);
        if (status != noErr || tap == nullptr) continue;

        AVMutableAudioMixInputParameters *params =
            [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
        params.audioTapProcessor = tap;
        CFRelease(tap);  // 平衡 Create 的 +1 引用计数
        [inputParams addObject:params];
    }
    if (inputParams.count == 0) return nil;
    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = inputParams;
    return mix;
}

}  // namespace

@implementation MFAudioEqualizer

+ (instancetype)shared {
    static MFAudioEqualizer *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[MFAudioEqualizer alloc] init];
    });
    return instance;
}

- (NSArray<NSDictionary<NSString *, NSNumber *> *> *)bands {
    NSMutableArray<NSDictionary<NSString *, NSNumber *> *> *list =
        [NSMutableArray arrayWithCapacity:kBandCount];
    for (int i = 0; i < kBandCount; ++i) {
        int32_t gain = sSharedState.gainsMb[i].load(std::memory_order_acquire);
        [list addObject:@{
            @"index" : @(i),
            @"centerFreq" : @(kBandCenterFreqsHz[i]),
            @"gain" : @(gain),
            @"minGain" : @(kMinGainMb),
            @"maxGain" : @(kMaxGainMb),
        }];
    }
    return list;
}

- (BOOL)setBandIndex:(NSInteger)index gainMillibel:(NSInteger)millibel {
    if (index < 0 || index >= kBandCount) {
        return NO;
    }
    auto clamped = static_cast<int32_t>(
        std::clamp<NSInteger>(millibel, kMinGainMb, kMaxGainMb));
    sSharedState.gainsMb[index].store(clamped, std::memory_order_relaxed);
    sSharedState.revision.fetch_add(1, std::memory_order_release);
    return YES;
}

- (void)setEnabled:(BOOL)enabled {
    sSharedState.enabled.store(enabled ? true : false, std::memory_order_release);
}

- (NSArray<NSString *> *)presets {
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:kPresetCount];
    for (size_t i = 0; i < kPresetCount; ++i) {
        [names addObject:[NSString stringWithUTF8String:kPresets[i].name]];
    }
    return names;
}

- (void)usePreset:(NSString *)name {
    if (name.length == 0) return;
    const char *target = name.UTF8String;
    if (target == nullptr) return;
    for (size_t i = 0; i < kPresetCount; ++i) {
        if (std::strcmp(kPresets[i].name, target) == 0) {
            for (int b = 0; b < kBandCount; ++b) {
                sSharedState.gainsMb[b].store(kPresets[i].gainsMb[b], std::memory_order_relaxed);
            }
            sSharedState.revision.fetch_add(1, std::memory_order_release);
            return;
        }
    }
}

- (void)attachToPlayerItemIfNeeded:(AVPlayerItem *)item isHLS:(BOOL)isHLS {
    if (item == nil || isHLS || item.audioMix != nil) {
        return;
    }
    // 优先直接取已就绪 AVPlayerItemTrack 上的 assetTrack（主线程零阻塞、无废弃 API 调用）
    NSMutableArray<AVAssetTrack *> *readyAudioTracks = [NSMutableArray array];
    for (AVPlayerItemTrack *itemTrack in item.tracks) {
        AVAssetTrack *assetTrack = itemTrack.assetTrack;
        if (assetTrack != nil && [assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) {
            [readyAudioTracks addObject:assetTrack];
        }
    }
    if (readyAudioTracks.count > 0) {
        AVAudioMix *mix = buildAudioMixForTracks(readyAudioTracks);
        if (mix != nil) {
            item.audioMix = mix;
        }
        return;
    }

    // 兜底：若 item.tracks 尚未填入 assetTrack，异步加载音频轨（同一 item 防重复发起）
    if ([objc_getAssociatedObject(item, kMFEqMixLoadingKey) boolValue]) {
        return;
    }
    objc_setAssociatedObject(item, kMFEqMixLoadingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak AVPlayerItem *weakItem = item;
    [item.asset loadTracksWithMediaType:AVMediaTypeAudio
                      completionHandler:^(NSArray<AVAssetTrack *> *_Nullable tracks, NSError *_Nullable error) {
        if (error != nil || tracks.count == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            AVPlayerItem *strongItem = weakItem;
            if (strongItem == nil || strongItem.audioMix != nil) return;
            AVAudioMix *mix = buildAudioMixForTracks(tracks);
            if (mix != nil) {
                strongItem.audioMix = mix;
            }
        });
    }];
}

@end
