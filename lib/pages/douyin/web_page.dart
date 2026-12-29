// language: Dart, file: lib/pages/douyin/web_page.dart
//
// Android 侧的「打开网页 / 抓取」兜底页面。
//
// 背景：iOS 的 shortvideo_web 是原生 WKWebView 实现（ShortVideoNative.swift，
// 1200+ 行，含网页登录、收藏抓取、直链重解析、原生下载、cookie 桥）。Android
// 侧这个通道**一行实现都没有**，所以 open / resolvePlayUrl / download / start
// 全部抛 MissingPluginException——用户看到的就是「打开网页失败」「不能播也不能
// 缓存」，连登录 TikTok 的机会都没有。
//
// 与其在 Kotlin 里从零重写那 1200 行，这里用 flutter_inappwebview（项目已有
// 依赖，Android 侧 GeneratedPluginRegistrant 已注册）在 Dart 层做同一条链路：
//   1. 打开网页让用户登录（cookie 落进 WebView 的 CookieManager）
//   2. 从 CookieManager 取 cookie，交给 Dart 播放/缓存链路
//   3. 页面里挂 hook 脚本，抓到带 aweme_list / itemList 的响应就回传解析
//
// 这样不需要新增原生代码，Android 也能走「登录 → 拿 cookie → 解析 → 播放/缓存」。

import 'dart:async';
import 'dart:collection' show UnmodifiableListView;
import 'dart:convert';

import 'package:PiliPlus/pages/douyin/diag_probe.dart';
import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/web.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as web;
import 'package:get/get.dart';

/// 从 WebView 的 CookieManager 里读某个域名下的 cookie，拼成 Cookie 头。
///
/// 这是 Android 侧最关键的桥：iOS 靠原生 WKWebsiteDataStore 取，Android 靠
/// flutter_inappwebview 的 CookieManager。两边拿到的都是同一份网页登录态。
Future<String> cookieHeaderFor(String domain) async {
  try {
    final manager = web.CookieManager.instance();
    final urls = <String>[
      'https://www.tiktok.com',
      'https://www.douyin.com',
      'https://$domain',
    ];
    final seen = <String>{};
    final parts = <String>[];
    for (final url in urls) {
      final list = await manager.getCookies(url: web.WebUri(url));
      for (final c in list) {
        if (c.name.isEmpty) continue;
        if (!seen.add(c.name)) continue;
        parts.add('${c.name}=${c.value}');
      }
    }
    return parts.join('; ');
  } catch (_) {
    return '';
  }
}

/// 只读**单个平台域名**下的 cookie（不把 tiktok/douyin 混在一起判登录）。
Future<String> _cookieHeaderForHost(String domain) async {
  try {
    final manager = web.CookieManager.instance();
    final seen = <String>{};
    final parts = <String>[];
    for (final host in ['https://www.$domain', 'https://$domain']) {
      final list = await manager.getCookies(url: web.WebUri(host));
      for (final c in list) {
        if (c.name.isEmpty) continue;
        if (!seen.add(c.name)) continue;
        parts.add('${c.name}=${c.value}');
      }
    }
    return parts.join('; ');
  } catch (_) {
    return '';
  }
}

/// 是否真的登录了：只认会话 cookie（与 iOS `ShortVideoCookies.sessionNames` 一致）。
///
/// 2026-12-30 BUG-239-01：抖音/TikTok 未登录也会下发 ttwid 等匿名 cookie，
/// 以前用 `cookieLen > 0` 判登录 → 未登录被当成已登录，直连同步 45 秒后误报
/// 「已登录但收藏接口没有返回条目」。现在只有出现非空会话 cookie 才算已登录。
bool hasSessionCookie(String cookieHeader) {
  if (cookieHeader.isEmpty) return false;
  for (final pair in cookieHeader.split(';')) {
    final idx = pair.indexOf('=');
    if (idx <= 0) continue;
    final name = pair.substring(0, idx).trim();
    final value = pair.substring(idx + 1).trim();
    if (value.isEmpty) continue;
    if (const {'sessionid', 'sessionid_ss', 'sid_tt'}.contains(name)) {
      return true;
    }
  }
  return false;
}

