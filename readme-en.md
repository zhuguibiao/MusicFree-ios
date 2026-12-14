# MusicFree-ios

[中文](./readme.md) | **English**

[![Download](https://img.shields.io/github/downloads/zhuguibiao/MusicFree-ios/total)](https://github.com/zhuguibiao/MusicFree-ios/releases)
![GitHub package.json version](https://img.shields.io/github/package-json/v/zhuguibiao/MusicFree-ios)

**For more information, please refer to the original project: <https://github.com/maotoumao/MusicFree#readme>**
> iOS adaptation based on MusicFree, providing ready-to-sideload IPA packages.

## IPA Download
[GitHub Releases](https://github.com/zhuguibiao/MusicFree-ios/releases)

## IPA Installation
1. AltStore (Recommended)
   - [AltStore Official Site](https://faq.altstore.io/)
   - [Guide](https://telegra.ph/AltStore-%E4%B8%8B%E8%BC%89%E6%95%99%E5%AD%B8-03-02)
2. Sideloadly
   - [Sideloadly Official Site](https://sideloadly.io/)
   - [Guide](https://telegra.ph/AltStore-%E4%B8%8B%E8%BC%89%E6%95%99%E5%AD%B8-03-02)

## Known Differences vs Android v1.0.1
- Supported on iOS: native `MFAudioEngine` playback (background audio & lock-screen controls), word-by-word lyrics & translation/romanization, custom themes, WebDAV & Files app backup export, `musicfree://install` links, opening `.js` plugins and audio files from Files.
- Not yet implemented / platform-limited on iOS: native download manager, local music library scanner, EQ, DASH streaming, floating lyrics, home-screen widgets, CarPlay.

## Development & Build

### Verified Toolchain
- Upstream Base: [maotoumao/MusicFree v1.0.1+](https://github.com/maotoumao/MusicFree/releases/tag/v1.0.1)
- React Native: `0.88.1` (New Architecture) / React `19.3.0` / Expo SDK `58`
- Node.js: `>= 22.22.1` (verified on `24.18.0`)
- Package Manager: `npm` (`package-lock.json`)
- CocoaPods: `1.17.0` (`brew install cocoapods`)
- Xcode: `26.5` (iOS Deployment Target `16.4`)

### Local Development
```bash
git submodule update --init --recursive
npm ci
cd ios && LANG=en_US.UTF-8 pod install && cd ..

# Terminal 1: start Expo dev server
npm start

# Terminal 2: launch iOS Simulator
npm run ios
```

> If you manage Node via `nvm` / `fnm`, create `ios/.xcode.env.local` with `export NODE_BINARY=/path/to/node` for Xcode GUI builds.

### Generate IPA
1. Command-line unsigned Release `.app` (for AltStore / Sideloadly / TrollStore):
   ```bash
   cd ios
   xcodebuild -workspace MusicFree.xcworkspace -scheme MusicFree \
     -configuration Release -destination 'generic/platform=iOS' \
     CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
   ```
2. Or open `ios/MusicFree.xcworkspace` in Xcode, configure your Signing Team, set Build Configuration to `Release`, and build.
3. Package into `.ipa`:
   - Locate `MusicFree.app` under `~/Library/Developer/Xcode/DerivedData/MusicFree-*/Build/Products/Release-iphoneos/`
   - Place `MusicFree.app` inside a `Payload/` folder, zip `Payload/`, and rename `Payload.zip` to `MusicFree.ipa`.
