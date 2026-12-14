/**
 * 文件路径的纯计算：目录包含关系判定
 * 一律按**路径段边界**比对——裸前缀比对会让 /Music 误命中 /MusicBackup，
 * 而这类判定同时用在「排除目录」「扫描根」「下载目录归属」上，误命中就是误扫或误删
 */

/** 拼给前缀比对用的目录前缀；根目录自带分隔符，再拼一个会变成 '//' 而谁都不匹配 */
function dirPrefix(dir: string): string {
    return dir === '/' ? '/' : dir + '/';
}

/** path 是否严格落在 dir 之内（dir 自身不算） */
export function isUnderDir(path: string, dir: string): boolean {
    return path.startsWith(dirPrefix(dir));
}

/** path 是否等于 dir 或落在其中 */
export function isAtOrUnderDir(path: string, dir: string): boolean {
    return path === dir || path.startsWith(dirPrefix(dir));
}

/**
 * 去掉尾部斜杠（根 '/' 保留原样）
 * 目录要参与前缀比对与拼接，形态必须稳定：'/a/b/' 与 '/a/b' 得是同一个目录
 */
export function stripTrailingSlash(path: string): string {
    if (path.length <= 1 || !path.endsWith('/')) {
        return path;
    }
    // 全是斜杠（'//'）时不能退化成空串：空串当目录前缀是「谁都在它之下」的万能匹配
    return path.replace(/\/+$/, '') || '/';
}

/**
 * 规范化一个「目录」路径：绝对且有实际路径段才算数，返回去掉尾斜杠的形式；否则 null
 *
 * 抽在这里而不是留在 core/download：下载目录的形态判据既要给 `downloadPath` 用，
 * 也要给 registry 的持久化洗值用，而后者是纯持久化层、不该为一个字符串判据把
 * `infra/paths`（连着 react-native-fs）拖进依赖里
 */
export function normalizeAbsoluteDir(path: string): string | null {
    const trimmed = path.trim();
    if (!trimmed.startsWith('/')) {
        return null;
    }
    const stripped = stripTrailingSlash(trimmed);
    return stripped.length > 1 ? stripped : null;
}

/** Android 主存储常见的历史/快捷符号链接前缀 → 标准挂载路径 */
const ANDROID_PRIMARY_STORAGE = '/storage/emulated/0';
const ANDROID_STORAGE_ALIASES: readonly string[] = [
    '/sdcard',
    '/mnt/sdcard',
    '/storage/sdcard0',
];

/**
 * 剥离可选的 `file://` 前缀；已是裸路径则原样返回。
 * 不做 `decodeURIComponent`：旧版 v0.6.x 锚点直接拼 `'file://' + rawPath`（未经百分号编码），
 * 新版只存裸路径；盲目解码会把真实文件名里的 `%25`、`%20` 误改写成另一份文件名
 */
