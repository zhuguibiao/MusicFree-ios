# MusicFree-ios

**中文** | [English](./readme-en.md)

[![Download](https://img.shields.io/github/downloads/zhuguibiao/MusicFree-ios/total)](https://github.com/zhuguibiao/MusicFree-ios/releases)
![GitHub package.json version](https://img.shields.io/github/package-json/v/zhuguibiao/MusicFree-ios)

**更多信息请参考原项目 <https://github.com/maotoumao/MusicFree#readme>**
> 基于 MusicFree 修改和适配的 iOS 版本，提供可用的 IPA 安装包。

## 下载 MusicFree iOS 1.0.1

**[下载 IPA（20.1 MiB）](https://github.com/zhuguibiao/MusicFree-ios/releases/download/v1.0.1-ios/MusicFree-v1.0.1-ios.ipa)** · [SHA-256 校验文件](https://github.com/zhuguibiao/MusicFree-ios/releases/download/v1.0.1-ios/MusicFree-v1.0.1-ios.ipa.sha256) · [更新说明与已知问题](https://github.com/zhuguibiao/MusicFree-ios/releases/tag/v1.0.1-ios) · [全部版本](https://github.com/zhuguibiao/MusicFree-ios/releases)

iPhone 和 iPad 共用同一个未签名安装包，要求 iOS 或 iPadOS 16.4 及以上版本。从 0.6.2 升级前，请先阅读下方的升级提醒。

<details>
<summary>在 macOS 上校验下载的 IPA</summary>

请将 IPA 和校验文件保存到同一目录。在该目录打开终端，签名前运行以下命令。

```bash
shasum -a 256 -c MusicFree-v1.0.1-ios.ipa.sha256
```

出现 `MusicFree-v1.0.1-ios.ipa: OK` 表示文件与发布时的校验值一致。

</details>

## 兼容环境
- **系统要求**：`iOS 16.4` / `iPadOS 16.4` 及以上（`arm64` 真机，iPhone + iPad 原生双端通用；Apple Silicon Mac 可通过 PlayCover 或自签以 iPad 模式运行）
- **签名说明**：Release 页提供无签名原包（`MusicFree-v*-ios.ipa`），支持通过 AltStore / SideStore / Sideloadly / 爱思助手自签或 TrollStore 安装

## IPA 安装与续签
1. AltStore / SideStore（推荐非越狱设备，支持手机端自动续签）
   - [AltStore 官网](https://faq.altstore.io/) / [SideStore 官网](https://sideload.org/)
   - [文字说明](https://telegra.ph/AltStore-%E4%B8%8B%E8%BC%89%E6%95%99%E5%AD%B8-03-02)
2. Sideloadly / 爱思助手
   - [Sideloadly 官网](https://sideloadly.io/)
   - [文字说明](https://telegra.ph/AltStore-%E4%B8%8B%E8%BC%89%E6%95%99%E5%AD%B8-03-02)
3. TrollStore 巨魔商店（支持巨魔的系统版本可直接永久免签安装）

> 在 iOS 16 及以上版本自签安装后，请在「设置 → 隐私与安全性 → 开发者模式」中开启开发者模式。续签或升级时，请使用同一账号和应用标识覆盖安装，**请勿删除旧 App**。
>
> **从 0.6.2 升级前**，建议先把重要下载加入歌单，另存音频文件。旧版 JSON 备份不包含音频。升级后，旧文件可能仍能从歌单播放，但下载管理可能显示 0 首。批量重新下载可能会多存一份。

## 功能支持与原版 Android 1.0.1 差异
- **iOS 已支持**：
  - 自研原生播放与磁盘缓存引擎（后台播放、锁屏与控制中心控制、HTTP 与 B 站 `.m4s` 魔数嗅探播放及断流 `Range` 自动续传）
  - **原生离线下载管理**（多任务队列、断点续传、容器格式嗅探、TagLib 歌曲元数据与内嵌封面写入）
  - **5 段实时均衡器（EQ）**（`MTAudioProcessingTap` + `AUNBandEQ`，支持 9 种预设与自定义频段调节）
  - 逐字高亮歌词、翻译 / 音译、LRC 导入与歌词时间偏移调整
  - 从系统「文件」App / 其他应用打开本地音频文件（自动持久化至沙盒 `Documents/Inbox`，重启可离线重播）
  - 自定义主题、多语言、WebDAV 与本机「文件」导出/恢复备份、`musicfree://install` 与打开 `.js` 安装插件
- **受 iOS 系统限制暂未提供**：本地音乐库全盘目录扫描（改用从「文件」打开导入）、系统全局桌面悬浮窗歌词、桌面小组件、CarPlay

## 插件
- 本版本已原生兼容官方 `MusicFreePlugins`（含原版 B 站 `.m4s` 插件）；同时保留 [iOS B站备用插件](https://raw.githubusercontent.com/zhuguibiao/m-plugins/refs/heads/main/bilibili.js) 供按需选用

## 开发与构建

### 工具版本（已验证）
- 上游代码基准：[maotoumao/MusicFree v1.0.1+](https://github.com/maotoumao/MusicFree/releases/tag/v1.0.1)
- React Native：`0.88.1`（New Architecture） / React `19.3.0` / Expo SDK `58`
- Node.js：`>= 22.22.1`（本机验证：`24.18.0`）
- 包管理器：`npm`（使用 `package-lock.json`）
- CocoaPods：`1.17.0`（`brew install cocoapods`）
- Xcode：`26.5`（iOS Deployment Target `16.4`）

### 本地开发
```bash
git submodule update --init --recursive
npm ci
cd ios && LANG=en_US.UTF-8 pod install && cd ..

# 终端 1：启动 Expo 开发服务器
npm start

# 终端 2：运行到 iOS 模拟器
npm run ios
```

> 使用 `nvm` / `fnm` 管理 Node 时，若直接从 Xcode GUI 构建，请在 `ios/.xcode.env.local` 中显式指定 `export NODE_BINARY=/path/to/node`。

### 生成 IPA
1. 方式一：命令行构建无签名 Release `.app`（适用于 AltStore / Sideloadly / TrollStore 重签安装）
   ```bash
   cd ios
   xcodebuild -workspace MusicFree.xcworkspace -scheme MusicFree \
     -configuration Release -destination 'generic/platform=iOS' \
     CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
   ```
2. 方式二：Xcode GUI 打包
   - 打开 `ios/MusicFree.xcworkspace`
   - 在 Target `MusicFree` > `Signing & Capabilities` 中配置个人开发者证书（`Background Modes: Audio` 已预设在 `Info.plist`）
   - 在 `Product > Scheme > Edit Scheme > Run` 将 `Build Configuration` 切换为 `Release` 后构建
3. 打包为 `.ipa`：
   - 在 `~/Library/Developer/Xcode/DerivedData/MusicFree-*/Build/Products/Release-iphoneos/` 找到 `MusicFree.app`
   - 新建 `Payload` 目录，将 `MusicFree.app` 复制进去，压缩 `Payload` 为 `Payload.zip` 并重命名为 `MusicFree.ipa`
