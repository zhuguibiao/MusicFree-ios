import type * as PermissionMod from './permission';

function loadPermission(options: {
    os: 'ios' | 'android';
    version?: number;
    allFilesGranted?: boolean;
    permResult?: string;
}) {
    const check = jest.fn(async () => options.permResult ?? 'denied');
    const request = jest.fn(async () => options.permResult ?? 'granted');
    const openSettings = jest.fn(async () => undefined);
    const isAllFilesAccessGranted = jest.fn(
        async () => options.allFilesGranted ?? false,
    );
    const requestAllFilesAccess = jest.fn(async () => undefined);

    let mod!: typeof PermissionMod;
    jest.isolateModules(() => {
        jest.doMock('react-native', () => ({
            Platform: {
                OS: options.os,
                Version: options.version ?? 33,
            },
        }));
        jest.doMock('react-native-permissions', () => ({
            PERMISSIONS: {
                ANDROID: {
                    READ_EXTERNAL_STORAGE: 'android.permission.READ_EXTERNAL_STORAGE',
                    WRITE_EXTERNAL_STORAGE:
                        'android.permission.WRITE_EXTERNAL_STORAGE',
                },
            },
            RESULTS: {
                GRANTED: 'granted',
                DENIED: 'denied',
                BLOCKED: 'blocked',
            },
            check,
            request,
            openSettings,
        }));
        jest.doMock('@/infra/systemGates', () => ({
            __esModule: true,
            default: {
                isAllFilesAccessGranted,
                requestAllFilesAccess,
            },
        }));
        mod = require('./permission');
    });

    return {
        mod,
        check,
        request,
        openSettings,
        isAllFilesAccessGranted,
        requestAllFilesAccess,
    };
}

describe('infra/permission', () => {
    it('iOS 沙盒内写权限直接返回 granted（允许删除已下载文件），外部存储扫描读权限保持 denied', async () => {
        const { mod, request, isAllFilesAccessGranted } = loadPermission({
            os: 'ios',
        });

        await expect(mod.checkStorageReadAccess()).resolves.toBe('denied');
        await expect(mod.requestStorageReadAccess()).resolves.toBe('denied');
        await expect(mod.requestStorageWriteAccess()).resolves.toBe('granted');
        expect(request).not.toHaveBeenCalled();
        expect(isAllFilesAccessGranted).not.toHaveBeenCalled();
    });

    it('Android API <= 29 请求 WRITE_EXTERNAL_STORAGE 并映射状态', async () => {
        const { mod, request } = loadPermission({
            os: 'android',
            version: 29,
            permResult: 'blocked',
        });

        await expect(mod.requestStorageWriteAccess()).resolves.toBe('blocked');
        expect(request).toHaveBeenCalledWith(
            'android.permission.WRITE_EXTERNAL_STORAGE',
        );
    });

    it('Android API >= 30 写权限复用全文件访问状态', async () => {
        const { mod, isAllFilesAccessGranted, requestAllFilesAccess } =
            loadPermission({
                os: 'android',
                version: 33,
                allFilesGranted: true,
            });

        await expect(mod.requestStorageWriteAccess()).resolves.toBe('granted');
        expect(isAllFilesAccessGranted).toHaveBeenCalled();
        expect(requestAllFilesAccess).not.toHaveBeenCalled();
    });
});
