import { getDefaultStore } from 'jotai';

import { setIosSandboxDocumentsDir } from '@/infra/iosSandbox';

import { LOCAL_LIBRARY_KEY, LOCAL_LIBRARY_SCHEMA_VERSION } from './types';

import type { LocalLibrary } from './types';

const OLD_DOCS =
    '/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Documents';
const NEW_DOCS =
    '/var/mobile/Containers/Data/Application/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE/Documents';

describe('localMusic store hydrateLibrary', () => {
    afterEach(() => {
        setIosSandboxDocumentsDir('');
        jest.resetModules();
    });

    it('iOS 容器 UUID 变化后 hydrateLibrary 同步重锚定键、item.url、folderPath 与 coverPath', () => {
        const stored: LocalLibrary = {
            version: LOCAL_LIBRARY_SCHEMA_VERSION,
            musicByPath: {
                [`${OLD_DOCS}/download/a.mp3`]: {
                    platform: '本地',
                    id: 'id-1',
                    title: 'A',
                    artist: 'B',
                    album: '',
                    artwork: '',
                    duration: 120,
                    url: `file://${OLD_DOCS}/download/a.mp3`,
                },
            },
            files: {
                [`${OLD_DOCS}/download/a.mp3`]: {
                    mtimeMs: 1,
                    sizeBytes: 2,
                    addedAt: 3,
                    hasCoverArt: true,
                    albumArtist: 'B',
                    folderPath: `${OLD_DOCS}/download`,
                    coverPath: `file://${OLD_DOCS}/covers/a.jpg`,
                },
            },
        };

        let hydrated: LocalLibrary | null = null;
        jest.isolateModules(() => {
            jest.doMock('@/infra/storage', () => ({
                getOrCreateMMKV: () => ({
                    contains: (key: string) => key === LOCAL_LIBRARY_KEY,
                }),
                getObject: () => stored,
            }));
            const {
                setIosSandboxDocumentsDir: setDir,
            } = require('@/infra/iosSandbox');
            setDir(NEW_DOCS);
            try {
                const { libraryAtom } = require('./store');
                hydrated = getDefaultStore().get(libraryAtom);
            } finally {
                setDir('');
            }
        });

        expect(hydrated).toEqual({
            version: LOCAL_LIBRARY_SCHEMA_VERSION,
            musicByPath: {
                [`${NEW_DOCS}/download/a.mp3`]: {
                    platform: '本地',
                    id: 'id-1',
                    title: 'A',
                    artist: 'B',
                    album: '',
                    artwork: '',
                    duration: 120,
                    url: `file://${NEW_DOCS}/download/a.mp3`,
                },
            },
            files: {
                [`${NEW_DOCS}/download/a.mp3`]: {
                    mtimeMs: 1,
                    sizeBytes: 2,
                    addedAt: 3,
                    hasCoverArt: true,
                    albumArtist: 'B',
                    folderPath: `${NEW_DOCS}/download`,
                    coverPath: `file://${NEW_DOCS}/covers/a.jpg`,
                },
            },
        });
    });
});
