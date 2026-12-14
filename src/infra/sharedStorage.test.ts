import NativeSharedStorage from '@/native/specs/NativeSharedStorage';

import { saveToDownloads } from './sharedStorage';

jest.mock('@/native/specs/NativeSharedStorage', () => ({
    __esModule: true,
    default: {
        saveToDownloads: jest.fn(),
        findReadableFilePath: jest.fn(),
        findDisplayName: jest.fn(),
    },
}));

const mockedSave = jest.mocked(NativeSharedStorage.saveToDownloads);

beforeEach(() => {
    mockedSave.mockReset();
});

describe('saveToDownloads', () => {
    it('returns uri when native export succeeds', async () => {
        mockedSave.mockResolvedValue('file:///exported/backup.json');
        await expect(
            saveToDownloads('/tmp/a.json', 'backup.json', 'application/json'),
        ).resolves.toBe('file:///exported/backup.json');
    });

    it('normalizes iOS E_SAVE_CANCELLED to AbortError', async () => {
        mockedSave.mockRejectedValue(
            Object.assign(new Error('export cancelled'), {
                code: 'E_SAVE_CANCELLED',
            }),
        );
        await expect(
            saveToDownloads('/tmp/a.json', 'backup.json', 'application/json'),
        ).rejects.toMatchObject({ name: 'AbortError' });
    });

    it('rethrows other native errors unchanged', async () => {
        const err = Object.assign(new Error('disk full'), {
            code: 'E_SAVE_TO_DOWNLOADS',
        });
        mockedSave.mockRejectedValue(err);
        await expect(
            saveToDownloads('/tmp/a.json', 'backup.json', 'application/json'),
        ).rejects.toBe(err);
    });
});
