//
//  MFContainerSniffer.mm
//  MusicFree —— 下载音频文件头魔数嗅探实现（对齐 Android ContainerSniffer.kt + fMP4 styp 兼容）
//

#import "MFContainerSniffer.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cstring>
#include <vector>

namespace {

constexpr size_t kHeaderBytes = 64;

bool readBytesAt(int fd, off_t offset, size_t maxLen, std::vector<uint8_t> *out) {
    out->assign(maxLen, 0);
    size_t total = 0;
    while (total < maxLen) {
        ssize_t n = pread(fd, out->data() + total, maxLen - total, offset + (off_t)total);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) break;
        total += (size_t)n;
    }
    if (total == 0) return false;
    out->resize(total);
    return true;
}

bool matchBytes(const std::vector<uint8_t> &b, size_t offset, const uint8_t *sig, size_t sigLen) {
    return b.size() >= offset + sigLen && std::memcmp(b.data() + offset, sig, sigLen) == 0;
}

bool matchAscii(const std::vector<uint8_t> &b, size_t offset, const char *sig) {
    return matchBytes(b, offset, reinterpret_cast<const uint8_t *>(sig), std::strlen(sig));
}

bool containsAscii(const std::vector<uint8_t> &b, const char *needle) {
    size_t nLen = std::strlen(needle);
    if (nLen == 0 || b.size() < nLen) return false;
    for (size_t i = 0; i <= b.size() - nLen; i++) {
        if (std::memcmp(b.data() + i, needle, nLen) == 0) return true;
    }
    return false;
}

bool isAsciiSpace(uint8_t c) {
    return c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;
}

bool isAsciiPrintable(uint8_t c) {
    return c >= 0x20 && c <= 0x7E;
}

/// 解析 10 字节 ID3v2 头，返回整个 tag 的字节长度；非法版本或非 synchsafe 返回 -1
off_t parseId3v2TotalSize(const std::vector<uint8_t> &head) {
    if (head.size() < 10) return -1;
    if (head[3] == 0xFF) return -1;
    for (size_t i = 6; i <= 9; i++) {
        if ((head[i] & 0x80) != 0) return -1;
    }
    uint32_t size = ((uint32_t)(head[6] & 0x7F) << 21) |
                    ((uint32_t)(head[7] & 0x7F) << 14) |
                    ((uint32_t)(head[8] & 0x7F) << 7) |
                    (uint32_t)(head[9] & 0x7F);
    uint32_t footer = (head[5] & 0x10) != 0 ? 10 : 0;
    return (off_t)(10 + size + footer);
}

NSString *_Nullable detectContainer(const std::vector<uint8_t> &b) {
    if (b.size() < 4) return nil;

    if (matchAscii(b, 0, "fLaC")) return @"flac";
    if (matchAscii(b, 0, "OggS")) {
        return containsAscii(b, "OpusHead") ? @"opus" : @"ogg";
    }
    if (b.size() >= 12 && matchAscii(b, 0, "RIFF") && matchAscii(b, 8, "WAVE")) {
        return @"wav";
    }
    // ISO-BMFF（常规 MP4/M4A ftyp 及 DASH 纯音频分段 styp）统一落盘为 m4a，AVPlayer 与 TagLib 均可识别
    if (b.size() >= 8 && (matchAscii(b, 4, "ftyp") || matchAscii(b, 4, "styp"))) {
        return @"m4a";
    }
    if (matchAscii(b, 0, "MAC ")) return @"ape";

    static const uint8_t kAsfGuid[8] = {0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11};
    if (matchBytes(b, 0, kAsfGuid, sizeof(kAsfGuid))) return @"wma";

    if (matchAscii(b, 0, "caff")) return @"caf";
    if (b.size() >= 12 && matchAscii(b, 0, "FORM") &&
        (matchAscii(b, 8, "AIFF") || matchAscii(b, 8, "AIFC"))) {
        return @"aiff";
    }

    // MPEG 11-bit 帧同步：区分 ADTS AAC（layer == 00）与 MP3（Layer III，layer == 01，version != 01）
    if (b.size() >= 2 && b[0] == 0xFF) {
        uint8_t b1 = b[1];
        if ((b1 & 0xE0) == 0xE0) {
            if ((b1 & 0xF6) == 0xF0) return @"aac";
            if ((b1 & 0x06) == 0x02 && (b1 & 0x18) != 0x08) return @"mp3";
        }
    }
    return nil;
}

bool looksLikeText(const std::vector<uint8_t> &b) {
    static const uint8_t kUtf8Bom[3] = {0xEF, 0xBB, 0xBF};
    size_t start = matchBytes(b, 0, kUtf8Bom, sizeof(kUtf8Bom)) ? 3 : 0;
    size_t i = start;
    while (i < b.size() && isAsciiSpace(b[i])) i++;
    if (i >= b.size()) return true;
    if (b[i] == 0x7B || b[i] == 0x5B || b[i] == 0x3C) {  // '{' '[' '<'
        return true;
    }
    for (size_t j = start; j < b.size(); j++) {
        if (!isAsciiPrintable(b[j]) && !isAsciiSpace(b[j])) return false;
    }
    return true;
}

}  // namespace

@implementation MFSniffOutcome

- (instancetype)initWithKind:(MFSniffKind)kind extension:(nullable NSString *)extension {
    if (self = [super init]) {
        _kind = kind;
        _extension = [extension copy];
    }
    return self;
}

+ (instancetype)audioWithExtension:(NSString *)extension {
    return [[self alloc] initWithKind:MFSniffKindAudio extension:extension];
}

+ (instancetype)notAudio {
    return [[self alloc] initWithKind:MFSniffKindNotAudio extension:nil];
}

+ (instancetype)unknown {
    return [[self alloc] initWithKind:MFSniffKindUnknown extension:nil];
}

@end

@implementation MFContainerSniffer

+ (MFSniffOutcome *)sniffFileAtPath:(NSString *)path {
    if (path.length == 0) return [MFSniffOutcome unknown];
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return [MFSniffOutcome unknown];

    std::vector<uint8_t> head;
    bool ok = readBytesAt(fd, 0, kHeaderBytes, &head);
    if (!ok) {
        close(fd);
        return [MFSniffOutcome unknown];
    }

    if (matchAscii(head, 0, "ID3")) {
        off_t tagSize = parseId3v2TotalSize(head);
        if (tagSize <= 0) {
            close(fd);
            return [MFSniffOutcome audioWithExtension:@"mp3"];
        }
        std::vector<uint8_t> inner;
        bool innerOk = readBytesAt(fd, tagSize, kHeaderBytes, &inner);
        close(fd);
        if (!innerOk) return [MFSniffOutcome audioWithExtension:@"mp3"];
        NSString *detected = detectContainer(inner);
        return [MFSniffOutcome audioWithExtension:(detected ?: @"mp3")];
    }

    close(fd);
    NSString *detected = detectContainer(head);
    if (detected != nil) return [MFSniffOutcome audioWithExtension:detected];
    return looksLikeText(head) ? [MFSniffOutcome notAudio] : [MFSniffOutcome unknown];
}

@end