/// 把 cookie 写回 CookieManager（登录态在 App 内其它 WebView 之间共享）。
Future<void> setCookieHeader(String domain, String cookie) async {  if (cookie.isEmpty) return;
  try {
    final manager = web.CookieManager.instance();
    for (final pair in cookie.split(';')) {
      final idx = pair.indexOf('=');
      if (idx <= 0) continue;
      final name = pair.substring(0, idx).trim();
      final value = pair.substring(idx + 1).trim();
      if (name.isEmpty) continue;
      await manager.setCookie(
        url: web.WebUri('https://$domain'),
        name: name,
        value: value,
        path: '/',
        domain: domain,
      );
    }
  } catch (_) {}
}

/// 「打开网页 / 抓取」在 Android 上的实现：内嵌 WebView，可登录、可抓包。
///
/// 抓到带平台特征字段的响应就回传给 [ShortVideoWeb.ingestCapturedBody]，
/// 复用与 iOS 完全相同的解析器——这样两端的收藏数据是同构的。
abstract final class DouyinWebPage {
  /// 用 GetX 的 context 推页：调用点都在页面里，能拿到 context。
  static Future<void> open(
    ShortVideoPlatform platform, {
    int knownCount = 0,
    bool loginFirst = false,
    bool autoStart = false,
  }) async {
    final context = Get.context;
    if (context == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _ShortVideoWebView(
          platform: platform,
          knownCount: knownCount,
          loginFirst: loginFirst,
          autoStart: autoStart,
        ),
      ),
    );
  }
}

class _ShortVideoWebView extends StatefulWidget {
  const _ShortVideoWebView({
    required this.platform,
    required this.knownCount,
    required this.loginFirst,
    this.autoStart = false,
  });

  final ShortVideoPlatform platform;
  final int knownCount;
  final bool loginFirst;

  /// 「直连同步（只拉新增）」：进页后自动走收藏页 + 抓取，并给出明确收尾。
  final bool autoStart;

  @override
  State<_ShortVideoWebView> createState() => _ShortVideoWebViewState();
}

class _ShortVideoWebViewState extends State<_ShortVideoWebView> {
  bool _loading = true;
  int _captured = 0;

  /// 自动滚动驱动状态。
  ///
  /// 2026-12-16 用户实测：抓取要手动「滚到底」才触发收藏夹分页，抓不全还得人一直滑。
  /// 这里在落到收藏夹页后自动按节奏滚动，直到接口不再产新条目 / 达上限。
  /// 守 6S 低性能：每次只滚一屏多一点、间隔带抖动，绝不猛刷。
  web.InAppWebViewController? _controller;
  Timer? _scrollTimer;
  /// 收藏 tab 探针（对齐 iOS 原生的 favProbe）：每 5 秒采样一次页面状态，
  /// 让一份诊断就能定「没收藏 tab / 点不中 / 抓到请求没入库」三条分支。
  Timer? _favProbeTimer;
  int _favProbeTicks = 0;
  final Stopwatch _scrollWatch = Stopwatch();
  int _scrollSteps = 0;
  int _idleTicks = 0;
  int _lastIngestCount = 0;
  bool _autoScrollRunning = false;
  int _totalParsed = 0;
  int _totalSkipped = 0;
  String _summary = '';

  /// 直连同步收尾：必须给出「新增 N 条」或失败原因，不能一直停在抓取中。
  Timer? _loadTimeout;
  Timer? _directWatch;
  bool _directDone = false;
  int _lastDirectCount = 0;
  int _lastDirectAtMs = 0;
  int _loggedInAtMs = 0;
  /// 自动跳收藏页次数（最多 2 次，防止登录页 ↔ @me 来回跳）。
  int _favoritesNavCount = 0;
  final Stopwatch _directSw = Stopwatch();

  static const int _maxScrollSteps = 90;
  static const Duration _maxScrollTime = Duration(seconds: 210);
  static const int _idleTicksToStop = 8;

