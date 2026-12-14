/**
 * 目录包含关系：段边界与根目录两处边角是「排除目录静默失效」的历史来源
 */
import {
    filePathKey,
    isAtOrUnderDir,
    isSameFilePath,
    isUnderDir,
    normalizeAbsoluteDir,
    reanchorIosSandboxPath,
    reanchorIosSandboxUri,
    stripFileScheme,
    stripTrailingSlash,
    toLogicalIdentityPath,
} from './path';

describe('isUnderDir', () => {
    it('落在目录之内', () => {
        expect(isUnderDir('/a/b/c.mp3', '/a/b')).toBe(true);
    });

    it('按段边界比对：/Music 不误命中 /MusicBackup', () => {
        expect(isUnderDir('/a/MusicBackup/c.mp3', '/a/Music')).toBe(false);
    });

    it('目录自身不算「之内」', () => {
        expect(isUnderDir('/a/b', '/a/b')).toBe(false);
    });

    it('根目录：任何绝对路径都在其内（拼前缀不能拼出 //）', () => {
        expect(isUnderDir('/a/b.mp3', '/')).toBe(true);
    });
});

describe('isAtOrUnderDir', () => {
    it('等于目录也算', () => {
        expect(isAtOrUnderDir('/a/b', '/a/b')).toBe(true);
    });

    it('段边界同样守住', () => {
        expect(isAtOrUnderDir('/a/MusicBackup', '/a/Music')).toBe(false);
    });

    it('根目录盖住一切', () => {
        expect(isAtOrUnderDir('/storage/emulated/0', '/')).toBe(true);
    });
});

describe('stripTrailingSlash', () => {
    it('去掉尾斜杠', () => {
        expect(stripTrailingSlash('/a/b/')).toBe('/a/b');
    });

    it('多个尾斜杠一并去掉', () => {
        expect(stripTrailingSlash('/a/b///')).toBe('/a/b');
    });

    it('根目录原样保留（去掉就成空串了，那是「谁都在它之下」的万能前缀）', () => {
        expect(stripTrailingSlash('/')).toBe('/');
    });

    it('全是斜杠也回根，不退化成空串（空前缀会匹配一切）', () => {
        expect(stripTrailingSlash('//')).toBe('/');
        expect(stripTrailingSlash('///')).toBe('/');
    });

    it('没有尾斜杠不动', () => {
        expect(stripTrailingSlash('/a/b')).toBe('/a/b');
    });
});

describe('normalizeAbsoluteDir', () => {
    it('绝对路径去掉尾斜杠与前后空白', () => {
        expect(normalizeAbsoluteDir('/storage/emulated/0/Music')).toBe(
            '/storage/emulated/0/Music',
        );
        expect(normalizeAbsoluteDir('  /storage/x/  ')).toBe('/storage/x');
        expect(normalizeAbsoluteDir('/a/b///')).toBe('/a/b');
    });

    it('不是绝对路径、或没有实际路径段的一律判非法', () => {
        expect(normalizeAbsoluteDir('Music')).toBeNull();
        expect(normalizeAbsoluteDir('')).toBeNull();
        // '/' 与 '//' 当目录前缀是「谁都在它之下」的万能匹配，不能算合法目录
        expect(normalizeAbsoluteDir('/')).toBeNull();
        expect(normalizeAbsoluteDir('//')).toBeNull();
    });
});

describe('stripFileScheme & isSameFilePath (#674)', () => {
    it('仅剥离 file:// 前缀而不盲目百分号解码，保留 100%25.mp3 等真实文件名', () => {
        expect(
            stripFileScheme('file:///storage/emulated/0/Music/100%25.mp3'),
        ).toBe('/storage/emulated/0/Music/100%25.mp3');
        expect(
            stripFileScheme('file:///storage/emulated/0/Music/100%.mp3'),
        ).toBe('/storage/emulated/0/Music/100%.mp3');
        expect(stripFileScheme('/storage/emulated/0/Music/a.mp3')).toBe(
            '/storage/emulated/0/Music/a.mp3',
        );
    });

    it('对齐 /sdcard 等 Android 主存储别名且严格守住段边界', () => {
        expect(
            isSameFilePath(
                '/sdcard/Music/中文 #100%.mp3',
                '/storage/emulated/0/Music/中文 #100%.mp3',
            ),
        ).toBe(true);
        expect(
            isSameFilePath(
                'file:///sdcard/Music/a.mp3',
                '/storage/emulated/0/Music/a.mp3',
            ),
        ).toBe(true);
        expect(
            isSameFilePath(
                '/sdcard2/Music/a.mp3',
                '/storage/emulated/0/Music/a.mp3',
            ),
        ).toBe(false);
        expect(filePathKey('/mnt/sdcard/Music/a.mp3')).toBe(
            '/storage/emulated/0/Music/a.mp3',
        );
    });
});

