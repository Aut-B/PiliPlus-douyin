import Foundation
import UIKit
import WebKit
import Flutter

// 抖音 / TikTok 的原生能力层。
//
// 代码来自旧树 `ci-snapshot-build/ios/Runner/AppDelegate.swift`（在 6S 上真机
// 验证过的那一份），按功能块原样移植，只去掉与产品无关的自装卸和 QA 埋点。
//
// 为什么必须移植：`lib/pages/douyin/*.dart` 依赖 `piliplus/shortvideo_web`
// 这个 MethodChannel 做四件事——网页登录、抓收藏、重新解析直链、原生下载。
// 重建到 2.2.1 基线时只搬了 Dart 层，原生这一侧漏了，通道根本不存在，于是：
//
//   * 「打开网页 / 抓取」点下去没有任何反应（open 无实现）；
//   * 收藏里存的是签名直链，几小时就过期。兜底的 resolvePlayUrl 不存在，
//     只能拿过期地址去播 —— 等很久，或者只有声音没有画面；
//   * cookies 拿不到，本地缓存明明命中也要先等这一步，拖慢开播；
//   * 原生下载不可用，缓存进度和「缓存到本地」都是假的。
//
// 也就是说：播放页那些「点不动 / 慢 / 没声音没画面」的表象，根因在这里。

/// 抖音 / TikTok 收藏的抓取网页。
///
/// 走原生 WKWebView 而不是 flutter_inappwebview：后者是 Flutter 的 platform view，
/// 在这套 iOS 构建里创建出来只有一片白（连页面都不渲染）。原生这边和 Kumone 用的是
/// 同一套代码路径，已经在真机上验证可用。
final class ShortVideoWebViewPlugin: NSObject, FlutterPlugin {
  static let channelName = "piliplus/shortvideo_web"

  private let channel: FlutterMethodChannel
  private var webController: ShortVideoWebViewController?

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = ShortVideoWebViewPlugin(channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "open":
      guard let args = call.arguments as? [String: Any] else {
        result(FlutterError(code: "bad_args", message: "缺少参数", details: nil))
        return
      }
      if present(args: args) {
        result(nil)
      } else {
        result(FlutterError(
          code: "no_presenter",
          message: "找不到可用的窗口，无法打开网页",
          details: nil
        ))
      }
    case "close":
      webController?.closeSelf()
      result(nil)
    case "start":
      webController?.startCollecting()
      result(nil)
    case "stop":
      webController?.stopCollecting()
      result(nil)
    case "cookies":
      // 抖音 / TikTok 的 CDN 会按网页会话校验：Kumone 用 URLSession 下载时
      // 自动带上了 WKWebView 存在 HTTPCookieStorage 里的 cookie，而 Dart 的
      // HttpClient 是独立 cookie 罐，一个都不带——这就是「Kumone 下得动、
      // PiliPlus 0%」的根因。这里把网页的 cookie 交出去。
      let needle = (call.arguments as? [String: Any])?["domain"] as? String ?? ""
      WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
        let list: [[String: String]] = cookies.compactMap { cookie in
          if !needle.isEmpty, !cookie.domain.contains(needle) { return nil }
          return [
            "name": cookie.name,
            "value": cookie.value,
            "domain": cookie.domain,
            "path": cookie.path,
          ]
        }
        DispatchQueue.main.async { result(list) }
      }
    case "hasSession":
      let args = call.arguments as? [String: Any] ?? [:]
      let domain = args["domain"] as? String ?? ""
      ShortVideoCookies.hasSession(for: domain) { loggedIn in
        result(loggedIn)
      }
    case "refreshSession":
      let args = call.arguments as? [String: Any] ?? [:]
      let domain = args["domain"] as? String ?? ""
      let rawURL = args["url"] as? String ?? ""
      let userAgent = args["userAgent"] as? String ?? ""
      guard let url = URL(string: rawURL) else {
        result(false)
        return
      }
      ShortVideoSessionRefresher(
        domain: domain,
        url: url,
        userAgent: userAgent
      ) { loggedIn in
        result(loggedIn)
      }.start()
    case "deviceMemory":
      // 设备物理内存（字节）。Dart 侧据此决定短视频走不走「低内存」那套策略
      // （串行下载、缓存上限更小、解码缓冲压到最低）——6S 这类 2GB 机器顶不住。
      result(Int(ProcessInfo.processInfo.physicalMemory))
    case "resolvePlayUrl":
      // 收藏里存的直链带签名，过几个小时就 403（TikTok 必过期）。这里用一个
      // 离屏 WKWebView 打开视频页，从页面自带的 JSON 里把新直链抠出来——
      // 和用户在浏览器里打开同一条视频走的是同一条路径。
      let args = call.arguments as? [String: Any] ?? [:]
      let videoId = args["videoId"] as? String ?? ""
      guard !videoId.isEmpty else {
        result(ShortVideoPlayMeta.emptyPayload(reason: "notfound"))
        return
      }
      ShortVideoPlayResolver(
        videoId: videoId,
        platform: args["platform"] as? String ?? "tiktok",
        userAgent: args["userAgent"] as? String ?? ""
      ) { url, reason, meta in
        DispatchQueue.main.async {
          result(meta.payload(url: url ?? "", reason: reason))
        }
      }.start()
    case "resolveComments":
      // 收藏接口只回视频元数据，评论要回视频页里拿。这里开一个离屏 WKWebView，
      // 注入只关心评论列表的 hook，页面自己发出的评论请求会被截下来。
      // 最多等约 20 秒；取不到就回空，Dart 侧按 login/blocked/network/empty
      // 给对应提示和网页入口。
      let commentArgs = call.arguments as? [String: Any] ?? [:]
      let commentVideoId = commentArgs["videoId"] as? String ?? ""
      guard !commentVideoId.isEmpty else {
        result(["comments": [], "reason": "blocked"])
        return
      }
      let limit = commentArgs["limit"] as? Int ?? 40
      ShortVideoCommentResolver(
        videoId: commentVideoId,
        platform: commentArgs["platform"] as? String ?? "douyin",
        userAgent: commentArgs["userAgent"] as? String ?? "",
        limit: max(1, min(limit, 80))
      ) { comments, reason in
        DispatchQueue.main.async {
          result(["comments": comments, "reason": reason])
        }
      }.start()
    case "download":
      // TikTok 的 CDN 按网页会话校验：Dart 的 HttpClient 一个 cookie 都不带。
      // 用 URLSession 并把 WKWebView 的 cookie 显式塞进请求头，这条路径和
      // Kumone 真机上验证过的一致。
      let args = call.arguments as? [String: Any] ?? [:]
      let id = args["id"] as? Int ?? 0
      let urls = args["urls"] as? [String] ?? []
      let dest = args["destPath"] as? String ?? ""
      guard !urls.isEmpty, !dest.isEmpty else {
        result(["error": "缺少下载参数"])
        return
      }
      let downloader = ShortVideoNativeDownloader(
        urls: urls,
        destPath: dest,
        userAgent: args["userAgent"] as? String ?? "",
        referer: args["referer"] as? String ?? "",
        cookieDomain: args["cookieDomain"] as? String ?? "",
        progress: { [weak self] value in
          DispatchQueue.main.async {
            self?.channel.invokeMethod(
              "downloadProgress",
              arguments: ["id": id, "progress": value]
            )
          }
        }
      ) { path, error in
        DispatchQueue.main.async {
          if let path = path {
            result(["path": path])
          } else {
            result(["error": error ?? "下载失败"])
          }
        }
      }
      downloader.start()
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func present(args: [String: Any]) -> Bool {
    guard let root = Self.topViewController() else {
      NSLog("[ShortVideoWeb] no top view controller")
      return false
    }
    let controller = ShortVideoWebViewController(args: args) { [weak self] method, payload in
      self?.channel.invokeMethod(method, arguments: payload)
    }
    webController = controller
    // 237 闪退根因：打开后 Dart 立刻发 `start`，若此时 `viewDidLoad` 还没跑，
    // `webView`（隐式解包）为 nil，`startCollecting()` 读 `webView.url` 直接崩。
    // 这里先把 view 建出来，保证 webView 一定存在。
    controller.loadViewIfNeeded()
    let navigation = UINavigationController(rootViewController: controller)
    navigation.modalPresentationStyle = .fullScreen
    navigation.view.backgroundColor = .systemBackground
    root.present(navigation, animated: true)
    NSLog("[ShortVideoWeb] presented from \(type(of: root))")
    return true
  }

  private static func topViewController() -> UIViewController? {
    var root: UIViewController?
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      for window in windowScene.windows where window.isKeyWindow {
        root = window.rootViewController
        break
      }
      if root != nil { break }
    }
    if root == nil {
      root = UIApplication.shared.windows.first(where: { $0.isKeyWindow })?.rootViewController
    }
    if root == nil {
      root = UIApplication.shared.windows.first?.rootViewController
    }
    var top = root
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}

final class ShortVideoWebViewController: UIViewController {
  private let args: [String: Any]
  private let emit: (String, Any?) -> Void

  private var webView: WKWebView!
  private let statusLabel = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let hintButton = UIButton(type: .system)
  private lazy var startButton = UIBarButtonItem(
    title: "开始抓取",
    style: .done,
    target: self,
    action: #selector(toggleCollecting)
  )

  private var timer: Timer?
  private var idleRounds = 0
  private var lastCount = 0
  private var received = 0
  private var startedAt = Date()
  private var collecting = false
  private var didNotifyClose = false
  private var hookInstalled = false
  private var pendingStart = false
  private var didFinishLoading = false
  private var reloadingForCollect = false
  private var popup: ShortVideoPopupController?
  private var lastPopupURL = ""
  private var lastPopupAt = Date.distantPast
  /// 登录完成轮询的代号：每次点登录加一，旧的轮询发现代号变了就自己停。
  private var loginWatchGeneration = 0
  /// 这次点登录之后，登录浮层到底有没有出现过。
  private var loginDialogSeen = false
  /// 点登录的这次尝试：1.5s 兜底加载和 8s 慢加载提示都靠它判定是否过期。
  private var loginAttemptGeneration = 0
  /// 这次登录是否已经成功；成功后不再触发兜底加载 / 慢加载提示。
  private var loginSucceeded = false
  /// 兜底登录地址是否已加载过，避免 1.5s 检查重复整页 load。
  private var loginFallbackLoaded = false
  /// 兜底地址加载完后又点过一次官方登录入口，避免反复 reload 兜底页。
  private var loginFallbackClicked = false
  /// 页面加载完后探测登录态的代号：旧的回调不能覆盖新页面的提示。
  private var loginStateProbeGeneration = 0

  static func armedHookScript(hookScript: String) -> String {
    """
    (function () {
      var armed = false;
      try { armed = window.localStorage.getItem('__kumoneArm') === '1'; } catch (e) {}
      if (!armed) { return; }
      \(hookScript)
    })();
    """
  }

  /// 常驻的极轻量脚本：只接管 `window.open`。
  static let popupBridgeScript = """
  (function () {
    if (window.__kumonePopupBridge) { return; }
    window.__kumonePopupBridge = true;
    var realOpen = window.open;
    window.open = function (url, name, features) {
      var handle = null;
      try { handle = realOpen.apply(window, arguments); } catch (e) { handle = null; }
      try {
        var target = url ? String(url) : '';
        if (!handle && target && target !== 'about:blank') {
          window.webkit.messageHandlers.shortvideo.postMessage({ popup: target });
        }
      } catch (e) {}
      return handle;
    };
  })();
  """

  private var homeURL: String { args["url"] as? String ?? "https://www.douyin.com/" }
  private var favoritesURL: String { args["favoritesUrl"] as? String ?? homeURL }
  private var loginURL: String { args["loginUrl"] as? String ?? homeURL }
  private var userAgent: String { args["userAgent"] as? String ?? "" }
  private var hookScript: String { args["hookScript"] as? String ?? "" }
  private var driverScript: String { args["driverScript"] as? String ?? "" }
  /// 确定能拉起登录 UI 的地址：抖音的浮层只有 www.douyin.com 前端会拉起，
  /// TikTok 则直接用自己的 /login 页。
  ///
  /// 抖音这里还有一层：`sso.douyin.com` 只是一个登录**落地页**，卸载重装后
  /// WKWebView 的 data store 是空的，落地页经常是一张白纸（6S 上尤其明显，
  /// 桌面版首页光渲染就要几百 MB）。真正带二维码/手机号表单的是 passport
  /// 授权地址，所以兜底直接给这个——它不依赖首页前端，加载完就能看到登录表单。
  private var loginFallbackURL: String {
    if let explicit = args["loginFallbackUrl"] as? String, !explicit.isEmpty {
      return explicit
    }
    if loginURL.contains("douyin") {
      return ShortVideoWebViewController.douyinPassportLoginURL
    }
    if loginURL.contains("tiktok") { return "https://www.tiktok.com/login" }
    return homeURL
  }

  /// 抖音 passport 登录地址：带完整回调参数，页面自身会渲染登录表单。
  ///
  /// `redirect_uri` 指回首页即可，登录成功后 cookie 是写在 `.douyin.com`
  /// 域的，Dart 侧读 cookie 就能判定登录态，不依赖这个跳转真的完成。
  static let douyinPassportLoginURL =
    "https://sso.douyin.com/passport/web/login/?aid=6383"
    + "&account_sdk_source=web&sdk_version=2.2.4"
    + "&redirect_uri=https%3A%2F%2Fwww.douyin.com%2F"

  /// 6S 这类 2GB 机型：桌面版 douyin.com 首页渲染太重，登录入口常常出不来。
  ///
  /// 判据用物理内存，和 Dart 侧 `ShortVideoPerf` 保持一致（≤2.6GB 算低内存）。
  private var isLowMemoryDevice: Bool {
    ProcessInfo.processInfo.physicalMemory <= 2_600_000_000
  }

  private var cookieDomainNeedle: String {
    if let explicit = args["cookieDomain"] as? String, !explicit.isEmpty {
      return explicit
    }
    if homeURL.contains("douyin") { return "douyin.com" }
    if homeURL.contains("tiktok") { return "tiktok.com" }
    return ""
  }
  private var titleText: String { args["title"] as? String ?? "抓取" }

