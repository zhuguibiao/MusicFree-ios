import React from 'react';
import { View } from 'react-native';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';

function renderWithEnv(options: {
    os: 'ios' | 'android';
    downloadSupported: boolean;
    mediaScannerSupported: boolean;
    isDefaultDir?: boolean;
}): ReactTestRenderer {
    let renderer!: ReactTestRenderer;
    jest.isolateModules(() => {
        jest.doMock('react-native', () => {
            const actual = jest.requireActual('react-native');
            return {
                View: actual.View,
                Platform: {
                    OS: options.os,
                    select: (spec: Record<string, unknown>) =>
                        spec[options.os] ?? spec.default,
                },
            };
        });
        jest.doMock('@/components/ui/Section', () => ({
            Section: ({
                title,
                children,
            }: {
                title: string;
                children: React.ReactNode;
            }) =>
                React.createElement(
                    View,
                    { testID: 'section', accessibilityLabel: title },
                    children,
                ),
        }));
        jest.doMock('./SettingRows', () => ({
            ActionRow: (props: { label: string }) =>
                React.createElement(View, {
                    testID: `action:${props.label}`,
                }),
            SwitchRow: (props: { label: string }) =>
                React.createElement(View, {
                    testID: `switch:${props.label}`,
                }),
            ControlledSwitchRow: (props: { label: string }) =>
                React.createElement(View, {
                    testID: `controlled:${props.label}`,
                }),
            ChoiceRow: (props: { label: string }) =>
                React.createElement(View, {
                    testID: `choice:${props.label}`,
                }),
        }));
        jest.doMock('../hooks/useDownloadDirSetting', () => ({
            useDownloadDirSetting: () => ({
                dir: '/sandbox/Documents/download',
                isDefault: options.isDefaultDir ?? false,
                choosing: false,
                resetting: false,
                choose: jest.fn(),
                reset: jest.fn(),
            }),
        }));
        jest.doMock('@/core/download', () => ({
            isDownloadSupported: options.downloadSupported,
        }));
        jest.doMock('@/core/localMusic', () => ({
            isMediaScannerSupported: options.mediaScannerSupported,
            localMusic: { setScanSettings: jest.fn() },
            useAddDownloadsToLibrary: () => true,
        }));
        jest.doMock('@/i18n', () => ({
            useT: () => (key: string) => key,
        }));

        const { DownloadSection } = require('./DownloadSection');
        act(() => {
            renderer = create(React.createElement(DownloadSection));
        });
    });
    return renderer;
}

function testIdsOf(renderer: ReactTestRenderer): string[] {
    return renderer.root
        .findAll(node => typeof node.props.testID === 'string')
        .map(node => node.props.testID as string);
}

describe('DownloadSection 平台守卫', () => {
    it('不支持下载引擎时整块返回 null', () => {
        const renderer = renderWithEnv({
            os: 'ios',
            downloadSupported: false,
            mediaScannerSupported: false,
        });
        expect(renderer.toJSON()).toBeNull();
    });

    it('iOS 且尚未接入本地媒体扫描器时隐藏外部目录选择行与加入本地音乐开关，保留核心下载设置', () => {
        const renderer = renderWithEnv({
            os: 'ios',
            downloadSupported: true,
            mediaScannerSupported: false,
            isDefaultDir: false,
        });
        const ids = testIdsOf(renderer);
        expect(ids).not.toContain('action:settings.download.dir');
        expect(ids).not.toContain('action:settings.download.dirReset');
        expect(ids).not.toContain('controlled:settings.download.addToLibrary');
        expect(ids).toContain('switch:settings.download.useCellularNetwork');
        expect(ids).toContain('choice:settings.download.quality');
        expect(ids).toContain('choice:settings.qualityFallback');
        expect(ids).toContain('choice:settings.download.maxConcurrent');
        expect(ids).toContain('choice:settings.download.interval');
    });

    it('Android 且支持媒体扫描器时完整渲染目录选择、重置及加入本地音乐开关', () => {
        const renderer = renderWithEnv({
            os: 'android',
            downloadSupported: true,
            mediaScannerSupported: true,
            isDefaultDir: false,
        });
        const ids = testIdsOf(renderer);
        expect(ids).toContain('action:settings.download.dir');
        expect(ids).toContain('action:settings.download.dirReset');
        expect(ids).toContain('controlled:settings.download.addToLibrary');
    });
});
