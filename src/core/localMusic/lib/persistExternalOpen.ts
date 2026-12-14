/**
 * iOS 外部「用 MusicFree 打开 / 分享到 MusicFree」音频文件的持久化转存
 *
 * iOS 16+ 分享面板与 FileProvider 常把交付文件暂存在 `<Container>/tmp/<bundleId>-Inbox/`，
 * 冷重启后系统会自动清空 `tmp/`，导致已持久化的播放队列 / 历史重播时报文件不存在。
 * 若解析出的可读路径不在沙盒 `Documents`（`ios-documents://`）内，将其原子转存到
 * `Documents/Inbox/<fileName>`（已排除 iCloud 备份，且跨容器刷新可由 `reanchorIosPath` 自愈）。
 */
import {
    copyFile,
    exists,
    mkdir,
    moveFile,
    unlink,
} from '@dr.pogodin/react-native-fs';

import { getIosSandboxDocumentsDir } from '@/infra/iosSandbox';
import { stripTrailingSlash, toLogicalIdentityPath } from '@/utils/path';

const IOS_APP_TMP_PATTERN =
    /\/Containers\/Data\/Application\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/tmp\//i;

export async function persistExternalOpenFile(path: string): Promise<string> {
    const docsDir = getIosSandboxDocumentsDir();
    if (
        !docsDir ||
        toLogicalIdentityPath(docsDir) !== 'ios-documents://' ||
        toLogicalIdentityPath(path).startsWith('ios-documents://')
    ) {
        return path;
    }

    const fileName = path.slice(path.lastIndexOf('/') + 1);
    if (!fileName || fileName === '.' || fileName === '..') {
        return path;
    }

    const inboxDir = `${stripTrailingSlash(docsDir)}/Inbox`;
    const targetPath = `${inboxDir}/${fileName}`;
    const tempPath = `${inboxDir}/.open-${Date.now()}-${Math.random()
        .toString(36)
        .slice(2, 8)}`;

    try {
        await mkdir(inboxDir, { NSURLIsExcludedFromBackupKey: true });
        await copyFile(path, tempPath);
        if (await exists(targetPath)) {
            await unlink(targetPath);
        }
        await moveFile(tempPath, targetPath);
    } catch {
        await unlink(tempPath).catch(() => undefined);
        // 极端落盘失败（如磁盘满）退回原临时路径，至少保证当次会话可播
        return path;
    }

    // 仅当源文件明确位于本应用自己的沙盒 tmp/ 下时顺手清理，避免同一会话占双份空间
    if (IOS_APP_TMP_PATTERN.test(path)) {
        await unlink(path).catch(() => undefined);
    }
    return targetPath;
}