  @override
  void initState() {
    super.initState();
    // 页面加载兜底：20 秒还没 onLoadStop 就收起转圈，别让用户对着转圈干等。
    _loadTimeout = Timer(const Duration(seconds: 20), () {
      if (mounted && _loading) setState(() => _loading = false);
    });
    if (widget.autoStart) _startDirectWatch();
  }

  /// 直连同步的收尾判定（安卓没有原生通道，只能由页面自己判）：
  /// 有新增后 12 秒不再涨 = 完成；45 秒一条都没抓到 = 失败；180 秒硬超时。
  void _startDirectWatch() {
    _directDone = false;
    _lastDirectCount = 0;
    _lastDirectAtMs = 0;
    _loggedInAtMs = 0;
    _directSw
      ..reset()
      ..start();
    ShortVideoWeb.onStatus?.call('直连同步：正在打开收藏页…');
    _directWatch?.cancel();
    _directWatch = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_directDone) return;
      final elapsed = _directSw.elapsedMilliseconds;
      if (_captured != _lastDirectCount) {
        _lastDirectCount = _captured;
        _lastDirectAtMs = elapsed;
        final msg = '直连同步：已新增 $_captured 条…';
        ShortVideoWeb.onStatus?.call(msg);
        if (mounted) setState(() => _summary = msg);
      }
      final idle = elapsed - _lastDirectAtMs;
      if (_captured > 0 && idle >= 12000) {
        _finishDirect('没有新条目');
      } else if (_captured == 0 &&
          _loggedInAtMs > 0 &&
          elapsed - _loggedInAtMs >= 45000) {
        _finishDirect('没抓到收藏数据（已登录但收藏接口没有返回条目）');
      } else if (elapsed >= 180000) {
        _finishDirect(_loggedInAtMs == 0 ? '未登录，超时退出' : '超时');
      }
    });
  }

  void _finishDirect(String reason) {
    if (_directDone) return;
    _directDone = true;
    _directWatch?.cancel();
    _directWatch = null;
    _favProbeTimer?.cancel();
    _favProbeTimer = null;
    final ok = _captured > 0;
    final msg = ok
        ? '直连同步完成：新增 $_captured 条（$reason）'
        : '直连同步失败：$reason';
    DiagProbe.event('direct-sync-done', <String, Object?>{
      'platform': widget.platform.id,
      'ok': ok,
      'added': _captured,
      'reason': reason,
      'elapsedMs': _directSw.elapsedMilliseconds,
    });
    ShortVideoWeb.onStatus?.call(msg);
    if (mounted) setState(() => _summary = msg);
  }

  void _startAutoScroll() {
    if (_autoScrollRunning || _controller == null) return;
    _autoScrollRunning = true;
    _scrollWatch
      ..reset()
      ..start();
    _scrollSteps = 0;
    _idleTicks = 0;
    _lastIngestCount = _captured;
    // 每次抓取重新累计（入库/跳过/被拒），结束时报「解析 N / 入库 M / 跳过原因」。
    ShortVideoWeb.resetIngestTotals();
    _scrollTimer?.cancel();
    _scrollTimer = Timer.periodic(const Duration(milliseconds: 1400), (
      timer,
    ) async {
      final c = _controller;
      if (c == null) {
        timer.cancel();
        return;
      }
      if (_scrollSteps >= _maxScrollSteps ||
          _scrollWatch.elapsed > _maxScrollTime) {
        _stopAutoScroll('达到上限');
        return;
      }
      if (_captured == _lastIngestCount) {
        _idleTicks++;
      } else {
        _idleTicks = 0;
        _lastIngestCount = _captured;
      }
      if (_idleTicks >= _idleTicksToStop) {
        // 直连同步刚开始、一条都还没抓到：再等等（登录/收藏接口可能还在路上），
        // 别在 11 秒就宣布「没有新条目」。
        if (widget.autoStart &&
            _captured == 0 &&
            _scrollWatch.elapsed < const Duration(seconds: 45)) {
          _idleTicks = 0;
        } else {
          _stopAutoScroll('没有新条目');
          return;
        }
      }
      _scrollSteps++;
      // 每次滚一屏的 85%，避免跨过未渲染的内容；间隔已带 1.4s 节奏。
      try {
        await c.evaluateJavascript(
          source: '(function(){window.scrollBy(0, Math.round(window.innerHeight*0.85));'
              'return document.body.scrollHeight;})()',
        );
      } catch (_) {}
    });
  }

  void _stopAutoScroll(String reason) {
    _scrollTimer?.cancel();
    _scrollTimer = null;
    _scrollWatch.stop();
    if (!_autoScrollRunning) return;
    _autoScrollRunning = false;
    final added = _captured;
    final skipped = ShortVideoWeb.ingestSkippedTotal +
        ShortVideoWeb.ingestRejectedTotal;
    final msg = '解析结束（$reason）：入库 $added 条，跳过 $skipped 条，滚动 $_scrollSteps 次';
    DiagProbe.event('auto-scroll-done', <String, Object?>{
      'reason': reason,
      'added': added,
      'skipped': skipped,
      'steps': _scrollSteps,
      'elapsedMs': _scrollWatch.elapsedMilliseconds,
      'parsedResponses': _totalParsed,
    });
    if (mounted) {
      setState(() => _summary = msg);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(msg), duration: const Duration(seconds: 6)),
      );
    }
    if (widget.autoStart && _captured > 0) _finishDirect(reason);
  }

  @override
  void dispose() {
    _domTimer?.cancel();
    _domTimer = null;
    _loadTimeout?.cancel();
    _directWatch?.cancel();
    _directWatch = null;
    _directSw.stop();
    // 用户用系统返回键直接退出时也要给列表页一个明确结论，别停在「同步中」。
    if (widget.autoStart && !_directDone) {
      _directDone = true;
      final msg = _captured > 0
          ? '直连同步完成：新增 $_captured 条（页面已关闭）'
          : '直连同步失败：页面在抓到数据前被关闭';
      ShortVideoWeb.onStatus?.call(msg);
    }
    _scrollTimer?.cancel();
    _favProbeTimer?.cancel();
    _favProbeTimer = null;
    super.dispose();
  }

  /// 收藏 tab 探针：每 5 秒采样一次页面地址、候选数、是否点中、是否抓到收藏请求、
  /// 抓到多少条。与 iOS 原生 `favProbe` 同名同字段，一份诊断即可按三条分支定案。
  void _startFavProbe() {
    if (_favProbeTimer != null || _controller == null) return;
    _favProbeTicks = 0;
    _favProbeTimer = Timer.periodic(const Duration(seconds: 5), (timer) async {
      final c = _controller;
      if (c == null) {
        timer.cancel();
        return;
      }
      _favProbeTicks += 1;
      if (_favProbeTicks > 60) {
        timer.cancel();
        _favProbeTimer = null;
        return;
      }
      try {
        final raw = await c.evaluateJavascript(
          source:
              '(function(){var sels=\'[data-e2e*="favor" i],a[href*="favorite"],'
              'a[href*="showTab=favor"],[role="tab"],[aria-label*="favor" i]\';'
              'var cand=0;try{cand=document.querySelectorAll(sels).length;}catch(e){}'
              'return JSON.stringify({href:String(location.href||\'\'),cand:cand,'
              'hit:!!window.__kumoneFavHit,clicked:!!window.__kumoneClickedTab,'
              'seen:window.__kumoneSeenCount||0,'
              'text:(document.body.innerText||\'\').slice(0,400)});})()',
        );
        final text = raw?.toString() ?? '';
        final map =
            text.isNotEmpty ? jsonDecode(text) as Map<String, dynamic> : null;
        if (map == null) return;
        DiagProbe.event('web-page-state', <String, Object?>{
          'platform': widget.platform.id,
          'finalUrl': map['href'],
          'favTabCandidates': map['cand'],
          'favoritesHit': map['hit'],
          'tabClicked': map['clicked'],
          'seenCount': map['seen'],
          'bodyTextHead': map['text'],
        });
      } catch (_) {}
    });
  }

  String get _startUrl => widget.loginFirst
      ? widget.platform.loginFallbackUrl
      : widget.platform.homeUrl;

  bool _isFavoritesApiPlatform() =>
      widget.platform == ShortVideoPlatform.tiktok ||
      widget.platform == ShortVideoPlatform.douyin;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.platform.album} · 登录与抓取'),
        actions: [
          if (_captured > 0 || _summary.isNotEmpty)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Text(
                  _summary.isNotEmpty ? _summary : '已抓 $_captured 条',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
          IconButton(
            tooltip: '取 cookie 并关闭',
            icon: const Icon(Icons.check),
            onPressed: _finish,
          ),
        ],
      ),
      body: Stack(
        children: [
          web.InAppWebView(
            initialUrlRequest: web.URLRequest(
              url: web.WebUri(_startUrl),
              // 必须用**移动 UA**：platform.userAgent 是桌面 macOS UA，
              // TikTok 在移动 WebView 里按桌面版渲染 → 主内容区直接出
              // 「出错了 很抱歉！请稍后重试」（2026-12-16 用户截图实测）。
              headers: {
                'User-Agent': widget.platform.mobileUserAgent,
                'Referer': widget.platform.referer,
              },
            ),
            initialSettings: web.InAppWebViewSettings(
              userAgent: widget.platform.mobileUserAgent,
              javaScriptEnabled: true,
              mediaPlaybackRequiresUserGesture: false,
              thirdPartyCookiesEnabled: true,
              sharedCookiesEnabled: true,
              domStorageEnabled: true,
              allowFileAccess: true,
            ),
            // 抓包 hook 必须在页面脚本之前就位：以前只在 onLoadStop 注入，
            // 页面首屏自己发的收藏请求已经过去了，抓不到第一批（安卓一直
            // 「同步没推进」的原因之一）。
            initialUserScripts: UnmodifiableListView(
              <web.UserScript>[
                web.UserScript(
                  source: _hookScript(widget.platform),
                  injectionTime: web.UserScriptInjectionTime.AT_DOCUMENT_START,
                ),
              ],
            ),
            onLoadStop: (controller, url) async {
              _loadTimeout?.cancel();
              _domTimer?.cancel();
              _domTimer = null;
              if (mounted && _loading) setState(() => _loading = false);
              final cur = url?.toString() ?? '';
              final isCollectionPage = cur.contains('/collection/');
              final onFavorites =
                  cur.contains('collection') ||
                  cur.contains('favorite') ||
                  cur.contains('/@me') ||
                  (widget.platform == ShortVideoPlatform.tiktok &&
                      cur.contains('tiktok.com/@'));
              // 每次页面加载完就把 cookie 同步到 Dart 侧：用户登录后可能直接
              // 用系统返回键退出，不一定点右上角那个勾。这里同步一次，保证
              // 播放/缓存链路拿到的是最新登录态。
              await _syncCookie();
              // 不再自动跳转页面（上一版会来回跳，导致「进不了解析页/进不到账号主页」）。
              // 这里只做两件事：记录真实 URL + 登录态；若已登录就驱动收藏夹接口。
              var cookieLen = 0;
              var loggedIn = false;
              try {
                final cookie = await _cookieHeaderForHost(
                  widget.platform.cookieDomainNeedle,
                );
                cookieLen = cookie.length;
                loggedIn = hasSessionCookie(cookie);
              } catch (_) {}
              DiagProbe.event('web-page-load', <String, Object?>{
                'platform': widget.platform.id,
                'expectedFavoritesUrl': widget.platform.favoritesUrl,
                'finalUrl': cur.length > 200 ? cur.substring(0, 200) : cur,
                'cookieLen': cookieLen,
                'hasSession': loggedIn,
                'isRoot': cur == widget.platform.homeUrl,
              });
              _controller = controller;
              if (loggedIn && _loggedInAtMs == 0 && _directSw.isRunning) {
                _loggedInAtMs = _directSw.elapsedMilliseconds;
              }
              if (!loggedIn && widget.autoStart) {
                ShortVideoWeb.onStatus?.call(
                  '直连同步：等待登录（在页面里登录后会自动抓取收藏）',
                );
              }
              if (_isFavoritesApiPlatform() && !isCollectionPage) {
                final onFavUrl =
                    cur.contains('/@') || cur.contains('favorites');
                if (!onFavUrl) {
                  // 先落到「我的主页」：未登录时 TikTok 会把 @me 重定向到登录页，
                  // 用户能直接看到登录入口。每个页面实例最多自动跳 2 次，防来回跳。
                  if (_favoritesNavCount < 2) {
                    _favoritesNavCount++;
                    await controller.loadUrl(
                      urlRequest: web.URLRequest(
                        url: web.WebUri(widget.platform.favoritesUrl),
                        headers: {
                          'User-Agent': widget.platform.mobileUserAgent,
                          'Referer': widget.platform.referer,
                        },
                      ),
                    );
                    return;
                  }
                } else if (loggedIn) {
                  // 已登录：先落到「我的主页」，再由 driver 点开「收藏」tab。
                  //
                  // 关键（2026-12-18）：用户一直能在网页端点开收藏，说明页面
                  // 自己会用它的 msToken/X-Bogus 去调 /api/favorite/item_list。
                  // 我们自己裸 fetch 拿不到（200 + 0 字节），必须让**页面自己**
                  // 发这个请求，hook 才抓得到。所以在 @me 页注入 driver。
                  await controller.evaluateJavascript(
                    source: driverJs(
                      widget.platform,
                      knownCount: widget.knownCount,
                    ),
                  );
                  // 注入 driver 后启动收藏 tab 探针（与 iOS favProbe 同名同字段）。
                  _startFavProbe();
                  if (widget.autoStart) {
                    ShortVideoWeb.onStatus?.call('直连同步：已登录，正在抓取收藏…');
                  }
                }
              }
              await controller.evaluateJavascript(
                source: _hookScript(widget.platform),
              );
              // 已落在收藏夹页 → 自动按节奏滚动，直到没有新条目或到上限。
              if (onFavorites) {
                _startAutoScroll();
                // 页面兜底：接口报错/没 payload 时从 DOM 收 id 落库（安卓侧）。
                _startDomFallback(controller);
              }
              if (isCollectionPage) {
                // 合集页：不注 driver（会点回收藏 tab），只做滚动 + DOM 兜底。
                _startAutoScroll();
                _startDomFallback(controller);
              }
            },
            onConsoleMessage: (controller, msg) {
              // hook 脚本通过 console 把抓到的 body 回传，避免依赖原生通道。
              final text = msg.message;
              if (!text.startsWith(_kCapturePrefix)) return;
              final payload = text.substring(_kCapturePrefix.length);
              _handleCaptured(payload);
            },
          ),
          if (_loading)
            const Center(child: CircularProgressIndicator()),
        ],
      ),
    );
  }

  static const String _kCapturePrefix = '__PP_CAPTURE__';

  /// 安卓侧的 DOM 兜底：每 6 秒从页面里抠一次 `/video/<id>`，只报新增。
  Timer? _domTimer;
  final Set<String> _domSent = <String>{};
  int _domLogged = 0;
  List<String> _collectionQueue = <String>[];
  int _collectionIdx = 0;
  bool _collectionWalking = false;
  bool _collectionsDone = false;
  int _collectionTicks = 0;

  void _startDomFallback(web.InAppWebViewController controller) {
    _domTimer?.cancel();
    _domTimer = Timer.periodic(const Duration(seconds: 6), (_) async {
      if (!mounted) return;
      try {
        // 只在「收藏页 / 合集页 / 页面报错」时收 DOM 卡片 id：主页视频 tab 也是
        // /video/ 链接，不能把用户自己的作品当收藏收进来。
        final guardRaw = await controller.evaluateJavascript(
          source: "(window.__kumoneClickedTab || window.__kumoneFavError"
              " || location.href.indexOf('/collection/') >= 0) ? '1' : '0'",
        );
        final allowed = guardRaw?.toString() == '1';
        if (allowed) {
          final raw = await controller.evaluateJavascript(source: domIdsJs());
          final text = raw?.toString() ?? '';
          if (text.isNotEmpty) {
            final decoded = jsonDecode(text);
            if (decoded is List) {
              final fresh = <String>[];
              for (final e in decoded) {
                if (e is! String || e.isEmpty) continue;
                final id = e.split('|').first;
                if (id.isEmpty || !_domSent.add(id)) continue;
                fresh.add(e);
              }
              if (fresh.isNotEmpty) {
                _domLogged += fresh.length;
                ShortVideoWeb.onDomIds?.call(fresh);
                DiagProbe.event('dom-ids', <String, Object?>{
                  'platform': widget.platform.id,
                  'fresh': fresh.length,
                  'total': _domLogged,
                });
              }
            }
          }
        }
        await _maybeWalkCollections(controller);
      } catch (_) {}
    });
  }

  /// 安卓侧的合集遍历：收藏接口没命中时进入页面里的合集逐个抓。
  Future<void> _maybeWalkCollections(
    web.InAppWebViewController controller,
  ) async {
    final cur = (await controller.getUrl())?.toString() ?? '';
    if (!_collectionWalking) {
      if (_collectionsDone) return;
      final onProfile =
          cur.contains('tiktok.com/@') || cur.contains('user/self');
      if (!onProfile) return;
      final rawColl = await controller.evaluateJavascript(
        source: 'JSON.stringify(window.__kumoneCollections||[])',
      );
      final collText = rawColl?.toString() ?? '';
      if (collText.isEmpty) return;
      final list = jsonDecode(collText);
      if (list is! List || list.isEmpty) return;
      _collectionQueue = [
        for (final e in list)
          if (e is String && e.isNotEmpty) e,
      ];
      if (_collectionQueue.isEmpty) return;
      _collectionIdx = 0;
      _collectionWalking = true;
      _collectionTicks = 0;
      await _loadNextCollection(controller);
      return;
    }
    _collectionTicks++;
    if (!cur.contains('/collection/') || _collectionTicks >= 5) {
      _collectionTicks = 0;
      await _loadNextCollection(controller);
    }
  }

  Future<void> _loadNextCollection(web.InAppWebViewController controller) async {
    if (_collectionIdx >= _collectionQueue.length) {
      _collectionWalking = false;
      _collectionsDone = true;
      return;
    }
    final url = _collectionQueue[_collectionIdx++];
    DiagProbe.event('collection-load', <String, Object?>{
      'platform': widget.platform.id,
      'index': _collectionIdx,
      'total': _collectionQueue.length,
      'url': url.length > 120 ? url.substring(0, 120) : url,
    });
    try {
      await controller.loadUrl(
        urlRequest: web.URLRequest(
          url: web.WebUri(url),
          headers: {
            'User-Agent': widget.platform.mobileUserAgent,
            'Referer': widget.platform.referer,
          },
        ),
      );
    } catch (_) {}
  }

  /// 把 CookieManager 里的登录态同步到 Dart 侧缓存。
  ///
  /// 只记长度，cookie 值不进日志、不进诊断包。
  Future<void> _syncCookie() async {
    final cookie = await cookieHeaderFor(widget.platform.cookieDomainNeedle);
    if (cookie.isEmpty) return;
    ShortVideoWeb.cacheCookie(cookie);
    DiagProbe.event('web-cookie', <String, Object?>{
      'platform': widget.platform.id,
      'cookieLen': cookie.length,
      'keys': cookie.split(';').map((e) => e.split('=').first.trim()).take(12).join(','),
    });
  }

  void _handleCaptured(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map) return;
      final body = decoded['body'];
      final url = decoded['url'];
      if (body is! String || body.isEmpty) return;
      final added = ShortVideoWeb.ingestCapturedBody(
        body: body,
        platform: widget.platform,
        sourceUrl: url is String ? url : '',
      );
      if (added > 0 && mounted) {
        setState(() => _captured += added);
      }
    } catch (_) {}
  }

  Future<void> _finish() async {
    // 关页面前把 cookie 落到 Dart 侧缓存，播放/缓存链路直接可用。
    await _syncCookie();
    if (widget.autoStart && !_directDone) _finishDirect('手动结束');
    if (mounted) Navigator.of(context).pop();
  }

  /// 注入到页面里的抓包脚本。
  ///
  /// 覆盖 fetch 与 XHR，凡是响应体里带平台特征字段的就用 console 回传。
  /// 用 console 而不是 postMessage 通道，是因为 Android 侧没有原生 handler；
  /// onConsoleMessage 在两端都可用。
  String _hookScript(ShortVideoPlatform platform) {
    final markers = platform.markers.map((e) => "'$e'").join(',');
    return '''
(function () {
  if (window.__ppHook) { return; }
  window.__ppHook = true;
  var MARKERS = [$markers];
  var PREFIX = '$_kCapturePrefix';
  function interesting(t) {
    if (!t || t.length < 40) return false;
    for (var i = 0; i < MARKERS.length; i++) {
      if (t.indexOf(MARKERS[i]) >= 0) return true;
    }
    return false;
  }
  function send(url, text) {
    if (!interesting(text)) return;
    try {
      if (String(url).indexOf('/api/favorite') >= 0
          || String(url).indexOf('/api/user/collect') >= 0
          || String(url).indexOf('collection') >= 0) {
        window.__kumoneFavHit = true;
      }
    } catch (e) {}
    try {
      // 与 iOS hookJs 对齐：只数明确的视频 id 字段，用来让 driverJs 在
      // 「抓够本地基线」时提前停，避免把整个收藏夹反复翻旧数据。
      var ids = text.match(/"(?:aweme_id|item_id)"\\s*:\\s*"?([0-9]{8,})/g);
      if (ids) {
        window.__kumoneSeenCount = (window.__kumoneSeenCount || 0) + ids.length;
      }
    } catch (e) {}
    try {
      console.log(PREFIX + JSON.stringify({url: String(url), body: text}));
    } catch (e) {}
  }
  var of = window.fetch;
  if (of) {
    window.fetch = function () {
      var args = arguments;
      var u = '';
      try { u = (args[0] && args[0].url) ? args[0].url : args[0]; } catch (e) {}
      var p = of.apply(this, args);
      try {
        p.then(function (r) {
          try { r.clone().text().then(function (t) { send(u, t); }); } catch (e) {}
        });
      } catch (e) {}
      return p;
    };
  }
  var oo = XMLHttpRequest.prototype.open;
  var os = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (m, u) {
    this.__ppUrl = u;
    return oo.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function () {
    var self = this;
    this.addEventListener('load', function () {
      try { send(self.__ppUrl, self.responseText); } catch (e) {}
    });
    return os.apply(this, arguments);
  };
// 收藏夹接口驱动。
  //
  // TikTok 网页版**没有「收藏」tab**（@me 只有 Videos/Reposts/Likes），
  // 所以「打开收藏夹页面再抓」这条路本质不成立——之前抓到的都是页面上
  // 别的列表（推荐/本人视频），用户看到的「一堆不知道是什么的视频」就是它。
  // 唯一能拿真收藏的路是接口：/api/favorite/item_list（同源、带登录 cookie）。
  // 这里在页面上下文里自己翻页拉，游标递增直到 hasMore=false；
  // 响应仍走 send() → console → Dart 白名单校验，只有该接口的响应会入库。
  var favCursor = 0;
  var favRunning = false;
  window.__ppFavPump = function () {
    if (favRunning) return;
    favRunning = true;
    favCursor = 0;
    function step() {
      var u = location.origin + '/api/favorite/item_list/?count=30&cursor=' + favCursor;
      fetch(u, {credentials: 'include'}).then(function (r) {
        return r.text().then(function (t) {
          send(u, t);
          var j = null;
          try { j = JSON.parse(t); } catch (e) {}
          if (j && j.hasMore) {
            favCursor = j.cursor || 0;
            setTimeout(step, 1500);
          } else {
            favRunning = false;
          }
        });
      }).catch(function () { favRunning = false; });
    }
    step();
  };
})();
''';
  }
}
