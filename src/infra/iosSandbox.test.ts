import { Platform, TurboModuleRegistry } from 'react-native';

import {
    getIosSandboxDocumentsDir,
    reanchorIosPath,
    reanchorIosUri,
    setIosSandboxDocumentsDir,
} from './iosSandbox';

const OLD_DOCS =
    '/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Documents';
const NEW_DOCS =
    '/var/mobile/Containers/Data/Application/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE/Documents';

describe('iosSandbox', () => {
    const originalOS = Platform.OS;

    afterEach(() => {
        Platform.OS = originalOS;
        setIosSandboxDocumentsDir('');
        jest.restoreAllMocks();
    });

    it('iOS 显式注册当前 Documents 目录后可重锚定裸路径与 file:// URI', () => {
        Platform.OS = 'ios';
        setIosSandboxDocumentsDir(NEW_DOCS);

        expect(getIosSandboxDocumentsDir()).toBe(NEW_DOCS);
        expect(reanchorIosPath(`${OLD_DOCS}/download/a.mp3`)).toBe(
            `${NEW_DOCS}/download/a.mp3`,
        );
        expect(
            reanchorIosUri(`file://${OLD_DOCS}/playlist-artwork/1.jpg#9`),
        ).toBe(`file://${NEW_DOCS}/playlist-artwork/1.jpg#9`);
    });

    it('未显式注册时从 ReactNativeFs TurboModule 惰性读取 DocumentDirectoryPath', () => {
        Platform.OS = 'ios';
        jest.spyOn(TurboModuleRegistry, 'get').mockReturnValue({
            getConstants: () => ({ DocumentDirectoryPath: NEW_DOCS }),
        } as never);

        expect(reanchorIosPath(`${OLD_DOCS}/download/a.mp3`)).toBe(
            `${NEW_DOCS}/download/a.mp3`,
        );
    });

    it('非 iOS 平台直接短路返回原路径，不触发重锚定', () => {
        Platform.OS = 'android';
        setIosSandboxDocumentsDir(NEW_DOCS);

        expect(getIosSandboxDocumentsDir()).toBe('');
        expect(reanchorIosPath(`${OLD_DOCS}/download/a.mp3`)).toBe(
            `${OLD_DOCS}/download/a.mp3`,
        );
        expect(reanchorIosUri(`file://${OLD_DOCS}/a.mp3`)).toBe(
            `file://${OLD_DOCS}/a.mp3`,
        );
    });
});
