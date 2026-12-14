import { setIosSandboxDocumentsDir } from '@/infra/iosSandbox';

import { localFileUriOf } from './legacyLocalPath';

import type { MusicItem } from '@/types';

const base = {
    platform: '本地',
    id: 'x',
    title: 't',
    artist: 'a',
    album: '',
    artwork: '',
    duration: 0,
};

describe('localFileUriOf', () => {
    it('有 url 时用 url', () => {
        const item = {
            ...base,
            url: 'file:///a.mp3',
            $: { localPath: '/b.mp3' },
        };
        expect(localFileUriOf(item as unknown as MusicItem)).toBe(
            'file:///a.mp3',
        );
    });

    it('0.x 导入的条目没有 url：回退 $.localPath 并编码成 file://', () => {
        const item = { ...base, $: { localPath: '/sdcard/Music/若 把你.wav' } };
        expect(localFileUriOf(item as unknown as MusicItem)).toBe(
            `file:///sdcard/Music/${encodeURIComponent('若 把你.wav')}`,
        );
    });

    it('$.localPath 已带 scheme 时原样返回', () => {
        const item = { ...base, $: { localPath: 'content://media/1' } };
        expect(localFileUriOf(item as unknown as MusicItem)).toBe(
            'content://media/1',
        );
    });

    it('都没有 / 形状不对 → undefined', () => {
        expect(localFileUriOf(base as unknown as MusicItem)).toBeUndefined();
        expect(
            localFileUriOf({
                ...base,
                $: { localPath: '' },
            } as unknown as MusicItem),
        ).toBeUndefined();
        expect(
            localFileUriOf({ ...base, $: 'x' } as unknown as MusicItem),
        ).toBeUndefined();
    });

    it('iOS 容器 UUID 变化后同步重锚定 item.url 与 0.x 的 $.localPath', () => {
        const OLD =
            '/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Documents';
        const NEW =
            '/var/mobile/Containers/Data/Application/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE/Documents';
        setIosSandboxDocumentsDir(NEW);
        try {
            expect(
                localFileUriOf({
                    ...base,
                    url: `file://${OLD}/download/a%20b.mp3`,
                } as unknown as MusicItem),
            ).toBe(`file://${NEW}/download/a%20b.mp3`);
            expect(
                localFileUriOf({
                    ...base,
                    $: { localPath: `${OLD}/download/若 把你.wav` },
                } as unknown as MusicItem),
            ).toBe(
                `file://${NEW}/download/${encodeURIComponent('若 把你.wav')}`,
            );
        } finally {
            setIosSandboxDocumentsDir('');
        }
    });
});