describe('iOS 沙盒容器路径重锚定与逻辑身份归一', () => {
    const OLD_UUID = '11111111-2222-3333-4444-555555555555';
    const NEW_UUID = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
    const OLD_DOCS = `/var/mobile/Containers/Data/Application/${OLD_UUID}/Documents`;
    const OLD_PRIVATE_DOCS = `/private/var/mobile/Containers/Data/Application/${OLD_UUID}/Documents`;
    const NEW_DOCS = `/var/mobile/Containers/Data/Application/${NEW_UUID}/Documents`;
    const SIM_OLD_DOCS = `/Users/alice/Library/Developer/CoreSimulator/Devices/99999999-8888-7777-6666-555555555555/data/Containers/Data/Application/${OLD_UUID}/Documents`;
    const MAC_OLD_DOCS = `/Users/alice/Library/Containers/${OLD_UUID}/Data/Documents`;

    it('reanchorIosSandboxPath：真机 / private / 模拟器 / Mac 容器均重锚定到当前 Documents', () => {
        expect(
            reanchorIosSandboxPath(`${OLD_DOCS}/download/a.mp3`, NEW_DOCS),
        ).toBe(`${NEW_DOCS}/download/a.mp3`);
        expect(
            reanchorIosSandboxPath(
                `${OLD_PRIVATE_DOCS}/playlist-artwork/1.jpg`,
                `${NEW_DOCS}/`,
            ),
        ).toBe(`${NEW_DOCS}/playlist-artwork/1.jpg`);
        expect(
            reanchorIosSandboxPath(`${SIM_OLD_DOCS}/download/b.flac`, NEW_DOCS),
        ).toBe(`${NEW_DOCS}/download/b.flac`);
        expect(
            reanchorIosSandboxPath(`${MAC_OLD_DOCS}/download/c.mp3`, NEW_DOCS),
        ).toBe(`${NEW_DOCS}/download/c.mp3`);
        expect(reanchorIosSandboxPath(OLD_DOCS, NEW_DOCS)).toBe(NEW_DOCS);
    });

    it('reanchorIosSandboxPath：守住段边界、不误改非沙盒路径，且当前目录非 iOS 沙盒时为 no-op', () => {
        expect(
            reanchorIosSandboxPath(
                `/var/mobile/Containers/Data/Application/${OLD_UUID}/DocumentsBackup/a.mp3`,
                NEW_DOCS,
            ),
        ).toBe(
            `/var/mobile/Containers/Data/Application/${OLD_UUID}/DocumentsBackup/a.mp3`,
        );
        expect(
            reanchorIosSandboxPath('/storage/emulated/0/Music/a.mp3', NEW_DOCS),
        ).toBe('/storage/emulated/0/Music/a.mp3');
        expect(
            reanchorIosSandboxPath(
                `${OLD_DOCS}/download/a.mp3`,
                '/storage/emulated/0/Android/data/app/files',
            ),
        ).toBe(`${OLD_DOCS}/download/a.mp3`);
    });

    it('reanchorIosSandboxUri：保留 file:// scheme、百分号编码及 ?query/#fragment，不碰 http(s)/content', () => {
        expect(
            reanchorIosSandboxUri(
                `file://${OLD_DOCS}/download/%E6%99%B4%E5%A4%A9%20%231.mp3?v=2#frag`,
                NEW_DOCS,
            ),
        ).toBe(
            `file://${NEW_DOCS}/download/%E6%99%B4%E5%A4%A9%20%231.mp3?v=2#frag`,
        );
        expect(
            reanchorIosSandboxUri(
                `file://${OLD_PRIVATE_DOCS}/playlist-artwork/1-a.jpg#1700000`,
                NEW_DOCS,
            ),
        ).toBe(`file://${NEW_DOCS}/playlist-artwork/1-a.jpg#1700000`);
        expect(
            reanchorIosSandboxUri(`${OLD_DOCS}/download/a.mp3`, NEW_DOCS),
        ).toBe(`${NEW_DOCS}/download/a.mp3`);
        expect(
            reanchorIosSandboxUri('https://example.com/a.mp3', NEW_DOCS),
        ).toBe('https://example.com/a.mp3');
        expect(reanchorIosSandboxUri('content://media/1', NEW_DOCS)).toBe(
            'content://media/1',
        );
    });

    it('toLogicalIdentityPath & isSameFilePath：跨容器 UUID 归一为相同逻辑路径，Android 路径不受影响', () => {
        expect(toLogicalIdentityPath(`${OLD_DOCS}/download/a.mp3`)).toBe(
            'ios-documents:///download/a.mp3',
        );
        expect(toLogicalIdentityPath(`${NEW_DOCS}/download/a.mp3`)).toBe(
            'ios-documents:///download/a.mp3',
        );
        expect(toLogicalIdentityPath(OLD_DOCS)).toBe('ios-documents://');
        expect(toLogicalIdentityPath('/storage/emulated/0/Music/a.mp3')).toBe(
            '/storage/emulated/0/Music/a.mp3',
        );
        expect(
            isSameFilePath(
                `file://${OLD_PRIVATE_DOCS}/download/music/x.mp3`,
                `${NEW_DOCS}/download/music/x.mp3`,
            ),
        ).toBe(true);
        expect(
            isAtOrUnderDir(
                filePathKey(`${OLD_DOCS}/download/a.mp3`),
                filePathKey(NEW_DOCS),
            ),
        ).toBe(true);
        expect(
            isAtOrUnderDir(
                filePathKey(`${OLD_DOCS}/downloadBackup/a.mp3`),
                filePathKey(`${NEW_DOCS}/download`),
            ),
        ).toBe(false);
    });
});
