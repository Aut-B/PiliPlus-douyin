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

/// 把 cookie 写回 CookieManager（登录态在 App 内其它 WebView 之间共享）。
Future<void> setCookieHeader(String domain, String cookie) async {
  if (cookie.isEmpty) return;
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
  }) async {
    final context = Get.context;
    if (context == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _ShortVideoWebView(
          platform: platform,
          knownCount: knownCount,
          loginFirst: loginFirst,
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
  });

  final ShortVideoPlatform platform;
  final int knownCount;
  final bool loginFirst;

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
  final Stopwatch _scrollWatch = Stopwatch();
  int _scrollSteps = 0;
  int _idleTicks = 0;
  int _lastIngestCount = 0;
  bool _autoScrollRunning = false;
  int _totalParsed = 0;
  int _totalSkipped = 0;
  String _summary = '';

  static const int _maxScrollSteps = 90;
  static const Duration _maxScrollTime = Duration(seconds: 210);
  static const int _idleTicksToStop = 8;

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
        _stopAutoScroll('没有新条目');
        return;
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
  }

  @override
  void dispose() {
    _scrollTimer?.cancel();
    super.dispose();
  }

  String get _startUrl => widget.loginFirst
      ? widget.platform.loginFallbackUrl
      : widget.platform.homeUrl;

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
              headers: {'User-Agent': widget.platform.userAgent},
            ),
            initialSettings: web.InAppWebViewSettings(
              userAgent: widget.platform.userAgent,
              javaScriptEnabled: true,
              mediaPlaybackRequiresUserGesture: false,
              thirdPartyCookiesEnabled: true,
              sharedCookiesEnabled: true,
            ),
            onLoadStop: (controller, url) async {
              if (mounted) setState(() => _loading = false);
              // 每次页面加载完就把 cookie 同步到 Dart 侧：用户登录后可能直接
              // 用系统返回键退出，不一定点右上角那个勾。这里同步一次，保证
              // 播放/缓存链路拿到的是最新登录态。
              await _syncCookie();
              // 登录完自动落到收藏夹页。
              //
              // 2026-12-15 用户实测：安卓解析「120 多条」但入库的十几条全不是
              // 收藏夹里的视频——因为打开网页后停在推荐流（For You），hook 把
              // 推荐流当收藏抓了。这里在已登录、且当前页面不是收藏夹时自动跳转。
              final cur = url?.toString() ?? '';
              final onFavorites =
                  cur.contains('collection') || cur.contains('favorite');
              if (!onFavorites) {
                var hasCookie = false;
                try {
                  hasCookie = (await cookieHeaderFor(
                        widget.platform.cookieDomainNeedle,
                      ))
                      .isNotEmpty;
                } catch (_) {}
                if (hasCookie && mounted) {
                  await controller.loadUrl(
                    urlRequest: web.URLRequest(
                      url: web.WebUri(widget.platform.favoritesUrl),
                      headers: {'User-Agent': widget.platform.userAgent},
                    ),
                  );
                  return;
                }
              }
              await controller.evaluateJavascript(
                source: _hookScript(widget.platform),
              );
              _controller = controller;
              // 已落在收藏夹页 → 自动按节奏滚动，直到没有新条目或到上限。
              if (onFavorites) {
                _startAutoScroll();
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
})();
''';
  }
}