export function stripFileScheme(path: string): string {
    return path.replace(/^file:\/\//i, '');
}

/**
 * iOS App 沙盒 Documents 目录前缀：覆盖升级或 7 天自签重装时容器 UUID 会变化。
 * 同时覆盖真机（`/var/mobile/...`、`/private/var/mobile/...`）、模拟器
 * （`.../data/Containers/Data/Application/<UUID>/Documents`）及 Apple Silicon Mac
 * 运行 iOS App（`.../Library/Containers/<UUID>/Data/Documents`）
 */
const IOS_SANDBOX_DOCUMENTS_PATTERN =
    /^(\/(?:.*?\/)?(?:Containers\/Data\/Application\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/Documents|Library\/Containers\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/Data\/Documents))(\/.*)?$/i;

/** iOS 沙盒 Documents 路径的逻辑身份根（仅用于跨容器刷新稳定的身份哈希 / 等价判定） */
const IOS_SANDBOX_LOGICAL_ROOT = 'ios-documents://';

/**
 * 将 iOS 沙盒 Documents 下的裸绝对路径重锚定到当前容器的 `currentDocumentsDir`；
 * 非 iOS 沙盒路径、或 `currentDocumentsDir` 本身不是 iOS 沙盒目录时原样返回
 */
export function reanchorIosSandboxPath(
    path: string,
    currentDocumentsDir: string,
): string {
    const root = normalizeAbsoluteDir(currentDocumentsDir);
    if (!root || !IOS_SANDBOX_DOCUMENTS_PATTERN.test(root)) {
        return path;
    }
    const match = IOS_SANDBOX_DOCUMENTS_PATTERN.exec(path);
    if (!match) {
        return path;
    }
    const suffix = match[2] ?? '';
    return match[1] === root ? path : `${root}${suffix}`;
}

/**
 * 将 iOS 沙盒 Documents 下的 `file://` URI 或裸绝对路径重锚定到当前容器的 `currentDocumentsDir`；
 * `file://` URI 会保留原 scheme、子路径百分号编码及 `?query`/`#fragment` 后缀，非本地沙盒地址原样返回
 */
export function reanchorIosSandboxUri(
    uriOrPath: string,
    currentDocumentsDir: string,
): string {
    if (/^file:\/\//i.test(uriOrPath)) {
        const root = normalizeAbsoluteDir(currentDocumentsDir);
        if (!root || !IOS_SANDBOX_DOCUMENTS_PATTERN.test(root)) {
            return uriOrPath;
        }
        const scheme = uriOrPath.slice(0, 'file://'.length);
        const rest = uriOrPath.slice('file://'.length);
        const hash = rest.indexOf('#');
        const query = rest.indexOf('?');
        const suffixStart = Math.min(
            hash < 0 ? rest.length : hash,
            query < 0 ? rest.length : query,
        );
        const rawPath = rest.slice(0, suffixStart);
        const uriSuffix = rest.slice(suffixStart);
        const match = IOS_SANDBOX_DOCUMENTS_PATTERN.exec(rawPath);
        if (!match) {
            return uriOrPath;
        }
        const encodedRoot = root.split('/').map(encodeURIComponent).join('/');
        const nextPath = `${encodedRoot}${match[2] ?? ''}`;
        return nextPath === rawPath
            ? uriOrPath
            : `${scheme}${nextPath}${uriSuffix}`;
    }
    return reanchorIosSandboxPath(uriOrPath, currentDocumentsDir);
}

/**
 * 将 iOS 沙盒 Documents 绝对路径折叠为与容器 UUID 无关的逻辑路径
 * （`ios-documents:///<subpath>`，Documents 根本身为 `ios-documents://`）；
 * 非 iOS 沙盒路径原样返回，保证 Android 路径与上游完全一致
 */
export function toLogicalIdentityPath(path: string): string {
    const match = IOS_SANDBOX_DOCUMENTS_PATTERN.exec(path);
    if (!match) {
        return path;
    }
    const subpath = match[2] && match[2] !== '/' ? match[2] : '';
    return `${IOS_SANDBOX_LOGICAL_ROOT}${subpath}`;
}

/**
 * 生成用于「是否同一本地文件」比对的规范键（仅用于等价比较，不替代原始路径展示或读写）：
 * 剥离 `file://`、去尾斜杠，并将 `/sdcard/...` 等主存储别名按段边界对齐到 `/storage/emulated/0/...`，
 * 同时把 iOS 沙盒 Documents 路径折叠到容器 UUID 无关的逻辑根
 */
export function filePathKey(path: string): string {
    const bare = stripTrailingSlash(stripFileScheme(path.trim()));
    for (const alias of ANDROID_STORAGE_ALIASES) {
        if (isAtOrUnderDir(bare, alias)) {
            return ANDROID_PRIMARY_STORAGE + bare.slice(alias.length);
        }
    }
    return toLogicalIdentityPath(bare);
}

/** 两个路径字符串（含 `file://`、`/sdcard` 别名或 iOS 容器 UUID 差异）是否指向同一本地文件位置 */
export function isSameFilePath(a: string, b: string): boolean {
    return a === b || filePathKey(a) === filePathKey(b);
}