  init(args: [String: Any], emit: @escaping (String, Any?) -> Void) {
    self.args = args
    self.emit = emit
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    title = titleText
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      title: "关闭",
      style: .plain,
      target: self,
      action: #selector(closeSelf)
    )
    navigationItem.rightBarButtonItems = [
      startButton,
      UIBarButtonItem(
        image: UIImage(systemName: "arrow.clockwise"),
        style: .plain,
        target: self,
        action: #selector(reloadFavorites)
      ),
      UIBarButtonItem(
        image: UIImage(systemName: "person.crop.circle"),
        style: .plain,
        target: self,
        action: #selector(openLogin)
      ),
      UIBarButtonItem(
        image: UIImage(systemName: "safari"),
        style: .plain,
        target: self,
        action: #selector(openInSafari)
      ),
    ]

    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    configuration.defaultWebpagePreferences.preferredContentMode = .desktop
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
    configuration.userContentController.add(self, name: "shortvideo")
    // 只接管 window.open：登录阶段不注入抓取脚本，但弹窗被 WebKit 拦掉时
    // 连 delegate 都不回调，点了「登录」就是一点反应都没有。
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: ShortVideoWebViewController.popupBridgeScript,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
      )
    )
    // 只有点「开始抓取」之后（localStorage 标记为 1）才会真正装监听：
    // 接口请求必须发生在监听装好之后，否则页面早就把收藏拉完了，一段都收不到。
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: ShortVideoWebViewController.armedHookScript(
          hookScript: args["hookScript"] as? String ?? ""
        ),
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
      )
    )

    let web = WKWebView(frame: .zero, configuration: configuration)
    web.customUserAgent = userAgent
    web.navigationDelegate = self
    web.uiDelegate = self
    web.allowsBackForwardNavigationGestures = true
    web.isOpaque = true
    web.backgroundColor = .white
    web.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(web)

    statusLabel.font = .systemFont(ofSize: 12)
    statusLabel.textColor = .secondaryLabel
    statusLabel.numberOfLines = 3
    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(statusLabel)

    spinner.translatesAutoresizingMaskIntoConstraints = false
    spinner.hidesWhenStopped = true
    view.addSubview(spinner)

    hintButton.setTitle("网页空白？点这里重试", for: .normal)
    hintButton.titleLabel?.font = .systemFont(ofSize: 12)
    hintButton.translatesAutoresizingMaskIntoConstraints = false
    hintButton.addTarget(self, action: #selector(retry), for: .touchUpInside)
    hintButton.isHidden = true
    view.addSubview(hintButton)

    NSLayoutConstraint.activate([
      web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      web.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -6),
      statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      statusLabel.bottomAnchor.constraint(
        equalTo: hintButton.topAnchor,
        constant: -4
      ),
      hintButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      hintButton.bottomAnchor.constraint(
        equalTo: view.safeAreaLayoutGuide.bottomAnchor,
        constant: -8
      ),
      spinner.centerXAnchor.constraint(equalTo: web.centerXAnchor),
      spinner.centerYAnchor.constraint(equalTo: web.centerYAnchor),
    ])

    webView = web
    // loginFirst：Dart 侧判定是低内存机型（6S）时直接落在登录页。
    // 这类机器上首页要几百 MB 才渲染出来，用户往往只看到白屏，
    // 连右上角的登录按钮都找不到。
    let loginFirst = (args["loginFirst"] as? Bool) ?? false
    if loginFirst {
      loginFallbackLoaded = true
      loginFallbackClicked = true
      load(loginFallbackURL)
    } else {
      load(homeURL)
    }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    stopTimer()
    // 登录弹窗以 fullScreen present 时，本页也会收到 viewDidDisappear，但页面
    // 只是被盖住，并没有关闭。只有主网页自身（或所在导航控制器）真的在
    // dismiss 时才通知 closed，否则 didNotifyClose 会提前置位，用户关掉主网页
    // 后 Dart 再也收不到 closed，登录完成后的自动重试就失效了。
    guard presentedViewController == nil else { return }
    let navDismissing = navigationController?.isBeingDismissed ?? false
    guard isBeingDismissed || navDismissing else { return }
    notifyClosed()
  }

  /// 主网页真正关闭时只发一次 closed；present / dismiss 登录弹窗都不算。
  private func notifyClosed() {
    guard !didNotifyClose else { return }
    didNotifyClose = true
    emit("closed", nil)
  }

  // MARK: - Actions

  @objc func closeSelf() {
    stopTimer()
    // dismiss 完成后兜底判断一次：viewDidDisappear 的 isBeingDismissed 时序
    // 在部分系统版本上可能已复位；窗口已摘掉才说明主网页真的关了。
    dismiss(animated: true) { [weak self] in
      guard let self, self.view.window == nil else { return }
      self.notifyClosed()
    }
  }

  @objc private func reloadFavorites() {
    load(favoritesURL)
  }

  /// 打开登录。
  ///
  /// 直接 `load(loginURL)` 是不行的：`sso.douyin.com` 只是一个登录落地页，
  /// 登录浮层必须由 `www.douyin.com` 自己的前端拉起来，才有回调可以把 cookie
  /// 写进 douyin.com 域。卸载重装后 WKWebView 的 data store 是空的，未登录的
  /// 抖音首页会把侧栏「我的」和头像入口做成点不动的样式，用户于是「根本没有登录
  /// 入口」。这里改成：先在当前页面里用 JS 点官方登录按钮；1.5s 内没看到登录
  /// 浮层就 load 一个确定能拉起登录 UI 的地址；8s 仍没有任何登录界面就明确提示。
  @objc private func openLogin() {
    // 顺序：JS 点官方登录入口 → 1.5s 确认浮层可见 → 不可见就 load 兜底
    // 地址；8s 还没有任何登录 UI 就明确提示，避免用户一直干等。
    loginAttemptGeneration += 1
    let generation = loginAttemptGeneration
    loginDialogSeen = false
    loginSucceeded = false
    loginFallbackLoaded = false
    loginFallbackClicked = false
    // 6S（2GB）上桌面版首页本身就渲染不动，先点 JS 再等 1.5s 往往只等来
    // 一张白纸。这类机型直接走 passport 登录页，一步到位；其它机型保持
    // 「先点官方入口、拿不到再兜底」的原有顺序（能拿到浮层就不用跳页）。
    if isLowMemoryDevice && loginURL.contains("douyin") {
      loginFallbackLoaded = true
      loginFallbackClicked = true
      setStatus("正在打开登录页…")
      watchLoginCompletion()
      scheduleSlowLoginHint(generation: generation)
      load(ShortVideoWebViewController.douyinPassportLoginURL)
      return
    }
    setStatus("正在打开登录…")
    let script = ShortVideoWebViewController.loginTriggerScript
    watchLoginCompletion()
    scheduleSlowLoginHint(generation: generation)
    webView.evaluateJavaScript(script) { [weak self] result, error in
      guard let self, generation == self.loginAttemptGeneration,
            !self.loginSucceeded else { return }
      if error == nil, ShortVideoWebViewController.truthy(result) {
        self.setStatus("已调出登录浮层，扫码或手机号登录后等待自动刷新…")
        self.scheduleLoginConfirm(generation: generation)
        return
      }
      // 点了但浮层不一定真的出来，1.5s 后再确认；仍没有就 load 兜底地址。
      self.scheduleLoginConfirm(generation: generation)
    }
  }

  /// 1.5s 后确认登录 UI 到底出没出现；没出现就直接 load 兜底地址。
  private func scheduleLoginConfirm(generation: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      self?.confirmLoginVisible(generation: generation)
    }
  }

  private func confirmLoginVisible(generation: Int) {
    guard generation == loginAttemptGeneration, !loginSucceeded else { return }
    let current = (webView.url?.absoluteString ?? "").lowercased()
    if current.contains("login") || current.contains("sso") {
      loginDialogSeen = true
      hintButton.isHidden = true
      setStatus("已打开登录页，登录后会自动刷新…")
      return
    }
    webView.evaluateJavaScript(ShortVideoWebViewController.loginVisibleProbe) {
      [weak self] result, _ in
      guard let self, generation == self.loginAttemptGeneration,
            !self.loginSucceeded else { return }
      let map = result as? [String: Any] ?? [:]
      if ShortVideoWebViewController.truthy(map["visible"]) {
        self.loginDialogSeen = true
        self.hintButton.isHidden = true
        self.setStatus("已调出登录界面，扫码或手机号登录后会自动刷新…")
        return
      }
      guard !self.loginFallbackLoaded else {
        // 兜底页已经加载并又点过一次入口，浮层还是没出来：别再整页 load。
        self.setStatus("仍未看到登录界面，可点右上角刷新或在 Safari 打开")
        self.hintButton.isHidden = false
        return
      }
      self.loginFallbackLoaded = true
      self.setStatus("没有调到登录浮层，正在直接打开登录页…")
      self.load(self.loginFallbackURL)
    }
  }

  /// 点登录 8s 后既没看到浮层、也没跳到登录页：明确提示，别让用户干等。
  private func scheduleSlowLoginHint(generation: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
      guard let self, generation == self.loginAttemptGeneration,
            !self.loginSucceeded else { return }
      if self.loginDialogSeen { return }
      let current = (self.webView.url?.absoluteString ?? "").lowercased()
      if current.contains("login") || current.contains("sso") { return }
      // 兜底 load 之后浮层可能晚一点才出来，先再探一次再决定要不要提示。
      self.webView.evaluateJavaScript(
        ShortVideoWebViewController.loginVisibleProbe
      ) { [weak self] result, _ in
        guard let self, generation == self.loginAttemptGeneration,
              !self.loginSucceeded else { return }
        let map = result as? [String: Any] ?? [:]
        if ShortVideoWebViewController.truthy(map["visible"]) {
          self.loginDialogSeen = true
          self.setStatus("已调出登录界面，扫码或手机号登录后会自动刷新…")
          return
        }
        self.setStatus("加载较慢，可点右上角刷新或在 Safari 打开")
        self.hintButton.isHidden = false
      }
    }
  }

  /// `evaluateJavaScript` 把 JS 布尔桥接成 NSNumber 而不是 Bool，
  /// 直接 `as? Bool` 会永远失败，于是每次都被当成「没点到」退回 SSO。
  static func truthy(_ value: Any?) -> Bool {
    if let flag = value as? Bool { return flag }
    if let number = value as? NSNumber { return number.boolValue }
    return false
  }

  /// 1.5s 兜底判断和轮询共用：只认真正可见的登录浮层。
  static let loginVisibleProbe: String = """
  (function () {
    function visible(el) {
      if (!el) { return false; }
      var style = window.getComputedStyle(el);
      if (style.display === 'none' || style.visibility === 'hidden') { return false; }
      var rect = el.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) { return false; }
      var opacity = parseFloat(style.opacity || '1');
      return !(opacity < 0.05);
    }
    var selector = '[class*=login-container], [class*=loginModal], '
      + '[class*=login-modal], [id*=login-modal], [id*=login-panel], '
      + '[class*=LoginModal], [data-e2e=login-modal], [class*=TUXModal]';
    var dialog = document.querySelector(selector);
    if (visible(dialog)) { return { visible: true, seen: true }; }
    var dialogs = document.querySelectorAll('[role=dialog]');
    for (var i = 0; i < dialogs.length; i++) {
      var text = (dialogs[i].innerText || dialogs[i].textContent || '');
      if (text.length > 0
          && /登录|扫码|手机号|Log in|Sign up/i.test(text)
          && visible(dialogs[i])) {
        return { visible: true, seen: true };
      }
    }
    return { visible: false, seen: !!dialog };
  })();
  """

  /// 登录成功：停掉轮询并刷新当前页，把会话 cookie 带进页面渲染。
  ///
  /// 落在 passport 登录页时不能只 `reload()`——那张页面登录完会变成「登录成功」
  /// 之类的提示页，刷新它没有意义。这种情况要跳回首页，用户回来才能直接抓取。
  private func finishLoginSuccess() {
    guard !loginSucceeded else { return }
    loginSucceeded = true
    loginWatchGeneration += 1
    hintButton.isHidden = true
    if autoStartAfterLogin {
      // 登录前点过「开始抓取」/自动开始：登录成功直接去收藏页开抓。
      autoStartAfterLogin = false
      autoStartRequested = true
      if favoritesLoadCount < ShortVideoWebViewController.maxFavoritesLoads {
        pendingStart = true
        favoritesLoadRequested = true
        favoritesLoadCount += 1
        loginFallbackLoaded = false
        loginFallbackClicked = false
        setStatus("登录成功，正在打开收藏页并自动抓取…")
        load(favoritesURL)
        return
      }
    }
    let current = (webView.url?.absoluteString ?? "").lowercased()
    let onPassport = current.contains("passport") || current.contains("sso")
    if onPassport {
      setStatus("登录成功，正在回到首页…")
      loginFallbackLoaded = false
      loginFallbackClicked = false
      load(homeURL)
      return
    }
    setStatus("登录成功，正在刷新页面…")
    webView.reload()
  }

  /// 等登录完成，然后刷新当前页把登录态带进来。
  ///
  /// 抖音的登录浮层是前端自己管理的，登录完不会整页跳转，cookie 虽然写进了
  /// douyin.com 域，但当前页面上的旧渲染还是未登录状态；不刷新就抓不到收藏。
  private func watchLoginCompletion() {
    loginWatchGeneration += 1
    loginDialogSeen = false
    let generation = loginWatchGeneration
    pollLoginState(generation: generation, attempt: 0)
  }

  private func pollLoginState(generation: Int, attempt: Int) {
    guard generation == loginWatchGeneration, attempt < 60 else { return }
    // 先查会话 cookie：登录成功后站点写的是 httpOnly cookie，DOM 浮层
    // 不一定关闭，只看页面会一直等下去。
    ShortVideoCookies.hasSession(for: cookieDomainNeedle) { [weak self] loggedIn in
      guard let self, generation == self.loginWatchGeneration else { return }
      // 只有这次登录流程真的开始过（看到浮层 / 已跳登录页 / 走过兜底），
      // cookie 才算「这次登录成功」；否则用户本来就有会话时点登录会白刷一次。
      let current = (self.webView.url?.absoluteString ?? "").lowercased()
      let onLoginPage = current.contains("login") || current.contains("sso")
      let started = self.loginDialogSeen || onLoginPage ||
        self.loginFallbackLoaded
      if loggedIn && started {
        self.finishLoginSuccess()
        return
      }
      self.probeLoginState(generation: generation, attempt: attempt)
    }
  }

  private func probeLoginState(generation: Int, attempt: Int) {
    guard generation == loginWatchGeneration, attempt < 60 else { return }
    let probe = """
    (function () {
      var dialog = document.querySelector(
        '[class*=login-container], [class*=loginModal], [class*=login-modal], '
        + '[id*=login-modal], [id*=login-panel], [class*=LoginModal], '
        + '[data-e2e=login-modal], [class*=TUXModal]'
      );
      var dialogVisible = false;
      if (dialog) {
        var style = window.getComputedStyle(dialog);
        var rect = dialog.getBoundingClientRect();
        dialogVisible = style.display !== 'none'
          && style.visibility !== 'hidden'
          && rect.width > 0
          && rect.height > 0;
      }
      var avatar = document.querySelector(
        '[data-e2e*=user-info], [class*=userInfo], [class*=avatar]'
      );
      // seen 用来区分「登录浮层出现过又关掉」和「压根没弹出浮层」：
      // 未登录页面上也有 avatar 节点，只看它会一开头就误判成已登录。
      return { visible: dialogVisible, seen: !!dialog, avatar: !!avatar };
    })();
    """
    webView.evaluateJavaScript(probe) { [weak self] result, _ in
      guard let self, generation == self.loginWatchGeneration else { return }
      let map = result as? [String: Any] ?? [:]
      let visible = ShortVideoWebViewController.truthy(map["visible"])
      let seen = ShortVideoWebViewController.truthy(map["seen"])
      let avatar = ShortVideoWebViewController.truthy(map["avatar"])
      if seen { self.loginDialogSeen = true }
      // 判定登录完成：浮层曾出现过、现在已关闭，且页面上出现了登录态节点。
      if self.loginDialogSeen && !visible && avatar {
        self.finishLoginSuccess()
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
        self.probeLoginState(generation: generation, attempt: attempt + 1)
      }
    }
  }

  /// 在当前页面里找官方登录入口并点一下。
  ///
  /// 顺序：抖音头部的「登录」按钮 → 侧栏「我的」→ TikTok 的 log in 链接。
  /// 返回 true 表示点到了至少一个候选元素。
  static let loginTriggerScript: String = """
  (function () {
    var direct = document.querySelector(
      '[data-e2e=login-button], [data-e2e=nav-login], a[href*="/login"]'
    );
    if (direct) {
      var dr = direct.getBoundingClientRect();
      if (dr.width > 0 && dr.height > 0) { direct.click(); return true; }
    }
    var texts = ['登录', '立即登录', 'Log in', 'Log in to TikTok', '登录/注册'];
    var nodes = document.querySelectorAll(
      'button, a, div[role=button], [data-e2e*=login], [class*=login]'
    );
    var hit = 0;
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      var t = (el.innerText || el.textContent || '').trim();
      if (t.length === 0 || t.length > 12) { continue; }
      for (var j = 0; j < texts.length; j++) {
        if (t === texts[j] || t.indexOf(texts[j]) === 0) {
          var r = el.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) { continue; }
          el.click();
          hit = hit + 1;
          break;
        }
      }
      if (hit > 0) { break; }
    }
    if (hit === 0) {
      // 兜底：站点常把登录入口挂在 avatar / 个人中心上。
      var avatar = document.querySelector(
        '[data-e2e*=avatar], [class*=avatar], [class*=Avatar]'
      );
      if (avatar) { avatar.click(); hit = hit + 1; }
    }
    return hit > 0;
  })();
  """

  /// 开一个真正的弹窗，别把站点自己的页面冲掉。
  private func presentPopup(_ url: URL) {
    let scheme = (url.scheme ?? "").lowercased()
    guard scheme == "http" || scheme == "https" else { return }
    let signature = url.absoluteString
    if signature == lastPopupURL, Date().timeIntervalSince(lastPopupAt) < 3 {
      return
    }
    lastPopupURL = signature
    lastPopupAt = Date()

    // 弹窗已经开着的时候以前是直接 return：抖音登录先弹扫码再转手机号，
    // 第二次 window.open 就被静默吞掉，用户感觉「点了完全没反应」。
    // 现在改成让已有弹窗自己跳过去，而不是丢弃这次导航。
    if let existing = popup {
      existing.load(url)
      return
    }

    let controller = ShortVideoPopupController(url: url, userAgent: userAgent) {
      [weak self] in
      guard let self else { return }
      self.popup = nil
      self.setStatus("登录窗口已关闭，刷新本页…")
      self.webView.reload()
    }
    popup = controller
    let navigation = UINavigationController(rootViewController: controller)
    navigation.modalPresentationStyle = .fullScreen
    present(navigation, animated: true)
  }

  @objc private func openInSafari() {
    guard let url = webView.url ?? URL(string: homeURL) else { return }
    UIApplication.shared.open(url)
  }

  @objc private func retry() {
    hintButton.isHidden = true
    didFinishLoading = false
    load(webView.url?.absoluteString ?? homeURL)
  }

  @objc private func toggleCollecting() {
    if collecting {
      stopCollecting(message: "已停止：接口 \(received) 段，页面兜底 \(domIdsSent.count) 条")
    } else {
      startCollecting()
    }
  }

  /// 进页面先看会话 cookie：没有就明确告诉用户「未登录，点右上角登录」。
  ///
  /// 已登录时自动开始抓取（2026-12-27 用户实测：以前停在这里要用户手点
  /// 「开始抓取」，用户不知道要点，一直收不到数据）。用户仍然可以点右上角
  /// 手动开始/停止。
  private func reportLoginState() {
    loginStateProbeGeneration += 1
    let generation = loginStateProbeGeneration
    ShortVideoCookies.hasSession(for: cookieDomainNeedle) { [weak self] loggedIn in
      guard let self, generation == self.loginStateProbeGeneration,
            !self.collecting else { return }
      if loggedIn {
        if self.userStopped {
          self.setStatus("已登录（已停止抓取，点右上角「开始抓取」可重新开始）")
          return
        }
        self.setStatus("已登录，自动开始抓取…")
        self.startCollecting()
        return
      }
      let current = (self.webView.url?.absoluteString ?? "").lowercased()
      if current.contains("login") || current.contains("sso") {
        self.setStatus("请在登录页完成登录，成功后自动刷新")
        return
      }
      self.setStatus("未登录，点右上角登录")
    }
  }

  private func load(_ urlString: String) {
    loadViewIfNeeded()
    guard let webView = webView, let url = URL(string: urlString) else { return }
    webView.customUserAgent = userAgent
    var request = URLRequest(url: url)
    request.timeoutInterval = 30
    webView.load(request)
    didFinishLoading = false
    spinner.startAnimating()
    setStatus("正在打开 \(urlString)…")
    scheduleBlankCheck()
  }

  /// 10 秒还没渲染出内容就提示一下——比一片白什么都不说要好排查。
  private func scheduleBlankCheck() {
    hintButton.isHidden = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
      guard let self, !self.didFinishLoading else { return }
      self.hintButton.isHidden = false
      self.spinner.stopAnimating()
    }
  }

  private var favoritesLoadRequested = false
  private var autoStartAfterLogin = false
  /// 自动开抓最多自动 load 收藏页几次（防「加载→没落到收藏页→再加载」死循环）。
  private var favoritesLoadCount = 0
  /// 用户/自动请求过开始抓取，等登录/页面就绪后继续。
  private var autoStartRequested = false
  /// 用户手动停止/自动收尾后置位：之后的页面加载不再自动开抓。
  private var userStopped = false
  private static let maxFavoritesLoads = 3

  func startCollecting() {
    guard !collecting else { return }
    // 防止 view 还没加载就访问 webView（237 闪退根因）。
    loadViewIfNeeded()
    guard webView != nil else { return }
    userStopped = false
    if isOnFavoritesPage {
      pendingStart = false
      beginCollecting()
      return
    }
    autoStartRequested = true
    if favoritesLoadRequested { return }
    if favoritesLoadCount >= ShortVideoWebViewController.maxFavoritesLoads {
      autoStartRequested = false
      setStatus("没能打开收藏页（已自动重试 \(favoritesLoadCount) 次），请点右上角刷新")
      return
    }
    ShortVideoCookies.hasSession(for: cookieDomainNeedle) { [weak self] loggedIn in
      guard let self, self.autoStartRequested, !self.collecting,
            !self.favoritesLoadRequested else { return }
      if !loggedIn {
        // 未登录时不硬跳收藏页（会被弹回登录页）：等登录成功后自动开始。
        self.autoStartAfterLogin = true
        self.setStatus("未登录：请先登录，登录成功后自动开始抓取")
        return
      }
      self.favoritesLoadRequested = true
      self.pendingStart = true
      self.favoritesLoadCount += 1
      self.setStatus("正在打开收藏页，加载完自动开始抓取…")
      self.load(self.favoritesURL)
    }
  }

  /// 每 5 秒上报一次「收藏 tab 到底点没点中、页面地址是什么」。
  ///
  /// 2026-12-18 的 6S 诊断里只有 `ingest-rejected-source`（全是 /api/notice/multi），
  /// 没有一条收藏接口响应——但那是 229 的包，看不出 230 的 driver 有没有生效。
  /// 这个探针把 href / 候选元素数 / 是否已命中收藏请求 直接落进诊断，
  /// 以后一份包就能判定「没点中 tab」还是「点了但没数据」。
  private var favProbeTimer: Timer?
  private var favProbeTicks = 0
  /// 页面兜底（2026-12-27）：接口报错时从 DOM 收集视频 id。
  private var domIdsSent = Set<String>()
  private var collectionQueue = [String]()
  private var collectionIndex = 0
  private var collectionMode = false
  private var collectionDone = false
  private var pageErrorNotified = false

  private func scheduleFavProbe() {
    favProbeTimer?.invalidate()
    favProbeTicks = 0
    favProbeTimer = Timer.scheduledTimer(
      withTimeInterval: 5,
      repeats: true
    ) { [weak self] timer in
      guard let self = self else {
        timer.invalidate()
        return
      }
      self.favProbeTicks += 1
      if self.favProbeTicks > 60 || self.webView == nil {
        timer.invalidate()
        return
      }
      let js = """
      (function () {
        var sels = '[data-e2e*="favor" i],a[href*="favorite"],'
          + 'a[href*="showTab=favor"],[role="tab"],[aria-label*="favor" i]';
        var cand = 0;
        try { cand = document.querySelectorAll(sels).length; } catch (e) {}
        var text = '';
        try { text = (document.body.innerText || '').slice(0, 400); } catch (e) {}
        return JSON.stringify({
          href: String(location.href || ''),
          cand: cand,
          hit: !!window.__kumoneFavHit,
          clicked: !!window.__kumoneClickedTab,
          seen: window.__kumoneSeenCount || 0,
          err: !!window.__kumoneFavError,
          coll: (window.__kumoneCollections || []).length,
          dom: window.__kumoneDomCount || 0,
          text: text
        });
      })()
      """
      self.webView?.evaluateJavaScript(js) { [weak self] value, _ in
        guard let self = self, let raw = value as? String else { return }
        guard let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(
                with: data,
                options: [.fragmentsAllowed]
              ) as? [String: Any] else { return }
        self.emit("favState", dict)
        // 只在「收藏页/合集页」才走 DOM 兜底：主页的视频 tab 也是 /video/ 链接，
        // 不能把用户自己的作品当收藏收进来。
        let href = (dict["href"] as? String) ?? ""
        let clicked = (dict["clicked"] as? Bool) ?? false
        let onProfile = href.contains("tiktok.com/@") || href.contains("/collection/")
          || href.contains("user/self") || href.contains("showTab=favor")
        let hit = (dict["hit"] as? Bool) ?? false
        let err = (dict["err"] as? Bool) ?? false
        if err && !self.pageErrorNotified && self.collecting {
          self.pageErrorNotified = true
          self.setStatus("TikTok 收藏页报错，改走页面兜底/合集抓取…")
        }
        // 页面报错时 driver 可能点不到收藏 tab，所以 err 也允许走 DOM 兜底
        // （报错页不会有视频 tab 的卡片，不会误收自己的作品）。
        if onProfile && (clicked || self.collectionMode || err) && (!hit || err) {
          self.collectDomIds()
        }
        // 合集：收藏接口没命中（作品为空/报错）时逐个进入合集；不依赖
        // 「收藏 tab 点到」——driver 自己会点合集子 tab 收集链接。
        if onProfile && !hit && !self.collectionMode && !self.collectionDone {
          self.collectCollections()
        }
      }
    }
  }

  /// 从 DOM 收集视频卡片 id（`/video/<id>`），只上报新增的。
  private func collectDomIds() {
    webView?.evaluateJavaScript(ShortVideoWebViewController.domIdsScript) {
      [weak self] value, _ in
      guard let self, let raw = value as? String,
            let data = raw.data(using: .utf8),
            let arr = try? JSONSerialization.jsonObject(with: data) as? [String]
      else { return }
      var fresh: [String] = []
      for entry in arr {
        let id = entry.split(separator: "|").first.map { String($0) } ?? entry
        if id.isEmpty || self.domIdsSent.contains(id) { continue }
        self.domIdsSent.insert(id)
        fresh.append(entry)
      }
      guard !fresh.isEmpty else { return }
      self.emit("domIds", ["ids": fresh])
      if self.collecting {
        self.statusLabel.text = "收到 \(self.received) 段数据，页面兜底 \(self.domIdsSent.count) 条…"
      }
    }
  }

  /// 合集：把页面里的合集链接收集起来，逐个进入抓取。
  private func collectCollections() {
    webView?.evaluateJavaScript(
      "JSON.stringify(window.__kumoneCollections || [])"
    ) { [weak self] value, _ in
      guard let self, let raw = value as? String,
            let data = raw.data(using: .utf8),
            let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
            !arr.isEmpty
      else { return }
      self.collectionQueue = Array(arr.prefix(12))
      self.collectionIndex = 0
      self.collectionMode = true
      self.enterNextCollection()
    }
  }

  private func enterNextCollection() {
    guard collectionMode, collectionIndex < collectionQueue.count else {
      collectionMode = false
      collectionDone = true
      if collecting {
        setStatus("合集抓取结束：接口 \(received) 段，页面兜底 \(domIdsSent.count) 条")
      }
      return
    }
    let url = collectionQueue[collectionIndex]
    collectionIndex += 1
    setStatus("正在进入合集 \(collectionIndex)/\(collectionQueue.count)…")
    if let u = URL(string: url) {
      webView.load(URLRequest(url: u))
    }
  }

  /// 与 Dart 侧 `domIdsJs()` 同构：从页面链接里抠视频 id 与作者。
  static let domIdsScript = #"""
  (function () {
    try {
      var out = [];
      var seen = {};
      var links = document.querySelectorAll('a[href*="/video/"]');
      for (var i = 0; i < links.length; i++) {
        var href = links[i].href || '';
        var m = href.match(/\/video\/(\d{8,})/);
        if (!m) continue;
        var id = m[1];
        if (seen[id]) continue;
        seen[id] = 1;
        var a = href.match(/tiktok\.com\/@([^\/]+)\/video\//);
        var author = '';
        try { author = a ? decodeURIComponent(a[1]) : ''; } catch (e) { author = a ? a[1] : ''; }
        out.push(id + '|' + author);
      }
      window.__kumoneDomCount = out.length;
      return JSON.stringify(out);
    } catch (e) { return '[]'; }
  })();
  """#

  private var isOnFavoritesPage: Bool {
    guard let webView = webView,
          let current = webView.url?.absoluteString else { return false }
    if favoritesURL.contains("/user/self") {
      return current.contains("/user/self") || current.contains("showTab=favorite")
    }
    if favoritesURL.contains("tiktok.com/@") {
      return current.contains("tiktok.com/@")
    }
    return current.contains(favoritesURL)
  }

  private func beginCollecting() {
    collecting = true
    startButton.title = "停止抓取"
    idleRounds = 0
    lastCount = received
    startedAt = Date()
    received = 0
    domIdsSent.removeAll()
    collectionQueue = []
    collectionIndex = 0
    collectionMode = false
    collectionDone = false
    pageErrorNotified = false
    favoritesLoadRequested = false
    autoStartAfterLogin = false
    autoStartRequested = false
    favoritesLoadCount = 0
    setStatus("正在抓取…正在重新加载页面，让收藏接口重新请求一次")
    // 接口请求必须发生在监听装好之后。以前在加载完的页面上补装监听，
    // 页面早把收藏拉过了，于是永远收到 0 段——TikTok 收藏页是整页渲染，
    // 切 tab 也不会再发请求，一条都抓不到。现在：置标记 → reload →
    // documentStart 按标记自动装监听 → 页面自己重新请求。
    let js = "try{localStorage.setItem('__kumoneArm','1');}catch(e){}"
    webView.evaluateJavaScript(js) { [weak self] _, _ in
      guard let self else { return }
      self.hookInstalled = true
      self.reloadingForCollect = true
      self.webView.reload()
    }
  }

  /// 只在抓取时才注入：登录 / 搜索阶段页面是干净的，不会被影响。
  private func installHook(_ completion: @escaping () -> Void) {
    guard !hookInstalled else { completion(); return }
    webView.evaluateJavaScript(hookScript) { [weak self] _, _ in
      self?.hookInstalled = true
      completion()
    }
  }

  func stopCollecting(message: String? = nil) {
    guard collecting else { return }
    collecting = false
    userStopped = true
    startButton.title = "开始抓取"
    stopTimer()
    favProbeTimer?.invalidate()
    favProbeTimer = nil
    collectionMode = false
    collectionQueue = []
    collectionIndex = 0
    webView.evaluateJavaScript(
      "try{clearInterval(window.__kumoneDriver);window.__kumoneDriver=null;"
      + "localStorage.setItem('__kumoneArm','0');}catch(e){}"
    )
    setStatus(message ?? "已停止：接口 \(received) 段，页面兜底 \(domIdsSent.count) 条")
  }

  private func startTimer() {
    stopTimer()
    timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
      self?.tick()
    }
  }

  private func stopTimer() {
    timer?.invalidate()
    timer = nil
  }

  private func tick() {
    guard collecting else { return }
    webView.evaluateJavaScript("window.scrollTo(0, document.body.scrollHeight);")
    if Date().timeIntervalSince(startedAt) > 180 {
      stopCollecting(message: "抓取超时：接口 \(received) 段，页面兜底 \(domIdsSent.count) 条")
      return
    }
    if received == lastCount {
      idleRounds += 1
    } else {
      idleRounds = 0
      lastCount = received
    }
    if collectionMode {
      // 合集模式：一个合集滚到没新内容就进下一个。
      if idleRounds >= 6 {
        idleRounds = 0
        lastCount = received
        enterNextCollection()
      }
      return
    }
    if idleRounds >= 10 {
      stopCollecting(message: "抓取完成：接口 \(received) 段，页面兜底 \(domIdsSent.count) 条")
    }
  }

  private func setStatus(_ text: String) {
    statusLabel.text = text
    emit("status", text)
  }
}

extension ShortVideoWebViewController: WKScriptMessageHandler {
  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    guard message.name == "shortvideo",
          let payload = message.body as? [String: Any] else { return }

    if let popup = payload["popup"] as? String,
       let url = URL(string: popup) {
      presentPopup(url)
      return
    }

    if let ids = payload["domIds"] as? [String] {
      let fresh = ids.filter { !$0.isEmpty }
      if !fresh.isEmpty {
        emit("domIds", ["ids": fresh])
      }
      return
    }

    guard let body = payload["body"] as? String else { return }
    received += 1
    // 必须把请求 URL 一起回传：Dart 侧靠它判「这条响应是不是收藏夹接口」，
    // 只给 body 的话无法区分收藏列表和推荐流（2026-12-18 之前就是这样，
    // 结果把推荐流当收藏入库）。
    emit("payload", ["body": body, "url": payload["url"] as? String ?? ""])
    if collecting {
      statusLabel.text = "收到 \(received) 段数据…"
    }
  }
}

extension ShortVideoWebViewController: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    didStartProvisionalNavigation navigation: WKNavigation!
  ) {
    hookInstalled = false
    spinner.startAnimating()
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    didFinishLoading = true
    spinner.stopAnimating()
    hintButton.isHidden = true
    if !collecting {
      setStatus("页面已响应：\(webView.url?.absoluteString.prefix(60) ?? "")")
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    didFinishLoading = true
    spinner.stopAnimating()
    hintButton.isHidden = true
    if pendingStart {
      pendingStart = false
      favoritesLoadRequested = false
      if isOnFavoritesPage {
        beginCollecting()
      } else {
        // 没落到收藏页（被重定向到登录/首页）：等登录成功后再自动开始。
        autoStartAfterLogin = true
        reportLoginState()
      }
      return
    }
    if reloadingForCollect {
      reloadingForCollect = false
      webView.evaluateJavaScript(driverScript)
      startTimer()
      scheduleFavProbe()
      return
    }
    if collectionMode {
      // 进到合集页：不注 driver（它只认收藏 tab，会把页面点回去）；
      // 滚动由 tick 负责，DOM 兜底由探针负责。
      scheduleFavProbe()
      return
    }
    if !collecting {
      let current = (webView.url?.absoluteString ?? "").lowercased()
      let onLoginPage = current.contains("login") || current.contains("sso")
      if loginFallbackLoaded && !loginFallbackClicked && !loginSucceeded &&
          !onLoginPage {
        // 兜底地址刚加载完：首页本身不会自动弹浮层，再点一次官方登录入口。
        loginFallbackClicked = true
        setStatus("正在打开登录界面…")
        let generation = loginAttemptGeneration
        webView.evaluateJavaScript(ShortVideoWebViewController.loginTriggerScript) {
          [weak self] _, _ in
          guard let self, generation == self.loginAttemptGeneration,
                !self.loginSucceeded else { return }
          self.scheduleLoginConfirm(generation: generation)
        }
      } else {
        setStatus("页面已加载，正在确认登录状态…")
        reportLoginState()
      }
    }
  }

  func webView(
    _ webView: WKWebView,
    didFail navigation: WKNavigation!,
    withError error: Error
  ) {
    report(error)
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    report(error)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    spinner.stopAnimating()
    hintButton.isHidden = false
    setStatus("网页进程被系统回收，点「重试」或右上角刷新")
  }

  private func report(_ error: Error) {
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
    spinner.stopAnimating()
    hintButton.isHidden = false
    setStatus("网页加载失败：\(error.localizedDescription)（\(ns.code)）")
  }
}

extension ShortVideoWebViewController: WKUIDelegate {
  /// `window.open` / `target=_blank` 单独弹一层窗口。
  ///
  /// 以前是「塞回本页加载」，结果把站点自己的 SPA 冲掉——表现就是
  /// 「二维码刚要出来又闪回首页」，登录永远做不成。现在开一个真正的弹窗，
  /// cookie 落在同一个域上，关掉弹窗本页刷新一下就是登录态。
  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url {
      presentPopup(url)
    }
    return nil
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping (Bool) -> Void
  ) {
    completionHandler(true)
  }
}

/// `window.open` 弹出来的登录窗。
///
/// 抖音 / TikTok 的二维码登录都走新窗口。塞回本页加载会把站点 SPA 冲掉，
/// 所以这里单独开一层；cookie 落在同一个域上，关掉后本页刷新即为登录态。
final class ShortVideoPopupCloseBridge: NSObject, WKScriptMessageHandler {
  var onClose: (() -> Void)?

  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    guard message.name == "kumoneClose" else { return }
    DispatchQueue.main.async { [weak self] in
      self?.onClose?()
    }
  }
}

final class ShortVideoPopupController: UIViewController, WKNavigationDelegate {
  private let request: URL
  private let userAgent: String
  private let onClose: () -> Void
  private let closeBridge = ShortVideoPopupCloseBridge()
  private var didNotify = false

  private lazy var webView: WKWebView = {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    configuration.defaultWebpagePreferences.preferredContentMode = .desktop
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
    configuration.userContentController.add(closeBridge, name: "kumoneClose")
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: Self.closeBridgeScript,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
      )
    )
    let view = WKWebView(frame: .zero, configuration: configuration)
    view.customUserAgent = userAgent
    view.navigationDelegate = self
    view.allowsBackForwardNavigationGestures = true
    view.translatesAutoresizingMaskIntoConstraints = false
    return view
  }()

  private static let closeBridgeScript = """
  (function () {
    if (window.__kumoneCloseBridge) { return; }
    window.__kumoneCloseBridge = true;
    var realClose = window.close;
    window.close = function () {
      try { window.webkit.messageHandlers.kumoneClose.postMessage({ close: true }); } catch (e) {}
      try { return realClose.apply(window, arguments); } catch (e) {}
    };
  })();
  """

  init(url: URL, userAgent: String, onClose: @escaping () -> Void) {
    self.request = url
    self.userAgent = userAgent
    self.onClose = onClose
    super.init(nibName: nil, bundle: nil)
  }

  /// 已经开着的弹窗改去加载新地址（主页面又发起了一次 window.open）。
  func load(_ url: URL) {
    guard isViewLoaded else { return }
    webView.customUserAgent = userAgent
    webView.load(URLRequest(url: url))
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    title = request.host ?? "登录"
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      title: "关闭",
      style: .done,
      target: self,
      action: #selector(closeSelf)
    )
    navigationItem.rightBarButtonItems = [
      UIBarButtonItem(
        image: UIImage(systemName: "arrow.clockwise"),
        style: .plain,
        target: self,
        action: #selector(reloadSelf)
      ),
      UIBarButtonItem(
        image: UIImage(systemName: "chevron.backward"),
        style: .plain,
        target: self,
        action: #selector(backSelf)
      ),
    ]

    view.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    closeBridge.onClose = { [weak self] in
      self?.closeSelf()
    }
    webView.load(URLRequest(url: request, timeoutInterval: 30))
  }

  @objc private func closeSelf() {
    dismiss(animated: true)
  }

  @objc private func reloadSelf() {
    if webView.url == nil {
      webView.load(URLRequest(url: request, timeoutInterval: 30))
    } else {
      webView.reload()
    }
  }

  @objc private func backSelf() {
    if webView.canGoBack {
      webView.goBack()
    } else {
      reloadSelf()
    }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    guard !didNotify else { return }
    didNotify = true
    onClose()
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    let scheme = (navigationAction.request.url?.scheme ?? "").lowercased()
    let inApp = scheme.isEmpty
      || scheme == "http"
      || scheme == "https"
      || scheme == "about"
      || scheme == "file"
      || scheme == "data"
      || scheme == "blob"
    if inApp {
      decisionHandler(.allow)
      return
    }
    if let url = navigationAction.request.url,
       UIApplication.shared.canOpenURL(url) {
      UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
    decisionHandler(.cancel)
  }
}

/// 请求头。TikTok 的 CDN 就是按这个会话认人的。
enum ShortVideoCookies {
  /// 抖音 / TikTok 登录后都会写这几个 httpOnly 会话 cookie。
  static let sessionNames: Set<String> = [
    "sessionid",
    "sessionid_ss",
    "sid_tt",
  ]

  /// 判断某个站点是否已有登录态。cookie 域里没会话 cookie 就按未登录处理。
  static func hasSession(for needle: String, completion: @escaping (Bool) -> Void) {
    WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
      let found = cookies.contains { cookie in
        if !needle.isEmpty, !cookie.domain.contains(needle) { return false }
        guard sessionNames.contains(cookie.name) else { return false }
        return !cookie.value.isEmpty
      }
      DispatchQueue.main.async { completion(found) }
    }
  }

  static func header(for needle: String, completion: @escaping (String) -> Void) {
    WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
      let picked = cookies.filter { needle.isEmpty || $0.domain.contains(needle) }
      let header = picked.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
      completion(header)
    }
  }
}

/// 离屏加载一次站点首页，让 WKWebView 的 cookie 罐续期。
///
/// 只读 cookie 不会触发站点重新下发会话；解析失败时用它把登录态刷新一次，
/// 再回视频页重试。自持有到回调完成，避免离屏 webView 提前释放。
final class ShortVideoSessionRefresher: NSObject, WKNavigationDelegate {
  private let domain: String
  private let url: URL
  private let userAgent: String
  private let completion: (Bool) -> Void
  private var webView: WKWebView?
  private var timer: Timer?
  private var finished = false
  private var keepAlive: ShortVideoSessionRefresher?

  init(
    domain: String,
    url: URL,
    userAgent: String,
    completion: @escaping (Bool) -> Void
  ) {
    self.domain = domain
    self.url = url
    self.userAgent = userAgent
    self.completion = completion
    super.init()
  }

  func start() {
    keepAlive = self
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    let web = WKWebView(frame: .zero, configuration: config)
    if !userAgent.isEmpty {
      web.customUserAgent = userAgent
    }
    web.navigationDelegate = self
    webView = web
    var request = URLRequest(url: url)
    request.timeoutInterval = 8
    if !userAgent.isEmpty {
      request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    }
    web.load(request)
    let ticker = Timer(timeInterval: 8, repeats: false) { [weak self] _ in
      self?.finish()
    }
    RunLoop.main.add(ticker, forMode: .common)
    timer = ticker
  }

  private func finish(after delay: TimeInterval = 0) {
    guard !finished else { return }
    finished = true
    timer?.invalidate()
    timer = nil
    webView?.stopLoading()
    webView?.navigationDelegate = nil
    webView = nil
    let done = { [weak self] in
      guard let self else { return }
      ShortVideoCookies.hasSession(for: self.domain) { loggedIn in
        self.completion(loggedIn)
        self.keepAlive = nil
      }
    }
    if delay > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: done)
    } else {
      done()
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    // 给站点一点时间把 Set-Cookie 写进 WKHTTPCookieStore。
    finish(after: 0.6)
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    finish()
  }

  func webView(
    _ webView: WKWebView,
    didFail navigation: WKNavigation!,
    withError error: Error
  ) {
    finish()
  }
}

/// 用 URLSession 把一条视频整段下下来。
///
/// 不用 Dart 的 HttpClient：它的 cookie 罐是独立的，TikTok 的 CDN 会按网页
/// 会话校验，一个 cookie 都不带就是 403 / 0 字节。这里关掉 URLSession 自己的
/// cookie 存储（否则会被空罐覆盖），改成显式写 `Cookie` 头。
final class ShortVideoNativeDownloader: NSObject, URLSessionDownloadDelegate {
  private let urls: [String]
  private let destPath: String
  private let userAgent: String
  private let referer: String
  private let cookieDomain: String
  private let progressHandler: (Double) -> Void
  private let completion: (String?, String?) -> Void

  private var session: URLSession!
  private var cookie = ""
  private var index = 0
  private var lastError = "没有可用的地址"
  private var moved = false
  private var finished = false

  init(
    urls: [String],
    destPath: String,
    userAgent: String,
    referer: String,
    cookieDomain: String,
    progress: @escaping (Double) -> Void,
    completion: @escaping (String?, String?) -> Void
  ) {
    self.urls = urls
    self.destPath = destPath
    self.userAgent = userAgent
    self.referer = referer
    self.cookieDomain = cookieDomain
    self.progressHandler = progress
    self.completion = completion
    super.init()
    let config = URLSessionConfiguration.default
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.httpCookieAcceptPolicy = .never
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 120
    session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
  }

  func start() {
    ShortVideoCookies.header(for: cookieDomain) { [weak self] value in
      guard let self = self else { return }
      self.cookie = value
      self.attemptNext()
    }
  }

  private func attemptNext() {
    if finished { return }
    guard index < urls.count else {
      finish(nil, lastError)
      return
    }
    let raw = urls[index]
    index += 1
    guard let url = URL(string: raw), url.scheme != nil else {
      lastError = "地址无效"
      attemptNext()
      return
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    if !userAgent.isEmpty {
      request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    }
    if !referer.isEmpty {
      request.setValue(referer, forHTTPHeaderField: "Referer")
    }
    request.setValue("*/*", forHTTPHeaderField: "Accept")
    request.setValue("en-US,en;q=0.9,zh-CN;q=0.8", forHTTPHeaderField: "Accept-Language")
    request.setValue("bytes=0-", forHTTPHeaderField: "Range")
    if !cookie.isEmpty {
      request.setValue(cookie, forHTTPHeaderField: "Cookie")
    }
    moved = false
    lastError = ""
    session.downloadTask(with: request).resume()
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    guard totalBytesExpectedToWrite > 0 else { return }
    let value = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
    progressHandler(min(0.999, max(0, value)))
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    guard let http = downloadTask.response as? HTTPURLResponse else {
      lastError = "没有响应"
      return
    }
    let status = http.statusCode
    let mime = (http.mimeType ?? "").lowercased()
    guard status == 200 || status == 206 else {
      lastError = "HTTP \(status)"
      return
    }
    if mime.contains("html") || mime.contains("json") || mime.contains("text/") {
      lastError = "返回的是网页不是视频（\(mime)）"
      return
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: location.path)
    let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
    guard size > 16 * 1024 else {
      lastError = "只有 \(size) 字节"
      return
    }
    do {
      let dir = (destPath as NSString).deletingLastPathComponent
      if !dir.isEmpty {
        try? FileManager.default.createDirectory(
          atPath: dir,
          withIntermediateDirectories: true
        )
      }
      try? FileManager.default.removeItem(atPath: destPath)
      try FileManager.default.moveItem(at: location, to: URL(fileURLWithPath: destPath))
      moved = true
      progressHandler(1)
    } catch {
      lastError = "写入失败：\(error.localizedDescription)"
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    if moved {
      finish(destPath, nil)
      return
    }
    let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
    if let error = error {
      lastError = status > 0
        ? "HTTP \(status) / \(error.localizedDescription)"
        : error.localizedDescription
    } else if lastError.isEmpty {
      lastError = status > 0 ? "HTTP \(status)" : "未知错误"
    }
    attemptNext()
  }

  private func finish(_ path: String?, _ error: String?) {
    if finished { return }
    finished = true
    session.invalidateAndCancel()
    session = nil
    completion(path, error)
  }
}

// MARK: - 短视频：过期直链重解析

/// 用离屏 WKWebView 打开视频页，让页面自己把 aweme detail 请求发出来，
/// 再从响应体里取 `play_addr.url_list`。
///
/// 抖音原来的三条路现在都不能用了：`iteminfo` 接口返回空、
/// `iesdouyin/share/video/<id>` 的 `_ROUTER_DATA` 里 `video_layout` 是 null、
/// `www.douyin.com/video/<id>` 的服务端 HTML 也不含 `play_addr`（播放地址是
/// 前端 JS 异步取的）。所以只能让页面真的跑起来：`atDocumentStart` 包住
/// fetch / XMLHttpRequest，凡是响应体里带 `play_addr` 就回传；同时每 900ms
/// 读一次 `video.src` 和 `__UNIVERSAL_DATA_FOR_REHYDRATION__` / `__pace_f`
/// 做双保险。
///
/// TikTok 的 embed 页仍是服务端直出的，继续走原来的轻量 HTTP 预取。
struct ShortVideoPlayMeta {
  var title = ""
  var author = ""
  var cover = ""
  var durationMs = 0

  /// 地址是否按条目 id 校验过（取自「属于本条 id」的对象窗口）。
  /// 只有它为 true 的地址才允许被 Dart 写回收藏，避免把整页猜来的错地址
  /// 持久化成「永远错」。
  var idVerified = false

  /// 后拿到的非空字段覆盖先拿到的：详情接口通常比首屏 HTML 更完整。
  mutating func merge(_ other: ShortVideoPlayMeta) {
    if other.idVerified { idVerified = true }
    if !other.title.isEmpty { title = other.title }
    if !other.author.isEmpty { author = other.author }
    if !other.cover.isEmpty { cover = other.cover }
    if other.durationMs > 0 { durationMs = other.durationMs }
  }

  func payload(url: String, reason: String) -> [String: Any] {
    [
      "url": url,
      "title": title,
      "author": author,
      "cover": cover,
      "durationMs": durationMs,
      "idVerified": idVerified,
      "reason": reason,
      // 直链自己的有效期：Dart 侧靠它判断「还新鲜」而不是用记录写入时间猜。
      // 取不到就是 0（未知），调用方会当成不新鲜多解析一次，绝不会误用过期地址。
      "expiresAt": ShortVideoPlayMeta.expiresAt(of: url),
    ]
  }

  /// 从 CDN 直链里取过期时间（毫秒时间戳）。取不到返回 0。
  ///
  /// 抖音/TikTok 把有效期写在查询串：`expire` / `x-expires` / `Expires`，
  /// 单位有秒也有毫秒，按位数判断（10 位秒、13 位毫秒）。
  static func expiresAt(of url: String) -> Int {
    guard !url.isEmpty,
          let components = URLComponents(string: url),
          let items = components.queryItems else { return 0 }
    let keys: Set<String> = ["expire", "x-expires", "Expires", "expires", "x-expire"]
    for item in items {
      guard let name = item.name as String?,
            keys.contains(name),
            let raw = item.value,
            let value = Int64(raw),
            value > 0 else { continue }
      // 13 位以上按毫秒；10 位按秒。
      return value > 100_000_000_000 ? Int(value) : Int(value * 1000)
    }
    return 0
  }

  static func emptyPayload(reason: String) -> [String: Any] {
    ShortVideoPlayMeta().payload(url: "", reason: reason)
  }
}

final class ShortVideoPlayResolver: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  private static let handlerName = "shortvideo_resolve"
  private static let mobileUA =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) "
    + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
    + "Version/15.0 Mobile/15E148 Safari/604.1"

  private let videoId: String
  private let platform: String
  private let userAgent: String
  /// url 为空时 reason 会区分 network / login / blocked / empty / notfound，
  /// Dart 侧据此给不同提示。
  private let completion: (String?, String, ShortVideoPlayMeta) -> Void
  private var meta = ShortVideoPlayMeta()
  private var webView: WKWebView?
  private var prefetchSession: URLSession?
  private var timer: Timer?
  private var ticks = 0
  private var candidate = 0
  private var finished = false
  private var networkError = false
  private var pageLoaded = false
  private var loginDetected = false
  private var blockedDetected = false
  /// TikTok 页解析失败后的重试次数（最多 2 次）。
  private var retries = 0
  /// `play_addr.uri` 拼出来的官方播放接口（302 到 mp4），直链找不到时兜底。
  private var uriFallback: String?
  private var uriFoundAt = 0
  /// 当前预取到第几个候选页（0=embed/v2，1=@i/video）。
  private var prefetchIndex = 0
  /// 当前候选页是否已经用过「原地重试」额度，避免死循环重试。
  private var prefetchRetried = false
  /// 当前候选页开始加载的时刻，用于诊断 elapsedMs。
  private var pageStartedAt = Date()
  /// 出口 A/B 探针的逐行结果，按探针名索引；只在候选页全失败时填。
  private var egressLines: [String: String] = [:]

  init(
    videoId: String,
    platform: String,
    userAgent: String,
    completion: @escaping (String?, String, ShortVideoPlayMeta) -> Void
  ) {
    self.videoId = videoId
    self.platform = platform
    self.userAgent = userAgent
    self.completion = completion
    super.init()
  }

  func start() {
    // TikTok 先用一次轻量 HTTP 预取 @i/video 页（移动 UA，约 150KB），
    // 2G 内存的 6s 上能省掉一整个 WKWebView。失败再退回 WebView。
    if platform == "tiktok" {
      prefetch()
      return
    }
    startWebView()
  }

  private func pages() -> [String] {
    if platform == "douyin" {
      return [
        "https://www.douyin.com/video/\(videoId)",
        "https://www.iesdouyin.com/share/video/\(videoId)/",
        "https://m.douyin.com/share/video/\(videoId)",
      ]
    }
    return [
      "https://www.tiktok.com/@i/video/\(videoId)",
      "https://m.tiktok.com/v/\(videoId).html",
      "https://www.tiktok.com/embed/v2/\(videoId)",
    ]
  }

  private func effectiveUserAgent() -> String {
    if platform == "douyin" {
      if userAgent.contains("Mobile") || userAgent.contains("Android") {
        return userAgent
      }
      return ShortVideoPlayResolver.mobileUA
    }
    if userAgent.isEmpty {
      return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
        + "Version/17.4 Safari/605.1.15"
    }
    return userAgent
  }

  /// TikTok 预取候选页，按命中概率排序。
  ///
  /// `embed/v2/<id>` 是播放器内嵌页，即使没有规范用户名也会把 playAddr 写进
  /// 页面 JSON；`@i/video/<id>` 是非规范路径，TikTok 常回一个 200 的壳页
  /// （208 诊断里 `bytes=163003 pick=none` 就是这种），所以它排第二。
  private func prefetchPages() -> [String] {
    return [
      "https://www.tiktok.com/embed/v2/\(videoId)",
      "https://www.tiktok.com/@i/video/\(videoId)",
    ]
  }

  private func prefetch() {
    let list = prefetchPages()
    guard let url = URL(string: list[0]) else {
      startWebView()
      return
    }
    let ua = ShortVideoPlayResolver.mobileUA
    // 必须带网页会话 cookie：已登录用户如果拿空罐去预取，TikTok 会落到
    // 登录墙 / 风控页，解析失败后又被误判成「需要登录」。
    ShortVideoCookies.header(for: "tiktok.com") { [self] cookie in
      DispatchQueue.main.async {
        guard !self.finished else { return }
        self.prefetchIndex = 0
        self.prefetchRetried = false
        self.prefetch(url: url, ua: ua, cookie: cookie)
      }
    }
  }

  private func prefetch(url: URL, ua: String, cookie: String) {
    // 只服务 TikTok（start() 里抖音直接走 WKWebView）：移动 Safari UA 只需
    // 下载约 150KB（桌面 UA 约 410KB），playAddr / desc / nickname / cover /
    // duration 一样齐全。
    //
    // 208 证据：同一台 iPad 上 `www.tiktok.com` 取页时通时不通，失败的两次
    // `elapsedMs` 正好 8001（旧上限 8s），成功两次 2513/4533。所以超时抬到
    // 12s，并且失败时先原地重试一次再换候选页——单次超时不代表这条路不通。
    let startedAt = Date()
    var request = URLRequest(url: url)
    request.timeoutInterval = 12
    request.setValue(ua, forHTTPHeaderField: "User-Agent")
    request.setValue("https://www.tiktok.com/", forHTTPHeaderField: "Referer")
    request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
    if !cookie.isEmpty {
      request.setValue(cookie, forHTTPHeaderField: "Cookie")
    }
    // 关掉 URLSession 自己的 cookie 罐，避免它用空罐覆盖显式 Cookie 头。
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    let session = URLSession(configuration: config)
    prefetchSession = session
    // 必须强引用 self：prefetch 阶段还没有 webView 持有 resolver，
    // 弱引用会让对象在请求返回前就释放掉。
    let task = session.dataTask(with: request) { [self] data, response, error in
      var picked: (url: String, source: String)?
      var foundMeta = ShortVideoPlayMeta()
      if let data = data, data.count > 1024, data.count < 4_000_000,
         let text = String(data: data, encoding: .utf8) {
        // TikTok 必须先把响应裁到「属于这条 id」的对象再取地址，
        // 否则拿到的是推荐流里第一条别人的视频（2026-12-10 iPad 实测）。
        if self.platform == "tiktok" {
          if let jp = ShortVideoPlayResolver.pickItemJSON(text, self.videoId) {
            picked = jp
            foundMeta = ShortVideoPlayResolver.parseMeta(
              text,
              platform: self.platform
            )
            if jp.source.hasPrefix("json") { foundMeta.idVerified = true }
          } else if let embedded = ShortVideoPlayResolver.extractUniversalData(text),
                    let jp = ShortVideoPlayResolver.pickItemJSON(embedded, self.videoId) {
            // 2026-12-31：页面是 HTML，整页 JSONSerialization 会失败；而按
            // `"id":"<id>"` 截窗口时，紧接着的 `"video":{"id":"<同一 id>"}`
            // 会让窗口只剩 ~150 字符，把 250 字符后的 playAddr 裁掉（实测
            // 168KB 页面 200、pick=none）。真实数据在
            // `<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__">` 的 JSON 里，
            // 先把它抽出来再按 id 找 item。
            picked = jp
            foundMeta = ShortVideoPlayResolver.parseMeta(
              embedded,
              platform: self.platform
            )
            if jp.source.hasPrefix("json") { foundMeta.idVerified = true }
          }
        }
        let scopeNeeded = self.platform == "tiktok"
          && picked == nil
        let scoped: String? = scopeNeeded
          ? ShortVideoPlayResolver.scopedToId(text, self.videoId)
          : (self.platform == "tiktok" ? nil : text)
        if let scoped = scoped {
          picked = ShortVideoPlayResolver.pickDetailed(scoped)
          foundMeta = ShortVideoPlayResolver.parseMeta(
            scoped,
            platform: self.platform
          )
          if picked?.source.hasPrefix("bound") == true {
            foundMeta.idVerified = true
          }
        }
      }
      let bytes = data?.count ?? 0
      let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      // 连接阶段超时时 URLSession 不给任何对端信息，只能自己解一次 DNS，
      // 用来区分「解析到坏 IP / IPv6 黑洞」和「服务端明确拒绝」。
      let dns = bytes == 0
        ? ShortVideoPlayResolver.resolveAddresses(url.host ?? "")
        : ""
      var errorText = ""
      if let error = error as NSError? {
        errorText = "\(error.domain)#\(error.code)"
      }
      let index = self.prefetchIndex
      let retried = self.prefetchRetried
      DispatchQueue.main.async {
        self.prefetchSession?.finishTasksAndInvalidate()
        self.prefetchSession = nil
        guard !self.finished else { return }
        self.traceResolve(
          source: "prefetch",
          candidate: index,
          ua: ua,
          bytes: bytes,
          elapsedMs: elapsedMs,
          pick: picked?.source ?? "none",
          status: status,
          dns: dns,
          error: errorText
        )
        if let picked = picked {
          self.meta.merge(foundMeta)
          self.finish(picked.url)
          return
        }
        // 第一次失败先原地重试一次（间歇连接超时），只重试一次。
        if !retried {
          self.prefetchRetried = true
          self.prefetch(url: url, ua: ua, cookie: cookie)
          return
        }
        // 重试仍失败，换下一个候选页（重试额度不重置，总尝试次数有上限）。
        let list = self.prefetchPages()
        let next = index + 1
        if next < list.count, let nextURL = URL(string: list[next]) {
          self.prefetchIndex = next
          self.prefetch(url: nextURL, ua: ua, cookie: cookie)
          return
        }
        // 候选页全失败：先跑一次出口 A/B 探针，再退回 WebView。
        //
        // 208（iPad14,5 / iPadOS 27.2）的失败行只有 `bytes=0 elapsedMs=8001`，
        // 分不清是解析不到 IP、TCP 被丢、还是服务端直接 4xx。
        //
        // 注意别把两条路径的证据混着用：`diag_cache.log` 里那串 HTTP 400 全部
        // 来自 CDN / `api16..22` 播放接口，**不是页面**；页面这一侧 iPad 是
        // `dart-resolve status=-1 pageMs=8002 pageBytes=0`，即连接阶段就没了，
        // 根本没拿到状态码。所以探针必须自己把 DNS / TCP / TLS / HTTP 分开记。
        self.probeEgress(cookie: cookie) {
          guard !self.finished else { return }
          self.startWebView()
        }
      }
    }
    task.resume()
  }

  /// 出口 A/B 探针：把「连不上」拆成 DNS / TCP / TLS / HTTP 四段。
  ///
  /// 三组请求用同一个移动 UA、同一个 6s 超时，只有 Cookie 不同：
  ///   - `nocookie`：无 Cookie 头取同一个视频页
  ///   - `withcookie`：带当前 cookie 罐取同一个视频页
  ///   - `home`：带 Cookie 取 `tiktok.com` 首页（最小页面，排除路径因素）
  ///
  /// 判读（日志最后一行 `egress verdict=…`）：
  ///   - `cookie-poison`：无 Cookie 2xx、带 Cookie 4xx → 罐里有坏 cookie，
  ///     清掉 TikTok 域即可，和网络、签名都无关
  ///   - `egress-unreachable`：三组都 status=0 → DNS/出口不通（容器/代理层）
  ///   - `egress-rejected`：三组都 4xx → 该出口 IP 被 TikTok 整体拒
  ///   - `mixed`：三组不一致，按行看
  ///
  /// 只在「所有候选页都失败」时跑，成功路径不受影响。
  private func probeEgress(cookie: String, completion: @escaping () -> Void) {
    guard !finished else {
      completion()
      return
    }
    egressLines.removeAll()
    let page = "https://www.tiktok.com/@i/video/\(videoId)"
    let targets: [(name: String, url: String, cookie: String)] = [
      ("nocookie", page, ""),
      ("withcookie", page, cookie),
      ("home", "https://www.tiktok.com/", cookie),
    ]
    let group = DispatchGroup()
    let lock = NSLock()
    for target in targets {
      guard let url = URL(string: target.url) else { continue }
      group.enter()
      var request = URLRequest(url: url)
      request.timeoutInterval = 6
      request.setValue(
        ShortVideoPlayResolver.mobileUA,
        forHTTPHeaderField: "User-Agent"
      )
      request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
      if !target.cookie.isEmpty {
        request.setValue(target.cookie, forHTTPHeaderField: "Cookie")
      }
      let config = URLSessionConfiguration.ephemeral
      config.httpShouldSetCookies = false
      config.httpCookieStorage = nil
      let session = URLSession(configuration: config)
      let startedAt = Date()
      let name = target.name
      let task = session.dataTask(with: request) { [self] data, response, error in
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let bytes = data?.count ?? 0
        let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        var errorText = ""
        if let error = error as NSError? {
          errorText = "\(error.domain)#\(error.code)"
        }
        let dns = bytes == 0
          ? ShortVideoPlayResolver.resolveAddresses(url.host ?? "")
          : ""
        var line = "egress probe=\(name) status=\(status) "
          + "bytes=\(bytes) elapsedMs=\(elapsedMs)"
        if !dns.isEmpty {
          line += " dns=\(dns)"
        }
        if !errorText.isEmpty {
          line += " error=\(errorText)"
        }
        lock.lock()
        egressLines[name] = line
        lock.unlock()
        session.finishTasksAndInvalidate()
        group.leave()
      }
      task.resume()
    }
    group.notify(queue: .main) { [self] in
      for name in ["nocookie", "withcookie", "home"] {
        if let line = egressLines[name] {
          PipTrace.log(line)
        }
      }
      // 判读必须按数值，不能用 contains("status=4")：那会把 403 和 4 混为
      // 一谈，也会让 200 与 2 混淆。
      func statusOf(_ name: String) -> Int {
        guard let line = egressLines[name],
              let range = line.range(of: "status=") else { return -1 }
        let rest = line[range.upperBound...]
        let digits = rest.prefix { $0.isNumber }
        return Int(digits) ?? -1
      }
      let noCookie = statusOf("nocookie")
      let withCookie = statusOf("withcookie")
      let home = statusOf("home")
      let statuses = [noCookie, withCookie, home].filter { $0 >= 0 }
      func isOK(_ code: Int) -> Bool { code >= 200 && code < 300 }
      func is4xx(_ code: Int) -> Bool { code >= 400 && code < 500 }
      let verdict: String
      if isOK(noCookie) && is4xx(withCookie) {
        verdict = "cookie-poison"
      } else if !statuses.isEmpty && statuses.allSatisfy({ $0 == 0 }) {
        verdict = "egress-unreachable"
      } else if !statuses.isEmpty && statuses.allSatisfy(is4xx) {
        verdict = "egress-rejected"
      } else if statuses.isEmpty {
        verdict = "no-probe-result"
      } else {
        verdict = "mixed"
      }
      PipTrace.log("egress verdict=\(verdict) videoId=\(videoId)")
      completion()
    }
  }

  /// 解析主机名到 IP，只用于诊断（判断是不是连到了坏 IP / 只拿到 IPv6）。
  private static func resolveAddresses(_ host: String) -> String {
    guard !host.isEmpty else { return "unresolved" }
    var hints = addrinfo(
      ai_flags: AI_ADDRCONFIG,
      ai_family: AF_UNSPEC,
      ai_socktype: SOCK_STREAM,
      ai_protocol: 0,
      ai_addrlen: 0,
      ai_canonname: nil,
      ai_addr: nil,
      ai_next: nil
    )
    var info: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, "443", &hints, &info) == 0, let head = info else {
      return "unresolved"
    }
    defer { freeaddrinfo(head) }
    var out: [String] = []
    var node: UnsafeMutablePointer<addrinfo>? = head
    while let cur = node, out.count < 4 {
      var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(
        cur.pointee.ai_addr,
        cur.pointee.ai_addrlen,
        &buf,
        socklen_t(buf.count),
        nil,
        0,
        NI_NUMERICHOST
      ) == 0 {
        let ip = String(cString: buf)
        if !out.contains(ip) { out.append(ip) }
      }
      node = cur.pointee.ai_next
    }
    return out.isEmpty ? "unresolved" : out.joined(separator: ",")
  }

  /// 解析路径诊断：下一份 diag 直接看出这次走 prefetch 还是 webview、
  /// 第几个候选、哪种 UA、下了多少字节、花了多久、pick 命中哪条分支，
  /// 失败时还带 HTTP 状态、DNS 解析结果和 URLSession 错误码。
  private func traceResolve(
    source: String,
    candidate: Int,
    ua: String,
    bytes: Int,
    elapsedMs: Int,
    pick: String,
    status: Int = 0,
    dns: String = "",
    error: String = "",
    stats: String = ""
  ) {
    let uaKind = ua.contains("Mobile") || ua.contains("Android")
      ? "mobile"
      : "desktop"
    var line = "play-resolve resolver-source=\(source) candidate=\(candidate) "
      + "ua=\(uaKind) bytes=\(bytes) elapsedMs=\(elapsedMs) "
      + "pick=\(pick) videoId=\(videoId)"
    if status != 0 {
      line += " status=\(status)"
    }
    if !dns.isEmpty {
      line += " dns=\(dns)"
    }
    if !error.isEmpty {
      line += " error=\(error)"
    }
    // WebView 放弃时把页面里的请求统计一起落盘：`seen=0` 说明它压根没发出
    // 任何 XHR/fetch（那就是 UA/登录态的问题）；`seen>0 但 apiLike=0` 说明
    // 发的是静态资源、没走到 item 接口；`interesting=0` 说明响应体里没有
    // 我们认的字段名。三种情况修法完全不同，没有这行就只能猜。
    if !stats.isEmpty {
      line += " \(stats)"
    }
    PipTrace.log(line)
  }

  private func startWebView() {
    guard !finished else { return }
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    config.defaultWebpagePreferences.preferredContentMode =
      platform == "douyin" ? .mobile : .desktop
    let controller = WKUserContentController()
    controller.add(self, name: ShortVideoPlayResolver.handlerName)
    // 两个平台都注入：TikTok 以前只在 douyin 分支注入，等于它的 WebView
    // 从来没有任何拦截能力，`webview` 行永远 bytes=0。
    controller.addUserScript(
      WKUserScript(
        source: ShortVideoPlayResolver.hookScript,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
      )
    )
    config.userContentController = controller
    let web = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 390, height: 844),
      configuration: config
    )
    web.customUserAgent = effectiveUserAgent()
    web.navigationDelegate = self
    webView = web
    candidate = 0
    retries = 0
    load(candidate: 0)
    let ticker = Timer(timeInterval: 0.9, repeats: true) { [weak self] _ in
      self?.poll()
    }
    RunLoop.main.add(ticker, forMode: .common)
    timer = ticker
  }

  private func load(candidate index: Int) {
    guard !finished, let web = webView else { return }
    let list = pages()
    guard index >= 0, index < list.count, let url = URL(string: list[index]) else {
      return
    }
    var request = URLRequest(url: url)
    request.setValue(effectiveUserAgent(), forHTTPHeaderField: "User-Agent")
    pageStartedAt = Date()
    web.load(request)
  }

  private func poll() {
    guard !finished, let web = webView else { return }
    ticks += 1
    // 约 18 秒还没捞到就放弃，别把播放卡住。
    if ticks > 20 {
      // 放弃时也留一条诊断：否则 diag 里只有「没有 play-resolve 行」，
      // 分不清是没走到解析还是 webview 一直没命中。WKWebView 不暴露页面
      // 下载字节，这里 bytes 记 0。
      //
      // 但要先问一次页面里的统计：`webview-reqs seen=N apiLike=N hosts=[…]`
      // 才能回答「WebView 到底有没有发出 item 请求」。只报数字，不带正文。
      let giveUpCandidate = candidate
      let giveUpElapsed = Int(Date().timeIntervalSince(pageStartedAt) * 1000)
      let giveUpUA = effectiveUserAgent()
      web.evaluateJavaScript("window.__piliReqStats || ''") { [weak self] value, _ in
        guard let self else { return }
        let stats = (value as? String) ?? ""
        self.traceResolve(
          source: "webview",
          candidate: giveUpCandidate,
          ua: giveUpUA,
          bytes: 0,
          elapsedMs: giveUpElapsed,
          pick: "none",
          stats: stats
        )
        self.finish(self.uriFallback, reason: self.failureReason())
      }
      return
    }
    // 第 7 / 13 个 tick 依次换下一个候选页：
    // 抖音 www → iesdouyin/share → m.douyin/share；
    // TikTok @i/video → m.tiktok → embed。
    if ticks == 7 || ticks == 13 {
      let list = pages()
      let next = candidate + 1
      if next < list.count {
        candidate = next
        retries = 0
        load(candidate: candidate)
        return
      }
    }
    let js = """
    (function () {
      var out = [];
      try {
        var v = document.querySelector('video');
        if (v) {
          var src = v.currentSrc || v.src || '';
          if (src) { out.push(src); }
        }
      } catch (e) {}
      var ids = ['__UNIVERSAL_DATA_FOR_REHYDRATION__', '__pace_f', '_ROUTER_DATA'];
      for (var i = 0; i < ids.length; i++) {
        try {
          var el = document.getElementById(ids[i]);
          if (el && el.textContent && el.textContent.length > 100) {
            out.push(el.textContent);
          }
        } catch (e) {}
      }
      try {
        if (window.__UNIVERSAL_DATA_FOR_REHYDRATION__) {
          out.push(JSON.stringify(window.__UNIVERSAL_DATA_FOR_REHYDRATION__));
        }
      } catch (e) {}
      try {
        if (window.__pace_f) { out.push(String(window.__pace_f)); }
      } catch (e) {}
      try {
        var html = document.documentElement ? document.documentElement.innerHTML : '';
        // 164: 整页 HTML 不再整段桥回主线程——60 万字符的 NSString 跨进程桥接会在
        // 主线程逐字符扫描、卡 300~500ms（diag 222615 的 main-stall 栈顶
        // _CFStringCheckAndGetCharacterAtIndex 就是它）。关键 play url 在
        // video.currentSrc / universal data / router data（都排在 html 之前、完整保留），
        // 这里只带回前 8 万字符做兜底。
        // 179: HTML 兜底从 8 万降到 2 万。play url 一定在
        // video.currentSrc / universal data / router data 里（都排在 html 前面且完整保留），
        // 8 万字符的 HTML 几乎从没被用到，却让每次解析多搬 6 万字符跨进程。
        if (html) { out.push(html.substring(0, 20000)); }
      } catch (e) {}
      // 兜底把总回传截到 20 万字符，确保跨进程回主线程的量有界。
      var joined = out.join('\\n');
      // 179: 总回传上限 20 万 -> 6 万。跨进程 NSString 桥接本身就在主线程上，
      // 越小越不容易出现 1.3s 级的 main-stall（diag 165626 实锤 phase=play-parse 1305ms）。
      return joined.length > 60000 ? joined.substring(0, 60000) : joined;
    })()
    """
    web.evaluateJavaScript(js) { [self] value, _ in
      guard !self.finished else { return }
      // 165: 不用 text.count（对跨进程回来的整条 NSString 做 O(n) 逐字符计数会在主线程
      // 扫一遍），改为 isEmpty 判断，避免主线程再补一次大串扫描。
      guard let text = value as? String, !text.isEmpty else { return }
      self.consume(text)
    }
  }

  private func consume(_ text: String, stats: String = "") {
    // TikTok 只认「属于这条 id」的那段文本。
    //
    // 2026-12-10 用户 iPad 实测：215 之后仍然播别人的视频，且重解析多少次都是
    // 同一支——因为收藏页/详情页回来的常常是推荐流（itemList/feed），整段里
    // 第一个 play_addr 属于第一条推荐，不是用户点的那条。这里先按 id 裁窗口，
    // 裁不到就直接丢掉这份响应（宁可判「未解析」，也不播别人的）。
    var body = text
    // TikTok：先按「结构化 JSON + 条目 id」挑对象（2026-12-14 起的主路径）。
    // 文本窗口裁剪只留作兜底——因为对象里 author/music 也带 "id"，窗口常被
    // 提前截断，取不到 video.playAddr，这就是「偶尔对、多数错」的算法根因。
    var jsonPick: (url: String, source: String)?
    if self.platform == "tiktok", !self.videoId.isEmpty {
      if let jp = ShortVideoPlayResolver.pickItemJSON(text, self.videoId) {
        jsonPick = jp
      } else {
        guard let scoped = ShortVideoPlayResolver.scopedToId(text, self.videoId) else {
          return
        }
        body = scoped
      }
    }
    let jsonPickFinal = jsonPick
    // 144 的 main-stack 抓到：这里在**主线程**对整段（可达 60 万字符）网页文本做
    // parseMeta/pick，内部 split 全量切分，6S 上单次可达 5.3 秒，把主线程直接堵死
    // （画面/滑动全卡）。改成在后台线程解析，只在主线程回写状态/finish。
    let platform = self.platform
    let candidateIndex = self.candidate
    let ua = self.effectiveUserAgent()
    let elapsedMs = Int(Date().timeIntervalSince(self.pageStartedAt) * 1000)
    let hookStats = stats
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self else { return }
      PipTrace.setPhase("play-parse")
      let parsedMeta = ShortVideoPlayResolver.parseMeta(body, platform: platform)
      let picked = jsonPickFinal ?? ShortVideoPlayResolver.pickDetailed(body)
      let pickedURL = picked?.url
      let pickedSource = picked?.source ?? "none"
      let pickedVerified = pickedSource.hasPrefix("bound")
        || pickedSource.hasPrefix("json")
      let pageBytes = body.utf8.count
      let pickedURI = ShortVideoPlayResolver.pickPlayURI(body)
      let lower = body.lowercased()
      // 风控 / 验证页和登录墙是两回事：captcha、verify、访问频繁说明平台
      // 拦了这次请求，不是用户没登录。混在一起会让已登录用户一直看到
      // 「需要登录网页」。
      let blocked = lower.contains("captcha")
        || lower.contains("verify-center")
        || lower.contains("verify_center")
        || lower.contains("安全验证")
        || lower.contains("访问频繁")
        || lower.contains("访问过于频繁")
      // 登录墙只认明确的文案；passport 路由在分享页脚本里到处都是，
      // 真正的登录跳转交给 didFinish 按 URL / 标题判断。
      let login = lower.contains("登录后查看")
        || lower.contains("登录后才能")
        || lower.contains("请先登录")
      PipTrace.setPhase("idle")
      DispatchQueue.main.async {
        guard !self.finished else { return }
        self.meta.merge(parsedMeta)
        if pickedVerified { self.meta.idVerified = true }
        if let pickedURL = pickedURL {
          // WKWebView 不暴露页面下载字节；这里的 bytes 是桥回主线程的
          // 文本字节数，prefetch 那条才是真实下载字节。
          self.traceResolve(
            source: "webview",
            candidate: candidateIndex,
            ua: ua,
            bytes: pageBytes,
            elapsedMs: elapsedMs,
            pick: pickedSource,
            stats: hookStats
          )
          self.finish(pickedURL)
          return
        }
        if self.uriFallback == nil, let pickedURI = pickedURI {
          // 只有抖音能用 `aweme/v1/play` 拼兜底：`play_addr.uri` 是抖音自己的
          // 播放接口参数。TikTok 的 uri 与这个域名/参数格式完全不通用，拼出来
          // 必然 400/404——以前两个平台共用这段，TikTok 拿到的是一个死地址，
          // 反而把「解析失败」伪装成「解析成功但播不了」。TikTok 这里不拼，
          // 让它继续走 embed 页/直链，拿不到就明确失败，由播放侧回退重解析。
          if self.platform == "douyin" {
            self.uriFallback = "https://www.iesdouyin.com/aweme/v1/play/"
              + "?video_id=\(pickedURI)&ratio=720p&line=0"
            self.uriFoundAt = self.ticks
          }
        }
        if login { self.loginDetected = true }
        if blocked { self.blockedDetected = true }
      }
    }
  }

  private func failureReason() -> String {
    if loginDetected { return "login" }
    if blockedDetected { return "blocked" }
    if !pageLoaded { return networkError ? "network" : "notfound" }
    return "empty"
  }

  private func finish(_ url: String?, reason: String = "") {
    if finished { return }
    finished = true
    timer?.invalidate()
    timer = nil
    webView?.stopLoading()
    webView?.navigationDelegate = nil
    webView?.configuration.userContentController
      .removeScriptMessageHandler(forName: ShortVideoPlayResolver.handlerName)
    webView = nil
    let result = url ?? ""
    let detail = result.isEmpty ? reason : ""
    let done = completion
    let resolvedMeta = meta
    DispatchQueue.main.async {
      done(result, detail, resolvedMeta)
    }
  }

  // MARK: - WKNavigationDelegate

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard !finished else { return }
    pageLoaded = true
    // 登录墙通常会把地址跳到 passport / login，标题也会变。
    webView.evaluateJavaScript(
      "(function () { return (location.href || '') + '\\n' "
        + "+ (document.title || ''); })()"
    ) { [weak self] value, _ in
      guard let self = self, !self.finished else { return }
      guard let text = value as? String else { return }
      // 只认 URL 的登录路由或标题本身就是登录/验证墙。
      // 之前用 href 里任意 "login"/"passport" 子串，分享链接的查询参数、
      // 跳转脚本都会命中，导致已登录也报「需要登录网页后才能解析」。
      let lines = text.split(separator: "\n", maxSplits: 1).map(String.init)
      let href = (lines.first ?? "").lowercased()
      let title = (lines.count > 1 ? lines[1] : "").lowercased()
      // 只看 URL 的 host / path，别让 query 里的 redirect_uri 命中登录墙。
      let parsed = URL(string: href)
      let host = (parsed?.host ?? "").lowercased()
      let path = (parsed?.path ?? "").lowercased()
      let loginHref = path == "/login"
        || path.hasPrefix("/login/")
        || path.contains("/passport/web/login")
        || host.contains("passport")
        || host.hasPrefix("sso.")
      let blockedHref = path.contains("verify")
        || path.contains("captcha")
        || host.contains("verify")
      let loginTitle = title.contains("登录")
        || title.contains("log in")
        || title.contains("sign in")
      let blockedTitle = title.contains("安全验证")
        || title.contains("访问频繁")
      if loginHref || loginTitle {
        self.loginDetected = true
      }
      if blockedHref || blockedTitle {
        self.blockedDetected = true
      }
    }
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    handleNavigationFailure()
  }

  func webView(
    _ webView: WKWebView,
    didFail navigation: WKNavigation!,
    withError error: Error
  ) {
    handleNavigationFailure()
  }

  private func handleNavigationFailure() {
    guard !finished else { return }
    networkError = true
    // TikTok 每个候选页重试 2 次再换下一个。
    if platform == "tiktok", retries < 2, ticks < 12 {
      retries += 1
      load(candidate: candidate)
      return
    }
    // 抖音某个候选页打不开时直接往后走，别把 18 秒耗在同一个域名上。
    if platform == "douyin", candidate + 1 < pages().count, ticks < 13 {
      candidate += 1
      retries = 0
      load(candidate: candidate)
    }
  }

  // MARK: - WKScriptMessageHandler

  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    guard !finished, message.name == ShortVideoPlayResolver.handlerName else {
      return
    }
    if let body = message.body as? [String: Any],
       let text = body["body"] as? String {
      // 命中时顺带把请求统计记下来：能看出这次成功是靠多少个请求换来的，
      // 以及 TikTok 到底是走了 item 接口还是静态页。
      consume(text, stats: (body["stats"] as? String) ?? "")
    } else if let text = message.body as? String {
      consume(text)
    }
  }

  /// 页面里注入的钩子：包住 fetch / XMLHttpRequest，把带播放地址的响应体回传。
  private static let hookScript = #"""
  (function () {
    if (window.__piliShortVideoResolver) { return; }
    window.__piliShortVideoResolver = true;
    var HANDLER = 'shortvideo_resolve';
    var STATS = { seen: 0, interesting: 0, sent: 0, apiLike: 0, hosts: {} };
    function interesting(text) {
      if (!text || text.length < 80) { return false; }
      // TikTok 的 item 响应是 camelCase：`playAddr` / `bitrateInfo` /
      // `video.playAddr`，没有下划线的 `play_addr`、也不一定带 `url_list`。
      // 209 之前这里只认 snake_case，TikTok 就算发出了 item 请求也会被丢掉。
      return text.indexOf('play_addr') >= 0
        || text.indexOf('url_list') >= 0
        || text.indexOf('playAddr') >= 0
        || text.indexOf('bitrateInfo') >= 0;
    }
    // 只统计、不回传正文：用来回答「WebView 到底有没有发出 item 请求」。
    // 208/209 的 webview 行一直是 bytes=0，分不清是没发请求、还是发了被
    // interesting() 丢掉。这里把每个响应按 host 计数，最后随第一条命中一起报。
    function note(url, text) {
      try {
        STATS.seen++;
        var u = String(url || '');
        var host = '';
        var m = u.match(/^https?:\/\/([^\/?#]+)/i);
        if (m) { host = m[1].toLowerCase(); }
        if (host) { STATS.hosts[host] = (STATS.hosts[host] || 0) + 1; }
        if (u.indexOf('/api/') >= 0 || u.indexOf('item') >= 0
            || u.indexOf('aweme') >= 0) { STATS.apiLike++; }
        // 每次请求都刷新一次快照，原生在放弃时直接读，不用再算。
        window.__piliReqStats = statsSnapshot();
      } catch (e) {}
    }
    function statsSnapshot() {
      try {
        var parts = [];
        for (var h in STATS.hosts) {
          if (STATS.hosts.hasOwnProperty(h)) {
            parts.push(h + '=' + STATS.hosts[h]);
          }
        }
        return 'webview-reqs seen=' + STATS.seen
          + ' apiLike=' + STATS.apiLike
          + ' interesting=' + STATS.interesting
          + ' sent=' + STATS.sent
          + ' hosts=[' + parts.join(',') + ']';
      } catch (e) { return ''; }
    }
    // 暴露给原生：放弃时（一条响应都没命中）也要能问出「发了几个请求」。
    function publishStats() {
      try {
        window.__piliReqStats = statsSnapshot();
      } catch (e) {}
    }
    // 先写一次：即使一个请求都没发，原生 evaluateJavaScript 也能拿到
    // `seen=0` 而不是空串，这才是「WebView 压根没发 XHR」的确证。
    publishStats();
    function post(url, text) {
      try {
        note(url, text);
        if (!interesting(text)) { return; }
        STATS.interesting++;
        STATS.sent++;
        window.webkit.messageHandlers[HANDLER].postMessage({
          url: String(url || ''),
          body: text,
          stats: statsSnapshot()
        });
      } catch (e) {}
    }
    var originalFetch = window.fetch;
    if (originalFetch) {
      window.fetch = function () {
        var args = arguments;
        var url = '';
        try { url = (args[0] && args[0].url) ? args[0].url : args[0]; } catch (e) {}
        var promise = originalFetch.apply(this, args);
        try {
          promise.then(function (response) {
            try {
              response.clone().text().then(function (text) {
                post(url, text);
              }).catch(function () {});
            } catch (e) {}
          }).catch(function () {});
        } catch (e) {}
        return promise;
      };
    }
    var open = XMLHttpRequest.prototype.open;
    var send = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (method, url) {
      this.__piliURL = url;
      return open.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function () {
      var xhr = this;
      try {
        xhr.addEventListener('load', function () {
          try {
            var type = xhr.responseType;
            var text = (type === '' || type === 'text') ? xhr.responseText : '';
            if (!text && typeof xhr.response === 'string') {
              text = xhr.response;
            }
            post(xhr.__piliURL, text);
          } catch (e) {}
        });
      } catch (e) {}
      return send.apply(this, arguments);
    };
  })();
  """#

  // MARK: - 元数据（标题 / 作者 / 封面 / 时长）

  /// 从抓到的响应体里抠元数据：抖音详情是 `{"aweme_detail": {...}}`，
  /// 网页首屏是内嵌 JSON；TikTok 是 `itemInfo` / `itemStruct`。
  /// 只认带 `video` 的对象，避免把评论里的 `desc` 当成标题。
  static func parseMeta(_ text: String, platform: String) -> ShortVideoPlayMeta {
    var meta = ShortVideoPlayMeta()
    // 只有视频 src 的轮询结果没必要进 JSON 解析，省点老机器的 CPU。
    if !text.contains("\"nickname\"") && !text.contains("\"desc\"") {
      return meta
    }
    for item in candidateItems(in: text) {
      meta.merge(metaItem(item, platform: platform))
    }
    return meta
  }

  private static func candidateItems(in text: String) -> [[String: Any]] {
    var results: [[String: Any]] = []
    if let data = text.data(using: .utf8),
       let root = try? JSONSerialization.jsonObject(with: data) {
      collect(root, into: &results, depth: 0)
    }
    if !results.isEmpty { return results }
    // 首屏 HTML / 内嵌脚本不是纯 JSON：按 key 找到值，再做括号配对。
    for key in ["aweme_detail", "itemInfo", "itemStruct", "aweme_list"] {
      var searchStart = text.startIndex
      while searchStart < text.endIndex, results.count < 8 {
        guard let marker = text.range(
          of: "\"\(key)\"",
          range: searchStart..<text.endIndex
        ) else { break }
        searchStart = marker.upperBound
        guard let colon = text.range(
          of: ":",
          range: marker.upperBound..<text.endIndex
        ) else { break }
        var index = colon.upperBound
        while index < text.endIndex, text[index] == " " {
          index = text.index(after: index)
        }
        guard index < text.endIndex else { break }
        let open = text[index]
        guard open == "{" || open == "[" else { continue }
        guard let raw = balanced(
          text,
          from: index,
          open: open,
          close: open == "{" ? "}" : "]"
        ) else { continue }
        guard let data = raw.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data)
        else { continue }
        collect(parsed, into: &results, depth: 0)
      }
    }
    return results
  }

  private static func collect(
    _ node: Any,
    into results: inout [[String: Any]],
    depth: Int
  ) {
    if depth > 8 || results.count >= 8 { return }
    if let dict = node as? [String: Any] {
      if dict["video"] is [String: Any],
         dict["desc"] != nil || dict["author"] != nil
           || dict["authorInfo"] != nil {
        results.append(dict)
      }
      for key in [
        "aweme_detail", "itemInfo", "itemStruct", "aweme_list",
        "item_list", "itemList", "videoData", "data", "aweme",
      ] {
        if let child = dict[key] {
          collect(child, into: &results, depth: depth + 1)
        }
      }
    } else if let list = node as? [Any] {
      for child in list.prefix(3) {
        collect(child, into: &results, depth: depth + 1)
      }
    }
  }

  private static func metaItem(
    _ item: [String: Any],
    platform: String
  ) -> ShortVideoPlayMeta {
    var meta = ShortVideoPlayMeta()
    meta.title = string(item["desc"]) ?? string(item["title"]) ?? ""
    if let author = item["author"] as? [String: Any] {
      meta.author = string(author["nickname"])
        ?? string(author["uniqueId"])
        ?? string(author["unique_id"])
        ?? ""
    } else {
      meta.author = string(item["author"]) ?? string(item["authorName"]) ?? ""
    }
    guard let video = item["video"] as? [String: Any] else { return meta }
    // 只返回 `video.cover`（平台生成好的缩略图）。
    //
    // 以前这里依次回退 `origin_cover` / `dynamic_cover`：那张是原图和动图，
    // Dart 侧看 URL 分不出出处（同一 CDN、同一种变换串），于是「补封面」
    // 链路干脆整条不落库，用户看到的就是「一条都没封面」（2026-12-09 报的）。
    // 现在把回退砍在原生这一侧：只给缩略图，Dart 拿到就敢存，
    // 6S 磁盘也不用替原图买单。
    meta.cover = firstURL(video["cover"]) ?? ""
    let duration = int(video["duration"]) ?? int(video["durationMs"]) ?? 0
    // 抖音的 duration 是毫秒，TikTok 是秒。
    meta.durationMs = platform == "tiktok" ? duration * 1000 : duration
    return meta
  }

  private static func firstURL(_ value: Any?) -> String? {
    if let text = string(value), text.hasPrefix("http") {
      return unescape(text)
    }
    guard let dict = value as? [String: Any] else { return nil }
    for key in ["url_list", "UrlList", "urlList", "urls"] {
      if let list = dict[key] as? [Any] {
        for entry in list {
          if let text = string(entry), text.hasPrefix("http") {
            return unescape(text)
          }
        }
      }
    }
    if let text = string(dict["url"]), text.hasPrefix("http") {
      return unescape(text)
    }
    return nil
  }

  private static func string(_ value: Any?) -> String? {
    if let text = value as? String, !text.isEmpty { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
  }

  private static func int(_ value: Any?) -> Int? {
    if let number = value as? Int { return number }
    if let number = value as? NSNumber { return number.intValue }
    if let number = value as? Double { return Int(number) }
    if let text = value as? String { return Int(text) }
    return nil
  }

  /// 从 `open` 位置起做括号配对（跳过字符串里的括号）。
  private static func balanced(
    _ text: String,
    from start: String.Index,
    open: Character,
    close: Character
  ) -> String? {
    var depth = 0
    var inString = false
    var escaped = false
    var index = start
    while index < text.endIndex {
      let char = text[index]
      if inString {
        if escaped {
          escaped = false
        } else if char == "\\" {
          escaped = true
        } else if char == "\"" {
          inString = false
        }
      } else if char == "\"" {
        inString = true
      } else if char == open {
        depth += 1
      } else if char == close {
        depth -= 1
        if depth == 0 { return String(text[start...index]) }
      }
      index = text.index(after: index)
    }
    return nil
  }

  /// 在页面 JSON 里挑一条能直接下的地址：优先 play_addr.url_list。
  static func pick(_ text: String) -> String? {
    pickDetailed(text)?.url
  }

  /// 从 HTML 页面里抽 `__UNIVERSAL_DATA_FOR_REHYDRATION__` 的 JSON 文本。
  ///
  /// 2026-12-31 实测：TikTok 视频页是 HTML（155KB），结构化数据在
  /// `<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">`
  /// 里，不是整页 JSON；不抽出来，整页 JSONSerialization 必失败。
  static func extractUniversalData(_ text: String) -> String? {
    let markers = [
      "id=\"__UNIVERSAL_DATA_FOR_REHYDRATION__\"",
      "id='__UNIVERSAL_DATA_FOR_REHYDRATION__'",
    ]
    for marker in markers {
      guard let r = text.range(of: marker) else { continue }
      guard let gt = text.range(
        of: ">",
        range: r.upperBound..<text.endIndex
      ) else { continue }
      guard let end = text.range(
        of: "</script>",
        range: gt.upperBound..<text.endIndex
      ) else { continue }
      let json = String(text[gt.upperBound..<end.lowerBound])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if !json.isEmpty { return json }
    }
    return nil
  }

  /// 结构化取对象：把响应体当 JSON 解析，递归找 `id/awemeId/itemId == 期望 id`
  /// 的那个 item，再从 `video.playAddr` / `play_addr.url_list` /
  /// `bitrateInfo[].PlayAddr.UrlList` 取播放地址。
  ///
  /// 这是 2026-12-14 起 TikTok 的主路径：不再在整页文本里按 `"id":"<id>"`
  /// 截窗口（作者/音乐对象也带 `"id"`，窗口会被提前截断 → 取不到或取错）。
  static func pickItemJSON(
    _ text: String,
    _ expectedId: String
  ) -> (url: String, source: String)? {
    guard !expectedId.isEmpty,
          let data = text.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(
            with: data,
            options: [.fragmentsAllowed]
          ) else { return nil }
    var found: [String: Any]?
    func walk(_ node: Any) {
      if found != nil { return }
      if let dict = node as? [String: Any] {
        for key in ["id", "awemeId", "aweme_id", "itemId", "item_id"] {
          if let v = dict[key] as? String, v == expectedId {
            found = dict
            return
          }
        }
        for v in dict.values { walk(v) }
      } else if let arr = node as? [Any] {
        for v in arr { walk(v) }
      }
    }
    walk(root)
    guard let item = found,
          let video = item["video"] as? [String: Any] else { return nil }
    func firstHTTP(_ any: Any?) -> String? {
      if let s = any as? String { return s.hasPrefix("http") ? s : nil }
      if let l = any as? [Any] {
        for e in l { if let s = e as? String, s.hasPrefix("http") { return s } }
      }
      if let d = any as? [String: Any] {
        if let u = firstHTTP(d["UrlList"] ?? d["urlList"] ?? d["url_list"]) {
          return u
        }
      }
      return nil
    }
    if let u = firstHTTP(video["playAddr"]) { return (u, "json-camel") }
    if let u = firstHTTP(video["play_addr"]) { return (u, "json-snake") }
    if let bits = video["bitrateInfo"] as? [Any] {
      for b in bits {
        if let d = b as? [String: Any], let u = firstHTTP(d["PlayAddr"]) {
          return (u, "json-bitrate")
        }
      }
    }
    return nil
  }

  /// 命中来源（snake / camel / cdn）一并返回，供诊断日志标注走了哪条路径。
  static func pickDetailed(_ text: String) -> (url: String, source: String)? {
    if let url = pickPlayAddr(text) { return (url, "snake") }
    if let url = pickPlayAddrCamel(text) { return (url, "camel") }
    if let url = pickAnyCDN(text) { return (url, "cdn") }
    return nil
  }

  /// 把整段响应裁到「属于 expectedId 的那个对象」。
  ///
  /// 2026-12-09 iPad 实测：TikTok 无论哪个收藏夹、无论重解析多少次，拿到的都是
  /// **同一个别的视频**。原因在这里——[pickDetailed] 取的是整段响应里**第一个**
  /// play_addr/playAddr；而收藏页拉到的往往是推荐流（itemList / feed），
  /// 第一条根本不是用户点的那条，于是稳定地播成别人的片、每次还都是同一支。
  ///
  /// 这里从 `"id":"<expectedId>"` 起截一段窗口（到下一个 `"id":` 或 20000 字符），
  /// 之后所有元数据/地址解析都只在这段里做。找不到就返回 nil——
  /// **宁可这条判「未解析」，也绝不拿别人的流**。
  static func scopedToId(_ text: String, _ expectedId: String) -> String? {
    guard !expectedId.isEmpty else { return nil }
    let needles = [
      "\"id\":\"\(expectedId)\"",
      "\"id\": \"\(expectedId)\"",
      "\"aweme_id\":\"\(expectedId)\"",
      "\"awemeId\":\"\(expectedId)\"",
      "\"itemId\":\"\(expectedId)\"",
      "\"item_id\":\"\(expectedId)\"",
    ]
    var best: Range<String.Index>?
    for needle in needles {
      guard let r = text.range(of: needle) else { continue }
      if best == nil || r.lowerBound < best!.lowerBound { best = r }
    }
    guard let hit = best else { return nil }
    var window = String(text[hit.lowerBound...].prefix(20000))
    // 截到下一个对象的 id 键，避免窗口跨进下一条、把别人的 playAddr 抓进来。
    // 同一视频的 id（itemStruct 后紧跟 `"video":{"id":"<同一 id>"}`）不算新对象，
    // 必须跳过——否则窗口只剩 ~150 字符、把 250 字符处的 playAddr 裁掉，
    // 实测 168KB 页面 200 却 pick=none（2026-12-31）。
    var search = window.index(window.startIndex, offsetBy: min(32, window.count))
    while let next = window.range(of: "\"id\":", range: search..<window.endIndex) {
      let tail = window[next.upperBound...].drop { $0 == " " }
      if tail.hasPrefix("\"\(expectedId)\"") {
        search = next.upperBound
        continue
      }
      window = String(window[..<next.lowerBound])
      break
    }
    return window.isEmpty ? nil : window
  }

  private static func pickPlayAddr(_ text: String) -> String? {
    var searchStart = text.startIndex
    while searchStart < text.endIndex,
          let key = text.range(
            of: "\"play_addr\"",
            range: searchStart..<text.endIndex
          ) {
      let tail = String(text[key.lowerBound...].prefix(4000))
      if let url = urlList(in: tail) { return url }
      searchStart = key.upperBound
    }
    return nil
  }

  /// TikTok 页面给的是 camelCase `"playAddr":"https:\u002F\u002F..."`（裸字符串、
  /// 没有 url_list）：取 key 后第一个引号串，还原转义后再过 isPlayable，
  /// 省掉 pickAnyCDN 的全量扫描。
  private static func pickPlayAddrCamel(_ text: String) -> String? {
    var searchStart = text.startIndex
    while searchStart < text.endIndex,
          let key = text.range(
            of: "\"playAddr\"",
            range: searchStart..<text.endIndex
          ) {
      searchStart = key.upperBound
      guard let open = text.range(
        of: "\"",
        range: searchStart..<text.endIndex
      ) else { continue }
      guard let close = text.range(
        of: "\"",
        range: open.upperBound..<text.endIndex
      ) else { continue }
      let token = unescape(String(text[open.upperBound..<close.lowerBound]))
      if token.hasPrefix("http"), isPlayable(token) { return token }
    }
    return nil
  }

  private static func urlList(in body: String) -> String? {
    guard let key = body.range(of: "\"url_list\"") else { return nil }
    guard let open = body.range(
      of: "[",
      range: key.upperBound..<body.endIndex
    ) else { return nil }
    guard let close = body.range(
      of: "]",
      range: open.upperBound..<body.endIndex
    ) else { return nil }
    let array = body[open.upperBound..<close.lowerBound]
    var fallback: String?
    for raw in array.split(separator: "\"") {
      var token = unescape(String(raw))
      guard token.hasPrefix("http"), isPlayable(token) else { continue }
      if token.contains("playwm") {
        token = token.replacingOccurrences(of: "playwm", with: "play")
      }
      if token.contains("mime_type=video_mp4") { return token }
      if fallback == nil { fallback = token }
    }
    return fallback
  }

  private static func pickAnyCDN(_ text: String) -> String? {
    var fallback: String?
    for raw in text.split(separator: "\"") {
      guard raw.contains("http") else { continue }
      var token = unescape(String(raw))
      guard token.hasPrefix("http"), isPlayable(token) else { continue }
      if token.contains("playwm") {
        token = token.replacingOccurrences(of: "playwm", with: "play")
      }
      // 真 CDN 优先：`/video/tos/` 和 `mime_type=video_mp4` 是签过名的媒体地址。
      // `aweme/v1/play/` 只是长期接口（TikTok 四个域名实测全 400），能命中也不能
      // 盖过真 CDN —— 否则会拿到一条永远播不了、却看着「解析成功」的地址。
      if token.contains("/video/tos/") || token.contains("mime_type=video_mp4") {
        return token
      }
      if fallback == nil { fallback = token }
    }
    return fallback
  }

  private static func isPlayable(_ token: String) -> Bool {
    let looksMedia = token.contains("/video/tos/")
      || token.contains("aweme/v1/play/")
      || token.contains("douyinvod")
      || token.contains("mime_type=video_mp4")
    if !looksMedia { return false }
    // 页面地址不是媒体地址。
    //
    // 2026-12-08 诊断实证（build 207 / iPad14,5）：`pick=cdn` 把一条
    // **www.tiktok.com 的网页 URL** 当成直链交了出去 —— 页面 HTML 里只要
    // 出现 `aweme/v1/play/` 或 `mime_type=video_mp4` 字样（播放器初始化参数、
    // 埋点、预连接都带），全量扫描就会命中它。结果 mpv 打开的是 HTML，
    // 零字节、`positionMs` 恒 0、`expiresIn=-1`（没有签名过期参数），
    // 表现成「解析成功但播不了」，把真正的失败掩盖掉了。
    //
    // 判据：站点自己的**页面**主机 + 不是 `aweme/v1/play/` 播放接口 → 不是媒体。
    // 注意不能按域名后缀一刀切：TikTok 真实 CDN 就是 `v16-webapp-prime.us.tiktok.com`，
    // 抖音真实播放接口就是 `www.iesdouyin.com/aweme/v1/play/`，两者都必须放行。
    if let url = URL(string: token), let host = url.host?.lowercased() {
      let pageHosts: Set<String> = [
        "www.tiktok.com", "m.tiktok.com",
        "www.douyin.com", "m.douyin.com", "www.iesdouyin.com",
      ]
      if pageHosts.contains(host), !url.path.contains("aweme/v1/play") {
        return false
      }
    }
    return true
  }

  /// `play_addr.uri` 是官方播放接口的参数，直链都拿不到时用它兜底。
  static func pickPlayURI(_ text: String) -> String? {
    var searchStart = text.startIndex
    while searchStart < text.endIndex,
          let key = text.range(
            of: "\"play_addr\"",
            range: searchStart..<text.endIndex
          ) {
      let tail = String(text[key.lowerBound...].prefix(4000))
      if let uri = uriValue(in: tail) { return uri }
      searchStart = key.upperBound
    }
    return nil
  }

  private static func uriValue(in body: String) -> String? {
    guard let key = body.range(of: "\"uri\"") else { return nil }
    guard let colon = body.range(
      of: ":",
      range: key.upperBound..<body.endIndex
    ) else { return nil }
    guard let open = body.range(
      of: "\"",
      range: colon.upperBound..<body.endIndex
    ) else { return nil }
    guard let close = body.range(
      of: "\"",
      range: open.upperBound..<body.endIndex
    ) else { return nil }
    let uri = unescape(String(body[open.upperBound..<close.lowerBound]))
    guard !uri.isEmpty, !uri.contains(" ") else { return nil }
    return uri
  }

  /// JSON 里的 `\/`、`\u002F`、`\u0026` 都要还原，否则地址是坏的。
  static func unescape(_ input: String) -> String {
    if !input.contains("\\") {
      return input
    }
    var output = ""
    var index = input.startIndex
    while index < input.endIndex {
      let char = input[index]
      if char == "\\",
         let next = input.index(index, offsetBy: 1, limitedBy: input.endIndex),
         next < input.endIndex {
        if input[next] == "/" {
          output.append("/")
          index = input.index(after: next)
          continue
        }
        if input[next] == "u",
           let end = input.index(index, offsetBy: 6, limitedBy: input.endIndex) {
          let hex = String(input[input.index(index, offsetBy: 2)..<end])
          if hex.count == 4,
             let code = UInt32(hex, radix: 16),
             let scalar = Unicode.Scalar(code) {
            output.append(Character(scalar))
            index = end
            continue
          }
        }
      }
      output.append(char)
      index = input.index(after: index)
    }
    return output
  }
}

/// 从视频页里取评论。
///
/// 和 `ShortVideoPlayResolver` 一样开离屏 WKWebView，并强制复用
/// `WKWebsiteDataStore.default()`：评论接口要看登录态，必须和网页抓取页、
/// 登录页共用同一罐 cookie。页面脚本在 document start 注入，包住 fetch/XHR，
/// 只回传评论类响应。
///
/// 评论面板是懒加载的：轮询里会反复尝试多种评论入口选择器，点开后滚动
/// 评论容器 2-3 次触发分页；页面迟迟不出接口时，再用带 cookie 的
/// URLSession 直接探一次评论 API，最后才读 DOM 兜底。总窗口约 20 秒。
final class ShortVideoCommentResolver: NSObject, WKScriptMessageHandler,
  WKNavigationDelegate {

  private static let handlerName = "shortvideo_comments"
  private static let mobileUA =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) "
    + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
    + "Version/15.0 Mobile/15E148 Safari/604.1"

  private let videoId: String
  private let platform: String
  private let userAgent: String
  private let limit: Int
  /// 评论列表；为空时 reason 区分 login / blocked / network / empty。
  private let completion: ([[String: Any]], String) -> Void

  private var webView: WKWebView?
  private var timer: Timer?
  private var ticks = 0
  private var candidate = 0
  private var finished = false
  private var networkError = false
  private var pageLoaded = false
  private var loginDetected = false
  private var blockedDetected = false
  private var emptyConfirmed = false
  private var probeStarted = false
  private var collected: [[String: Any]] = []
  private var seen: Set<String> = []
  /// 评论脚本回传文本的解析队列（串行）：主线程只负责 append 与状态位，
  /// 逐字符扫描整段文本（CFString）放到这里，避免 20 秒窗口内反复堵主线程。
  private let parseQueue = DispatchQueue(
    label: "pili.shortvideo.comments.parse",
    qos: .userInitiated
  )

  init(
    videoId: String,
    platform: String,
    userAgent: String,
    limit: Int,
    completion: @escaping ([[String: Any]], String) -> Void
  ) {
    self.videoId = videoId
    self.platform = platform
    self.userAgent = userAgent
    self.limit = limit
    self.completion = completion
    super.init()
  }

  func start() {
    let config = WKWebViewConfiguration()
    // 必须和网页抓取页共用 Default 数据仓，登录 cookie 才会带进评论页。
    // 换成 nonPersistent 时页面就是未登录视角，评论区基本都加载不出来。
    config.websiteDataStore = .default()
    config.defaultWebpagePreferences.preferredContentMode =
      platform == "douyin" ? .mobile : .desktop
    let controller = WKUserContentController()
    controller.add(self, name: ShortVideoCommentResolver.handlerName)
    controller.addUserScript(
      WKUserScript(
        source: ShortVideoCommentResolver.hookScript,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
      )
    )
    config.userContentController = controller
    let web = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 390, height: 844),
      configuration: config
    )
    web.customUserAgent = effectiveUserAgent()
    web.navigationDelegate = self
    webView = web
    load(candidate: 0)
    let ticker = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
      self?.poll()
    }
    RunLoop.main.add(ticker, forMode: .common)
    timer = ticker
  }

  private func pages() -> [String] {
    if platform == "douyin" {
      return [
        "https://www.douyin.com/video/\(videoId)",
        "https://www.iesdouyin.com/share/video/\(videoId)/",
        "https://m.douyin.com/share/video/\(videoId)",
      ]
    }
    return [
      "https://www.tiktok.com/embed/v2/\(videoId)",
      "https://www.tiktok.com/@i/video/\(videoId)",
      "https://m.tiktok.com/v/\(videoId).html",
    ]
  }

  private func effectiveUserAgent() -> String {
    if platform == "douyin" {
      if userAgent.contains("Mobile") || userAgent.contains("Android") {
        return userAgent
      }
      return ShortVideoCommentResolver.mobileUA
    }
    if !userAgent.isEmpty { return userAgent }
    return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
      + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
      + "Version/17.4 Safari/605.1.15"
  }

  private func load(candidate index: Int) {
    guard !finished, let web = webView else { return }
    let list = pages()
    guard index >= 0, index < list.count, let url = URL(string: list[index])
    else { return }
    pageLoaded = false
    networkError = false
    probeStarted = false
    var request = URLRequest(url: url)
    request.setValue(effectiveUserAgent(), forHTTPHeaderField: "User-Agent")
    let referer = platform == "douyin"
      ? "https://www.douyin.com/"
      : "https://www.tiktok.com/"
    request.setValue(referer, forHTTPHeaderField: "Referer")
    request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
    web.load(request)
  }

  /// 页面自己的评论请求可能因为滚动/点击没触发而完全不来。这里用页面同一罐
  /// cookie 直接探一次公开评论接口，拿到了就照样交给统一的解析器。
  private func probeCommentsAPI() {
    for text in apiProbeURLs() {
      guard let url = URL(string: text) else { continue }
      var request = URLRequest(url: url)
      request.timeoutInterval = 8
      request.setValue(effectiveUserAgent(), forHTTPHeaderField: "User-Agent")
      request.setValue(
        platform == "douyin" ? "https://www.douyin.com/" : "https://www.tiktok.com/",
        forHTTPHeaderField: "Referer"
      )
      request.setValue(
        "application/json, text/plain, */*",
        forHTTPHeaderField: "Accept"
      )
      WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
        [weak self] cookies in
        guard let self = self, !self.finished else { return }
        let domain = self.platform == "douyin" ? "douyin.com" : "tiktok.com"
        let picked = cookies.filter { $0.domain.contains(domain) }
        var req = request
        if let cookie = HTTPCookie.requestHeaderFields(with: picked)["Cookie"],
           !cookie.isEmpty {
          req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
          guard let self = self, !self.finished, error == nil,
                let data = data, data.count > 8, data.count < 4_000_000,
                let body = String(data: data, encoding: .utf8),
                ShortVideoCommentResolver.containsCommentList(body) else {
            return
          }
          DispatchQueue.main.async {
            guard !self.finished else { return }
            self.consume(body, trustedEmpty: true)
          }
        }.resume()
      }
    }
  }

  private func apiProbeURLs() -> [String] {
    if platform == "douyin" {
      return [
        "https://www.iesdouyin.com/web/api/v2/comment/list/"
          + "?aweme_id=\(videoId)&cursor=0&count=20&aid=1128",
        "https://www.douyin.com/aweme/v1/web/comment/list/"
          + "?aweme_id=\(videoId)&cursor=0&count=20&aid=6383"
          + "&device_platform=webapp&version_code=170400",
      ]
    }
    return [
      "https://www.tiktok.com/api/comment/list/"
        + "?aweme_id=\(videoId)&count=20&cursor=0&aid=1988",
    ]
  }

  private func poll() {
    guard !finished, let web = webView else { return }
    ticks += 1
    // 已经明确判定为登录墙 / 风控（页面自己报了 blocked，或抓到验证码/访问频繁文案）
    // 时不再空等满 20 秒：立刻给结论。144 diag 里抖音评论正是「blocked 干等 20s」，
    // 面板在骨架屏上白等 20 秒才显示失败。有评论可取的路径（TikTok）不受影响。
    if ticks >= 3, blockedDetected || loginDetected {
      finish(reason: failureReason())
      return
    }
    // 评论面板要等页面渲染、点击、分页，12 秒经常不够；放宽到约 20 秒。
    if ticks >= 20 {
      finish(reason: collected.isEmpty ? failureReason() : "")
      return
    }
    // 桌面页被登录墙 / 风控挡住时，第 8、15 秒换候选页再试：
    // 抖音 www → iesdouyin/share → m.douyin/share；TikTok embed → 主页 → 移动版。
    if collected.isEmpty, ticks == 8 || ticks == 15 {
      let next = candidate + 1
      if next < pages().count {
        candidate = next
        load(candidate: candidate)
        return
      }
    }
    if !probeStarted, pageLoaded, ticks >= 2 {
      probeStarted = true
      probeCommentsAPI()
    }
    // 接口 hook 到第 8 拍仍未收到任何评论：允许 DOM 兜底（只此一次置位，
    // 之后 pollScript 才会读 DOM，且不参与 limit 早退，见 consume）。
    if collected.isEmpty, ticks == 12 {
      web.evaluateJavaScript("window.__piliCommentDomFallback = true;")
    }
    if ticks % 2 == 0 {
      web.evaluateJavaScript(ShortVideoCommentResolver.statusScript) {
        [weak self] value, _ in
        guard let self = self, !self.finished else { return }
        guard let state = value as? String else { return }
        if state == "login" { self.loginDetected = true }
        if state == "blocked" { self.blockedDetected = true }
        if state == "empty" { self.emptyConfirmed = true }
      }
    }
    web.evaluateJavaScript(ShortVideoCommentResolver.pollScript) {
      [weak self] value, _ in
      guard let self = self, !self.finished else { return }
      guard let text = value as? String, !text.isEmpty else { return }
      self.consume(text)
    }
  }

  private func consume(_ text: String, trustedEmpty: Bool = false) {
    if finished { return }
    let limit = self.limit
    // 071943 的 main-stall/main-stack 坐实：这里原来在**主线程**对脚本回传的
    // 整段文本做 containsCommentList / parse（正则 + 逐字符扫描，CFString
    // 打满主线程），一次评论抓取要跑 20~26 秒、每拍都扫一遍，累计堵了 29 秒。
    // 解析挪到串行后台队列，主线程只做 append 与状态位回写。
    parseQueue.async { [weak self] in
      guard let self = self, !self.finished else { return }
      PipTrace.setPhase("comment-parse")
      let isDom = text.contains("\"dom\":true")
      let hasCommentList = ShortVideoCommentResolver.containsCommentList(text)
      let parsed = ShortVideoCommentResolver.parse(text: text, limit: limit)
      let lower = text.lowercased()
      let blocked = lower.contains("captcha")
        || lower.contains("verify-center")
        || lower.contains("verify_center")
        || lower.contains("安全验证")
        || lower.contains("访问过于频繁")
        || lower.contains("访问频繁")
      let login = lower.contains("passport") || lower.contains("login")
        || lower.contains("登录")
      PipTrace.setPhase("idle")
      DispatchQueue.main.async {
        guard !self.finished else { return }
        self.apply(
          parsed,
          isDom: isDom,
          hasCommentList: hasCommentList,
          trustedEmpty: trustedEmpty,
          blocked: blocked,
          login: login
        )
      }
    }
  }

  /// 只在主线程调用：消费后台解析出来的这一拍结果。
  private func apply(
    _ parsed: [[String: Any]],
    isDom: Bool,
    hasCommentList: Bool,
    trustedEmpty: Bool,
    blocked: Bool,
    login: Bool
  ) {
    // pollScript 的 DOM 兜底结果带 `dom: true` 标记：只允许在接口一条都没
    // 收到时采用，且绝不因凑够 limit 提前结束（避免把 DOM 的兜底行混进
    // 接口结果、或提前关掉 20 秒窗口）。
    if isDom, !collected.isEmpty { return }
    if parsed.isEmpty {
      if blocked { blockedDetected = true }
      if login { loginDetected = true }
      // 只有主动探到的评论接口空数组才算「确认无评论」；页面详情 JSON 里
      // 也可能带空的 comments 字段，不能据此误报「暂无评论」。
      if hasCommentList, trustedEmpty { emptyConfirmed = true }
      return
    }
    for item in parsed {
      guard collected.count < limit else { break }
      let author = item["author"] as? String ?? ""
      let body = item["text"] as? String ?? ""
      let time = item["time"] as? Int ?? 0
      let id = item["id"] as? String ?? ""
      let key = id.isEmpty ? "\(author)|\(body)|\(time)" : "cid:\(id)"
      if seen.insert(key).inserted {
        collected.append(item)
      }
    }
    if hasCommentList, !isDom { emptyConfirmed = false }
    // DOM 兜底不参与「凑够即结束」，让 20 秒窗口跑满再收尾。
    if !isDom, collected.count >= limit {
      finish(reason: "")
    }
  }

  private func failureReason() -> String {
    if loginDetected { return "login" }
    if blockedDetected { return "blocked" }
    if !pageLoaded { return networkError ? "network" : "blocked" }
    if emptyConfirmed { return "empty" }
    // 页面打开了却始终没等到评论接口，也没有明确的「暂无评论」文案：
    // 按风控/登录墙处理，比误报「暂无评论」更有用。
    return "blocked"
  }

  private func finish(reason: String) {
    if finished { return }
    finished = true
    timer?.invalidate()
    timer = nil
    webView?.stopLoading()
    webView?.navigationDelegate = nil
    webView?.configuration.userContentController
      .removeScriptMessageHandler(forName: ShortVideoCommentResolver.handlerName)
    webView = nil
    let comments = collected
    let detail = comments.isEmpty ? (reason.isEmpty ? "blocked" : reason) : ""
    let done = completion
    DispatchQueue.main.async {
      done(comments, detail)
    }
  }

  // MARK: - WKNavigationDelegate

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard !finished else { return }
    pageLoaded = true
    webView.evaluateJavaScript(
      "(function () { return (location.href || '') + '\\n' "
        + "+ (document.title || '') + '\\n' "
        + "+ ((document.body && document.body.innerText) || '').slice(0, 3000); })()"
    ) { [weak self] value, _ in
      guard let self = self, !self.finished else { return }
      guard let text = value as? String else { return }
      let lower = text.lowercased()
      if lower.contains("login") || lower.contains("passport")
        || lower.contains("signin") || lower.contains("登录后")
        || lower.contains("请先登录") {
        self.loginDetected = true
      }
      if lower.contains("captcha") || lower.contains("verify-center")
        || lower.contains("访问过于频繁") || lower.contains("安全验证") {
        self.blockedDetected = true
      }
    }
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    handleNavigationFailure()
  }

  func webView(
    _ webView: WKWebView,
    didFail navigation: WKNavigation!,
    withError error: Error
  ) {
    handleNavigationFailure()
  }

  private func handleNavigationFailure() {
    guard !finished else { return }
    networkError = true
    if candidate + 1 < pages().count, ticks < 15 {
      candidate += 1
      load(candidate: candidate)
    }
  }

  // MARK: - WKScriptMessageHandler

  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    guard !finished, message.name == ShortVideoCommentResolver.handlerName else {
      return
    }
    if let body = message.body as? [String: Any],
       let text = body["body"] as? String {
      consume(text)
    } else if let text = message.body as? String {
      consume(text)
    }
  }

  // MARK: - 页面脚本

  /// 只回传评论接口的响应体，避免把整页收藏 JSON 都塞进通道。
  private static let hookScript = #"""
  (function () {
    if (window.__piliCommentHook) { return; }
    window.__piliCommentHook = true;
    var HANDLER = 'shortvideo_comments';
    function interesting(url, text) {
      if (!text || text.length < 12) { return false; }
      var marker = text.indexOf('"comments"') >= 0
        || text.indexOf('"comment_list"') >= 0
        || text.indexOf('"commentList"') >= 0;
      if (!marker) { return false; }
      var u = String(url || '').toLowerCase();
      if (u && u.indexOf('comment') < 0 && u.indexOf('reply') < 0) {
        // 收藏/详情 JSON 里也可能夹着空的 comments 字段，只认评论接口，
        // 或至少带有评论条目特征字段的响应体。
        return text.indexOf('"digg_count"') >= 0
          || text.indexOf('"create_time"') >= 0;
      }
      return true;
    }
    function post(url, text) {
      try {
        if (!interesting(url, text)) { return; }
        window.webkit.messageHandlers[HANDLER].postMessage({
          url: String(url || ''),
          body: text
        });
      } catch (e) {}
    }
    var originalFetch = window.fetch;
    if (originalFetch) {
      window.fetch = function () {
        var args = arguments;
        var url = '';
        try { url = (args[0] && args[0].url) ? args[0].url : args[0]; } catch (e) {}
        var promise = originalFetch.apply(this, args);
        try {
          promise.then(function (response) {
            try {
              response.clone().text().then(function (text) {
                post(url, text);
              }).catch(function () {});
            } catch (e) {}
          }).catch(function () {});
        } catch (e) {}
        return promise;
      };
    }
    var open = XMLHttpRequest.prototype.open;
    var send = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (method, url) {
      this.__piliCommentURL = url;
      return open.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function () {
      var xhr = this;
      try {
        xhr.addEventListener('load', function () {
          try {
            var type = xhr.responseType;
            var text = '';
            if (type === '' || type === 'text') {
              text = xhr.responseText || '';
            } else if (type === 'json' && xhr.response) {
              text = JSON.stringify(xhr.response);
            }
            if (!text && typeof xhr.response === 'string') {
              text = xhr.response;
            }
            post(xhr.__piliCommentURL, text);
          } catch (e) {}
        });
      } catch (e) {}
      return send.apply(this, arguments);
    };
  })();
  """#

  /// 登录墙 / 风控 / 明确空态的信号，供 Swift 区分失败原因。
  private static let statusScript = #"""
  (function () {
    try {
      var body = document.body ? (document.body.innerText || '') : '';
      var text = ((location.href || '') + ' '
        + (document.title || '') + ' ' + body).toLowerCase();
      if (/登录后|请先登录|扫码登录|立即登录|log ?in to|sign ?in to/
        .test(text)) { return 'login'; }
      if (/captcha|verify-center|verify_center|安全验证|访问过于频繁|访问频繁|机器人验证/
        .test(text)) { return 'blocked'; }
      if (/暂无评论|还没有评论|还没有人评论|暂时没有评论|快来评论|抢首评|be the first to comment|no comments yet/
        .test(text)) { return 'empty'; }
    } catch (e) {}
    return '';
  })()
  """#

  /// 点开评论入口、滚动评论容器触发分页，然后优先读接口已抓到的内容；
  /// 接口始终没触发时才读 DOM 兜底。
  private static let pollScript = #"""
  (function () {
    function visible(el) {
      try {
        if (!el || !el.getBoundingClientRect) { return false; }
        var r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      } catch (e) { return false; }
    }
    try {
      if (!window.__piliCommentClicked) {
        var selectors = [
          '[data-e2e="comment-icon"]',
          '[data-e2e="comment-count"]',
          '[data-e2e="feed-comment-icon"]',
          '[data-e2e="video-comment-icon"]',
          '[data-e2e="comment"]',
          '[aria-label*="评论"]',
          '[aria-label*="Comment"]',
          '[class*="comment-icon"]'
        ];
        for (var s = 0; s < selectors.length; s++) {
          var trigger = document.querySelector(selectors[s]);
          if (trigger && visible(trigger)) {
            trigger.click();
            window.__piliCommentClicked = true;
            return '';
          }
        }
        var nodes = document.querySelectorAll(
          'button, [role="button"], a, span, div'
        );
        var checked = 0;
        for (var i = 0; i < nodes.length && checked < 800; i++) {
          var raw = (nodes[i].innerText || '').trim();
          if (!raw || raw.length > 12) { continue; }
          checked++;
          if (raw === '评论' || raw === '查看评论' || raw === '全部评论'
            || raw === '评论 '
            || (raw.indexOf('评论') === 0 && raw.length <= 6)) {
            if (visible(nodes[i])) {
              nodes[i].click();
              window.__piliCommentClicked = true;
              return '';
            }
          }
        }
      }
    } catch (e) {}
    try {
      if (window.__piliCommentClicked) {
        var step = window.__piliCommentScrollStep || 0;
        var now = Date.now();
        if (step < 3 && now - (window.__piliCommentScrollAt || 0) > 1100) {
          var target = null;
          var list = document.querySelectorAll(
            '[class*="comment"] , [data-e2e*="comment"], div, section'
          );
          for (var j = 0; j < list.length && j < 1200; j++) {
            var el = list[j];
            if (el.scrollHeight > el.clientHeight + 100
              && el.clientHeight > 120) {
              target = el;
              break;
            }
          }
          if (!target) {
            target = document.scrollingElement || document.body;
          }
          if (target) {
            target.scrollTop = target.scrollTop
              + Math.max(260, target.clientHeight * 0.85);
            try {
              window.scrollBy(0, Math.max(220, window.innerHeight * 0.6));
            } catch (e) {}
            window.__piliCommentScrollStep = step + 1;
            window.__piliCommentScrollAt = now;
          }
        }
      }
    } catch (e) {}
    // DOM 兜底只在接口 hook 一条都没收到时启用（Swift 在 12 秒时且
    // collected 为空时置 __piliCommentDomFallback）。否则会和接口结果
    // 混在一起，产生「匿名用户」重复行并提前触发 limit。
    try {
      if (window.__piliCommentDomFallback) {
        var nodes = document.querySelectorAll(
          '[data-e2e="comment-item"], [data-e2e="comment-level-1"], '
          + '[class*="comment-item"]'
        );
        if (nodes.length) {
          var out = [];
          for (var i = 0; i < nodes.length && out.length < 60; i++) {
            var node = nodes[i];
            var nick = '';
            var likes = 0;
            var body = '';
            var avatar = '';
            try {
              var n = node.querySelector(
                '[data-e2e*="username"], [class*="username"], '
                + '[class*="nickname"], [class*="user-name"]'
              );
              if (n) { nick = (n.innerText || '').trim(); }
              var img = node.querySelector('img');
              if (img) { avatar = img.currentSrc || img.src || ''; }
              var l = node.querySelector(
                '[data-e2e*="like"],[class*="like-count"],[class*="likeCount"]'
              );
              if (l) {
                var m = (l.innerText || '').match(/\d+/);
                if (m) { likes = parseInt(m[0], 10) || 0; }
              }
              var c = node.querySelector(
                '[data-e2e="comment-level-1"], [class*="comment-content"], '
                + '[class*="content"]'
              );
              body = ((c ? c.innerText : node.innerText) || '').trim();
              if (nick && body.indexOf(nick) === 0) {
                body = body.substring(nick.length).trim();
              }
            } catch (e) {
              body = (node.innerText || '').trim();
            }
            if (body) {
              out.push({
                author: nick,
                text: body,
                likes: likes,
                time: 0,
                avatar: avatar
              });
            }
          }
          if (out.length) {
            return JSON.stringify({ comments: out, dom: true });
          }
        }
      }
    } catch (e) {}
    try {
      if (!window.__piliCommentRehydrationChecked) {
        window.__piliCommentRehydrationChecked = true;
        var ids = [
          '__UNIVERSAL_DATA_FOR_REHYDRATION__',
          '__NEXT_DATA__',
          '__INITIAL_STATE__'
        ];
        for (var k = 0; k < ids.length; k++) {
          var el = document.getElementById(ids[k]);
          var data = el && el.textContent ? el.textContent : '';
          if (data.length > 100 && data.length < 8000000
            && (data.indexOf('"comments"') >= 0
              || data.indexOf('"comment_list"') >= 0
              || data.indexOf('"commentList"') >= 0)) {
            return data;
          }
        }
      }
    } catch (e) {}
    return '';
  })()
  """#

  // MARK: - 解析

  private static func parse(text: String, limit: Int) -> [[String: Any]] {
    guard text.count > 40,
          let data = text.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data)
    else { return [] }
    var out: [[String: Any]] = []
    var seen: Set<String> = []
    walk(root, depth: 0, limit: limit, out: &out, seen: &seen)
    return out
  }

  private static func walk(
    _ node: Any,
    depth: Int,
    limit: Int,
    out: inout [[String: Any]],
    seen: inout Set<String>
  ) {
    if depth > 12 || out.count >= limit { return }
    if let dict = node as? [String: Any] {
      if let list = dict["comments"] as? [Any]
        ?? dict["comment_list"] as? [Any]
        ?? dict["commentList"] as? [Any] {
        for raw in list {
          guard out.count < limit else { return }
          guard let item = raw as? [String: Any],
                let comment = makeComment(item) else { continue }
          let author = comment["author"] as? String ?? ""
          let body = comment["text"] as? String ?? ""
          let time = comment["time"] as? Int ?? 0
          let id = comment["id"] as? String ?? ""
          let key = id.isEmpty ? "\(author)|\(body)|\(time)" : "cid:\(id)"
          if seen.insert(key).inserted {
            out.append(comment)
          }
        }
      }
      for (key, value) in dict {
        if key == "comments" || key == "comment_list" || key == "commentList" {
          continue
        }
        if value is [String: Any] || value is [Any] {
          walk(value, depth: depth + 1, limit: limit, out: &out, seen: &seen)
        }
      }
    } else if let list = node as? [Any] {
      for value in list where value is [String: Any] || value is [Any] {
        walk(value, depth: depth + 1, limit: limit, out: &out, seen: &seen)
      }
    }
  }

  private static func makeComment(_ item: [String: Any]) -> [String: Any]? {
    guard let text = stringValue(item["text"]) ?? stringValue(item["content"]),
          !text.isEmpty, text.count <= 2000
    else { return nil }
    let user = item["user"] as? [String: Any]
    let author = stringValue(user?["nickname"])
      ?? stringValue(user?["unique_id"])
      ?? stringValue(user?["name"])
      ?? stringValue(item["author"])
      ?? ""
    let avatar = avatarURL(user) ?? ""
    let likes = intValue(item["digg_count"])
      ?? intValue(item["like_count"])
      ?? intValue(item["likes"])
      ?? 0
    var time = intValue(item["create_time"])
      ?? intValue(item["createTime"])
      ?? 0
    if time > 10_000_000_000 { time /= 1000 }
    let id = stringValue(item["cid"])
      ?? stringValue(item["comment_id"])
      ?? stringValue(item["id"])
      ?? ""
    return [
      "id": id,
      "author": author,
      "text": text,
      "likes": likes,
      "time": time,
      "avatar": avatar,
    ]
  }

  /// `avatar_thumb.url_list[0]` 是抖音/TikTok 评论接口的通用结构；
  /// 有些版本直接给字符串或 `url`，这里一起兼容。
  private static func avatarURL(_ user: [String: Any]?) -> String? {
    guard let user = user else { return nil }
    let keys = [
      "avatar_thumb", "avatar_medium", "avatar_larger",
      "avatarThumb", "avatarMedium", "avatarLarger",
    ]
    for key in keys {
      if let dict = user[key] as? [String: Any] {
        for listKey in ["url_list", "urlList"] {
          if let list = dict[listKey] as? [String],
             let first = list.first(where: { !$0.isEmpty }) {
            return first
          }
        }
        if let url = stringValue(dict["url"]), url.hasPrefix("http") {
          return url
        }
      }
      if let text = stringValue(user[key]), text.hasPrefix("http") {
        return text
      }
    }
    return nil
  }

  private static func containsCommentList(_ text: String) -> Bool {
    text.contains("\"comments\"")
      || text.contains("\"comment_list\"")
      || text.contains("\"commentList\"")
  }

  private static func stringValue(_ value: Any?) -> String? {
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
  }

  private static func intValue(_ value: Any?) -> Int? {
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text) }
    return nil
  }
}
