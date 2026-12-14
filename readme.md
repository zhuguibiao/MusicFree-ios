# MusicFree-ios

**中文** | [English](./readme-en.md)

[![Download](https://img.shields.io/github/downloads/zhuguibiao/MusicFree-ios/total)](https://github.com/zhuguibiao/MusicFree-ios/releases)
![GitHub package.json version](https://img.shields.io/github/package-json/v/zhuguibiao/MusicFree-ios)

**更多信息请参考原项目 <https://github.com/maotoumao/MusicFree#readme>**
> 基于 MusicFree 修改和适配的 iOS 版本，提供可用的 IPA 安装包。

## IPA 下载地址
[IPA 下载地址](https://github.com/zhuguibiao/MusicFree-ios/releases)

## IPA 安装
1. AltStore（推荐）
   - [AltStore 官网](https://faq.altstore.io/)
   - [文字说明](https://telegra.ph/AltStore-%E4%B8%8B%E8%BC%89%E6%95%99%E5%AD%B8-03-02)
2. Sideloadly
   - [Sideloadly 官网](https://sideloadly.io/)
   - [文字说明](https://telegra.ph/AltStore-%E4%B8%8B%E8%BC%89%E6%95%99%E5%AD%B8-03-02)
3. 其它自签工具……

## 与原版 Android 1.0.1 的已知差异
- 支持自研 iOS 原生播放引擎（后台播放、锁屏控制、歌词逐字高亮、翻译/音译、自定义主题、WebDAV / 本机「文件」导出备份、`musicfree://install` 与打开 `.js` 安装插件、从「文件」打开音频文件播放）
- 暂未支持（iOS 原生侧待补齐或受系统限制）：原生下载管理、本地音乐库全盘扫描、均衡器（EQ）、DASH 流媒体、悬浮歌词、桌面小组件、CarPlay

## 插件
- [iOS B站插件](https://raw.githubusercontent.com/zhuguibiao/m-plugins/refs/heads/main/bilibili.js)：修复原 B 站插件在 iOS 上的使用问题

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
