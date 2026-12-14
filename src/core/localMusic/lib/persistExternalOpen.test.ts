import { persistExternalOpenFile } from './persistExternalOpen';

const mockCopyFile = jest.fn(async (_src: string, _dst: string) => undefined);
const mockExists = jest.fn(async (_path: string) => false);
const mockMkdir = jest.fn(
    async (_dir: string, _opts?: Record<string, unknown>) => undefined,
);
const mockMoveFile = jest.fn(async (_src: string, _dst: string) => undefined);
const mockUnlink = jest.fn(async (_path: string) => undefined);

let mockDocsDir =
    '/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Documents';

jest.mock('@dr.pogodin/react-native-fs', () => ({
    copyFile: (src: string, dst: string) => mockCopyFile(src, dst),
    exists: (path: string) => mockExists(path),
    mkdir: (dir: string, opts?: Record<string, unknown>) =>
        mockMkdir(dir, opts),
    moveFile: (src: string, dst: string) => mockMoveFile(src, dst),
    unlink: (path: string) => mockUnlink(path),
}));
jest.mock('@/infra/iosSandbox', () => ({
    getIosSandboxDocumentsDir: () => mockDocsDir,
}));

describe('persistExternalOpenFile (iOS 外部导入音频转存)', () => {
    beforeEach(() => {
        jest.clearAllMocks();
        mockDocsDir =
            '/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Documents';
        mockExists.mockResolvedValue(false);
    });

    it('iOS tmp/<bundleId>-Inbox 下的临时分享音频原子转存到 Documents/Inbox 并顺手清理 tmp 源', async () => {
        const tmpShare =
            '/private/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/tmp/com.anonymous.musicfree-Inbox/QA #2.mp3';

        const result = await persistExternalOpenFile(tmpShare);

        expect(result).toBe(`${mockDocsDir}/Inbox/QA #2.mp3`);
        expect(mockMkdir).toHaveBeenCalledWith(`${mockDocsDir}/Inbox`, {
            NSURLIsExcludedFromBackupKey: true,
        });
        expect(mockCopyFile).toHaveBeenCalledTimes(1);
        const stagedTemp = mockCopyFile.mock.calls[0]![1];
        expect(stagedTemp.startsWith(`${mockDocsDir}/Inbox/.open-`)).toBe(true);
        expect(mockMoveFile).toHaveBeenCalledWith(
            stagedTemp,
            `${mockDocsDir}/Inbox/QA #2.mp3`,
        );
        expect(mockUnlink).toHaveBeenCalledWith(tmpShare);
    });

    it('目标已存在同名旧副本时先删除旧目标再覆盖移动，且非本应用 tmp 源不被误删', async () => {
        mockExists.mockResolvedValue(true);
        const externalFile = '/private/tmp/external-song.flac';

        const result = await persistExternalOpenFile(externalFile);

        expect(result).toBe(`${mockDocsDir}/Inbox/external-song.flac`);
        expect(mockUnlink).toHaveBeenCalledTimes(1);
        expect(mockUnlink).toHaveBeenCalledWith(
            `${mockDocsDir}/Inbox/external-song.flac`,
        );
    });

    it('已在沙盒 Documents 内（含 /private/var 符号链接解析差异）的文件原样返回、不自拷贝', async () => {
        const alreadyInInbox =
            '/private/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Documents/Inbox/QA1.mp3';

        const result = await persistExternalOpenFile(alreadyInInbox);

        expect(result).toBe(alreadyInInbox);
        expect(mockCopyFile).not.toHaveBeenCalled();
        expect(mockMoveFile).not.toHaveBeenCalled();
    });

    it('Android 或非 iOS 沙盒环境原样返回、不触发转存', async () => {
        mockDocsDir = '';

        const result = await persistExternalOpenFile('/sdcard/Music/a.mp3');

        expect(result).toBe('/sdcard/Music/a.mp3');
        expect(mockCopyFile).not.toHaveBeenCalled();
    });

    it('拷贝异常时清理残留临时文件并回退原路径，不阻断当次播放', async () => {
        mockCopyFile.mockRejectedValueOnce(new Error('ENOSPC'));
        const tmpShare =
            '/private/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/tmp/com.anonymous.musicfree-Inbox/QA2.mp3';

        const result = await persistExternalOpenFile(tmpShare);

        expect(result).toBe(tmpShare);
        expect(mockUnlink).toHaveBeenCalledTimes(1);
        expect(
            mockUnlink.mock.calls[0]![0].startsWith(
                `${mockDocsDir}/Inbox/.open-`,
            ),
        ).toBe(true);
    });
});
