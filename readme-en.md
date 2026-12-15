# MusicFree-ios

[中文](./readme.md) | **English**

[![Download](https://img.shields.io/github/downloads/zhuguibiao/MusicFree-ios/total)](https://github.com/zhuguibiao/MusicFree-ios/releases)
![GitHub package.json version](https://img.shields.io/github/package-json/v/zhuguibiao/MusicFree-ios)

**For more information, please refer to the original project: <https://github.com/maotoumao/MusicFree#readme>**
> iOS adaptation based on MusicFree, providing ready-to-sideload IPA packages.

## Download MusicFree iOS 1.0.1

**[Download IPA (20.1 MiB)](https://github.com/zhuguibiao/MusicFree-ios/releases/download/v1.0.1-ios/MusicFree-v1.0.1-ios.ipa)** · [SHA-256 checksum](https://github.com/zhuguibiao/MusicFree-ios/releases/download/v1.0.1-ios/MusicFree-v1.0.1-ios.ipa.sha256) · [Release notes and known issues](https://github.com/zhuguibiao/MusicFree-ios/releases/tag/v1.0.1-ios) · [All releases](https://github.com/zhuguibiao/MusicFree-ios/releases)

The same unsigned IPA works on iPhone and iPad running iOS or iPadOS 16.4 or later. If you use 0.6.2, read the upgrade advice below before installing.

<details>
<summary>Verify the IPA on macOS</summary>

Save the IPA and checksum file in the same folder. Open Terminal in that folder and run this command before signing the IPA.

```bash
shasum -a 256 -c MusicFree-v1.0.1-ios.ipa.sha256
```

The output `MusicFree-v1.0.1-ios.ipa: OK` confirms that the file matches the published checksum.

</details>

## Compatibility
- **Minimum OS**: `iOS 16.4` / `iPadOS 16.4` or later (`arm64` devices, universal iPhone + iPad build; also runs on Apple Silicon Macs in iPad mode)
- **Signing**: Unsigned Release IPA (`MusicFree-v*-ios.ipa`) ready for sideloading via AltStore / SideStore / Sideloadly or permanent install via TrollStore

## IPA Installation & Re-signing
1. AltStore / SideStore (Recommended for non-jailbroken devices)
   - [AltStore Official Site](https://faq.altstore.io/) / [SideStore Official Site](https://sideload.org/)
   - [Guide](https://telegra.ph/AltStore-%E4%B8%8B%E8%BC%89%E6%95%99%E5%AD%B8-03-02)
2. Sideloadly
   - [Sideloadly Official Site](https://sideloadly.io/)
   - [Guide](https://telegra.ph/AltStore-%E4%B8%8B%E8%BC%89%E6%95%99%E5%AD%B8-03-02)
3. TrollStore (Permanent installation on TrollStore-compatible iOS versions)

> On iOS 16 and later, enable **Developer Mode** in Settings → Privacy & Security → Developer Mode for self-signed installs. For renewals and updates, use the same account and app identifier to install over the existing app. **Keep the existing app installed.**
>
> **Before upgrading from 0.6.2**, add important downloads to a playlist and save a separate copy of the audio. The old JSON backup excludes audio. Songs may still play from playlists even if Download Manager shows zero completed downloads. Downloading them again in bulk can create duplicates.

## Supported Features & Differences vs Android v1.0.1
- **Supported on iOS**:
  - Native `MFAudioEngine` streaming & disk cache (background playback, lock-screen controls, HTTP & Bilibili `.m4s` magic-byte sniffing, automatic `Range` stream recovery)
  - **Native Download Manager** (`NativeDownloadEngine` with multi-task queue, HTTP Range resume, container sniffing, and TagLib metadata & embedded cover art)
  - **5-Band Real-Time Equalizer (EQ)** (`MTAudioProcessingTap` + `AUNBandEQ` with 9 presets and custom band gains)
  - Word-by-word lyrics, translation/romanization, LRC import & offset adjustment
  - Opening external audio files from the Files app / Share Sheet (persisted into sandbox `Documents/Inbox` for offline replay across restarts)
  - Custom themes, multi-language UI, WebDAV & Files app backup/restore, `musicfree://install` deep links, and `.js` plugin file imports
- **Platform-limited / Not provided on iOS**: full-storage local music directory scanner (use "Open in MusicFree" from Files instead), system-wide floating lyrics overlay, home-screen widgets, CarPlay.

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
