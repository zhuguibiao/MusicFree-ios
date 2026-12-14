internal import Expo
import React
import ReactAppDependencyProvider

@main
class AppDelegate: ExpoAppDelegate, ExpoReactNativeFactoryProvider {
  var window: UIWindow?

  var reactNativeDelegate: ExpoReactNativeFactoryDelegate?
  var reactNativeFactory: RCTReactNativeFactory?

  var reactNativeFactoryModuleName: String { "MusicFree" }

  // 只建 factory；窗口与 React Native 启动由 SceneDelegate 在场景连接时完成（iOS 27 SDK 强制场景生命周期）
  public override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    let delegate = ReactNativeDelegate()
    let factory = ExpoReactNativeFactory(delegate: delegate)
    delegate.dependencyProvider = RCTAppDependencyProvider()

    reactNativeDelegate = delegate
    reactNativeFactory = factory

    purgeStaleInbox()

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private static let audioExtensions: Set<String> = [
    "mp3", "flac", "m4a", "m4b", "aac", "wav", "ogg", "ape", "wma", "opus",
  ]

  /// 「用 MusicFree 打开」落入 Documents/Inbox 的副本清理：
  /// 插件(.js) / 备份(.json) 等一次性导入文件满 24 小时即清；
  /// 音频文件因无本地扫描入库且会被播放队列 / 历史跨重启引用，延长保留 30 天（目录已标记不进 iCloud 备份）
  private func purgeStaleInbox() {
    let fm = FileManager.default
    let keys: [URLResourceKey] = [.addedToDirectoryDateKey, .contentModificationDateKey]
    guard let inbox = Inbox.url,
      let entries = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: keys)
    else { return }
    Inbox.excludeFromBackup()
    let now = Date()
    let transientCutoff = now.addingTimeInterval(-24 * 60 * 60)
    let audioCutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)
    for entry in entries {
      guard let values = try? entry.resourceValues(forKeys: Set(keys)) else { continue }
      let timestamp = [values.addedToDirectoryDate, values.contentModificationDate]
        .compactMap { $0 }
        .max()
      guard let timestamp else { continue }
      let isAudio = Self.audioExtensions.contains(entry.pathExtension.lowercased())
      if timestamp < (isAudio ? audioCutoff : transientCutoff) {
        try? fm.removeItem(at: entry)
      }
    }
  }

}

/// 系统交付的「打开方式」文件所在目录；首次交付时才由系统创建，故收到文件 URL 时也要补设不备份
enum Inbox {
  static var url: URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
      .appendingPathComponent("Inbox", isDirectory: true)
  }

  static func excludeFromBackup() {
    guard var inbox = url, FileManager.default.fileExists(atPath: inbox.path) else { return }
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? inbox.setResourceValues(values)
  }
}

class SceneDelegate: ExpoAppSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    if connectionOptions.urlContexts.contains(where: { $0.url.isFileURL }) { Inbox.excludeFromBackup() }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    if URLContexts.contains(where: { $0.url.isFileURL }) { Inbox.excludeFromBackup() }
    super.scene(scene, openURLContexts: URLContexts)
  }
}

class ReactNativeDelegate: ExpoReactNativeFactoryDelegate {
  override func sourceURL(for bridge: RCTBridge) -> URL? {
    bridge.bundleURL ?? bundleURL()
  }

  override func bundleURL() -> URL? {
#if DEBUG
    RCTBundleURLProvider.sharedSettings().jsBundleURL(forBundleRoot: "index")
#else
    Bundle.main.url(forResource: "main", withExtension: "jsbundle")
#endif
  }
}
