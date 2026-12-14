/**
 * iOS 沙盒容器 Documents 目录重锚定适配层
 *
 * iOS 每次覆盖安装或 7 天自签刷新时，App 数据容器路径中的 `<UUID>` 会变化；
 * 所有持久化的绝对路径 / `file://` URI 在读取边界通过本模块重锚定到当前 `Documents` 目录。
 *
 * 刻意不直接 import `@dr.pogodin/react-native-fs` 或 `@/infra/paths`：
 * - 非 iOS 平台零开销直接短路返回；
 * - Jest 单测中即使未 mock RNFS / MMKV，也不会因 `TurboModuleRegistry.getEnforcing` 抛错
 */
import { Platform, TurboModuleRegistry } from 'react-native';

import { reanchorIosSandboxPath, reanchorIosSandboxUri } from '@/utils/path';

interface ReactNativeFsConstantsModule {
    getConstants?: () => { DocumentDirectoryPath?: unknown };
}

/** 运行时缓存的当前 iOS Documents 目录；空串表示未初始化或非 iOS */
let cachedDocumentsDir = '';

/** 显式注册当前 iOS Documents 目录（由 `infra/paths` 在启动时同步写入，也供单测注入） */
export function setIosSandboxDocumentsDir(dir: string): void {
    cachedDocumentsDir = typeof dir === 'string' ? dir : '';
}

/** 获取当前 iOS Documents 目录；非 iOS 或未就绪时返回空串 */
export function getIosSandboxDocumentsDir(): string {
    if (Platform.OS !== 'ios') {
        return '';
    }
    if (cachedDocumentsDir) {
        return cachedDocumentsDir;
    }
    try {
        const fsModule =
            TurboModuleRegistry.get<ReactNativeFsConstantsModule>(
                'ReactNativeFs',
            );
        const dir = fsModule?.getConstants?.()?.DocumentDirectoryPath;
        if (typeof dir === 'string' && dir.length > 0) {
            cachedDocumentsDir = dir;
        }
    } catch {
        // 测试或无原生桥环境静默回退为空串（no-op）
    }
    return cachedDocumentsDir;
}

/** 将持久化裸路径重锚定到当前 iOS 沙盒容器；非 iOS 或非沙盒路径原样返回 */
export function reanchorIosPath(path: string): string {
    const dir = getIosSandboxDocumentsDir();
    return dir ? reanchorIosSandboxPath(path, dir) : path;
}

/** 将持久化 `file://` URI 或裸路径重锚定到当前 iOS 沙盒容器；非 iOS 或非沙盒地址原样返回 */
export function reanchorIosUri(uriOrPath: string): string {
    const dir = getIosSandboxDocumentsDir();
    return dir ? reanchorIosSandboxUri(uriOrPath, dir) : uriOrPath;
}
