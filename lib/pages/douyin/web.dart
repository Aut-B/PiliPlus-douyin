import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/pages/douyin/diag_probe.dart';
import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/perf.dart';
import 'package:flutter/services.dart';

/// 抓取网页的原生桥。
///
/// 抖音 / TikTok 的收藏页必须跑真实页面（接口要签名），而 flutter_inappwebview
/// 在这套 iOS 构建里创建出来只有一片白——它是 Flutter 的 platform view。所以这里
/// 直接调原生 WKWebView（`ios/Runner/AppDelegate.swift` 里的
/// `ShortVideoWebViewPlugin`），和 Kumone 走同一条已验证的代码路径。
abstract final class ShortVideoWeb {
  static const MethodChannel _channel = MethodChannel(
    'piliplus/shortvideo_web',
  );

  static bool _installed = false;

  /// 原生抓到一段 JSON。
  static void Function(String body)? onPayload;

  /// 原生那边的状态文字（页面加载、抓取进度、错误）。
  static void Function(String text)? onStatus;

  /// 用户关掉网页。
  static void Function()? onClosed;

  static void _ensureHandler() {
    if (_installed) return;
    _installed = true;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments;
      switch (call.method) {
        case 'payload':
          if (args is Map && args['body'] is String) {
            onPayload?.call(args['body'] as String);
          }
        case 'status':
          if (args is String) onStatus?.call(args);
        case 'closed':
          onClosed?.call();
        case 'downloadProgress':
          if (args is Map) {
            final id = args['id'];
            final value = args['progress'];
            if (id is int && value is num) {
              _downloadProgress[id]?.call(value.toDouble());
            }
          }
      }
      return null;
    });
  }

  static Future<void> open(
    ShortVideoPlatform platform, {
    int knownCount = 0,
    bool autoStart = false,
    bool loginFirst = false,
  }) async {
    _ensureHandler();
    await _channel.invokeMethod('open', {
      // loginFirst：6S 这类低内存机型上桌面版首页渲染不动，直接落到
      // 能拉起登录表单的地址，别让用户先对着白屏找入口。
      'url': loginFirst ? platform.loginFallbackUrl : platform.homeUrl,
      'favoritesUrl': platform.favoritesUrl,
      'loginUrl': platform.loginUrl,
      'loginFallbackUrl': platform.loginFallbackUrl,
      'cookieDomain': platform.cookieDomainNeedle,
      'userAgent': platform.userAgent,
      'title': '${platform.album} · 登录与抓取',
      'hookScript': hookJs(platform),
      'driverScript': driverJs(platform, knownCount: knownCount),
      'loginFirst': loginFirst,
    });
    // 直接同步入口：打开后立刻让原生切到收藏页并开始抓取。
    if (autoStart) await _channel.invokeMethod('start');
  }

  /// 设备物理内存（字节）。取不到返回 0。
  ///
  /// 用来决定要不要走「低内存」那套保守策略（见 ShortVideoPerf）。
  static Future<int> deviceMemory() async {
    _ensureHandler();
    try {
      final bytes = await _channel.invokeMethod<int>('deviceMemory');
      return bytes ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// 网页那套 cookie。
  ///
  /// 抖音 / TikTok 的 CDN 会按网页会话校验（TikTok 尤其明显）；Kumone 那边用
  /// URLSession 下载，天然和 WKWebView 共用 cookie，所以下得动。Dart 的
  /// HttpClient 是独立 cookie 罐，不带就是 403 / 0 字节——这里把网页的 cookie
  /// 取过来手动带上。
  static final Map<String, String> _cookieCache = {};
  static final Map<String, DateTime> _cookieAt = {};

  static Future<String> cookieHeader(String domain) async {
    if (domain.isEmpty) return '';
    final at = _cookieAt[domain];
    if (at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 5)) {
      return _cookieCache[domain] ?? '';
    }
    _ensureHandler();
    try {
      final list = await _channel.invokeMethod<List<dynamic>>('cookies', {
        'domain': domain,
      });
      if (list == null) return '';
      final byName = <String, String>{};
      for (final entry in list) {
        if (entry is! Map) continue;
        final name = '${entry['name'] ?? ''}';
        final value = '${entry['value'] ?? ''}';
        if (name.isEmpty) continue;
        byName[name] = value;
      }
      final header = byName.entries
          .map((e) => '${e.key}=${e.value}')
          .join('; ');
      _cookieCache[domain] = header;
      _cookieAt[domain] = DateTime.now();
      return header;
    } catch (_) {
      return '';
    }
  }

  static void clearCookieCache() {
    _cookieCache.clear();
    _cookieAt.clear();
    _playUrlCache.clear();
    _playUrlAt.clear();
    _commentCache.clear();
    _commentAt.clear();
    _commentErrorCache.clear();
  }

  /// 丢掉这一条的直链缓存，强制下一次 [resolvePlayUrl] 真的回网页重新解析。
  ///
  /// 播放失败回退时用：20 分钟缓存里那条地址已经证明放不出来，不清掉的话
  /// 「重新解析」会原样返回同一个坏地址，回退就白做了。
  static void clearPlayUrlCache(ShortVideo video) {
    final key = '${video.platform}:${video.id}';
    _playUrlCache.remove(key);
    _playUrlAt.remove(key);
  }

  /// 重新解析出来的直链，20 分钟内复用。
  static final Map<String, ShortVideoResolved> _playUrlCache = {};
  static final Map<String, DateTime> _playUrlAt = {};

  /// 最近一次直链解析失败的原因：
  /// `network`（网络）/ `login`（需要登录）/ `notfound`（解析不到）。
  static String lastPlayUrlError = '';

  /// 让原生这边开一个离屏网页，把一条视频的新直链重新解析出来。
  ///
  /// 收藏里存的是签名直链，过几个小时就 403；TikTok 官方的「长期地址」
  /// （tiktokv.com）实测全返回 HTTP 400，只能回页面里重新拿。
  ///
  /// 原生会顺手把详情里的标题 / 作者 / 封面 / 时长一起带回来，
  /// 导入链接和占位条目都靠它补元数据。
  static Future<ShortVideoResolved?> resolvePlayUrl({
    required String platformId,
    required String videoId,
    required String userAgent,
    bool force = false,
  }) async {
    lastPlayUrlError = '';
    if (videoId.isEmpty) {
      lastPlayUrlError = 'notfound';
      return null;
    }
    final cacheKey = '$platformId:$videoId';
    final at = _playUrlAt[cacheKey];
    if (!force &&
        at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 20)) {
      final cached = _playUrlCache[cacheKey];
      if (cached != null && cached.url.isNotEmpty) return cached;
    }
    _ensureHandler();
    try {
      final raw = await _channel.invokeMethod<dynamic>('resolvePlayUrl', {
        'platform': platformId,
        'videoId': videoId,
        'userAgent': userAgent,
      });
      ShortVideoResolved? resolved;
      var reason = '';
      if (raw is Map) {
        final value = raw['url'];
        if (value is String && value.isNotEmpty) {
          resolved = ShortVideoResolved(
            url: value,
            title: _metaText(raw['title']),
            author: _metaText(raw['author']),
            // 原生详情也会先给 `cover`（小图）；这里再兜一层，别让
            // `data:` 之类的大图进入收藏缓存。
            cover: ShortVideo.thumbnailCover(_metaText(raw['cover'])),
            durationMs: _metaInt(raw['durationMs']),
            // 原生能给出 CDN 的过期时间就带上；给不出就 0，再由下面从
            // URL 自己的签名参数里兜一层。两条都拿不到才算「未知」。
            expiresAt: _expiresAt(raw['expiresAt'], value),
          );
        }
        final detail = raw['reason'];
        if (detail is String) reason = detail;
      } else if (raw is String && raw.isNotEmpty) {
        // 兼容旧原生只返回 URL 的情况。
        resolved = ShortVideoResolved(url: raw);
      }
      if (resolved == null || resolved.url.isEmpty) {
        lastPlayUrlError = reason.isEmpty ? 'notfound' : reason;
        // Android 没有 shortvideo_web 原生通道（见 _channel），invokeMethod 会
        // 抛 MissingPluginException，落到下面的 catch。但即使用别的方式走到这里，
        // 也先试一次纯 Dart 兜底，别直接判死。
        return _resolvePlayUrlFallback(
          platformId: platformId,
          videoId: videoId,
          cacheKey: cacheKey,
        );
      }
      _playUrlCache[cacheKey] = resolved;
      _playUrlAt[cacheKey] = DateTime.now();
      return resolved;
    } on MissingPluginException {
      // Android 侧没有实现 piliplus/shortvideo_web，开离屏网页解析这条路不存在。
      // 以前这里直接返回 null，用户在 APK 上就是「点了没反应 / 播不了」。
      // 现在退回纯 Dart：用 videoId 拼长期播放接口，能通就直接播（流式、不落盘）。
      lastPlayUrlError = 'no-native-channel';
      return _resolvePlayUrlFallback(
        platformId: platformId,
        videoId: videoId,
        cacheKey: cacheKey,
      );
    } catch (_) {
      lastPlayUrlError = 'network';
      return null;
    }
  }

  /// 纯 Dart 兜底：不开网页，直接用 videoId 拼长期播放接口。
  ///
  /// 这条路不依赖 WKWebView/WebView，所以 Android 也能用。TikTok 的
  /// `aweme/v1/play/` 只认 App UA（见 tiktokAppUserAgent），抖音认网页 UA。
  /// 能连通就直接交给播放器流式播放，不落盘。
  static Future<ShortVideoResolved?> _resolvePlayUrlFallback({
    required String platformId,
    required String videoId,
    required String cacheKey,
  }) async {
    final platform = ShortVideoPlatform.fromId(platformId);
    if (platform == null) return null;
    final ua = platform == ShortVideoPlatform.tiktok
        ? tiktokAppUserAgent
        : platform.userAgent;
    final quality = ShortVideoPerf.lowMemory ? '720p' : '1080p';
    final encoded = Uri.encodeComponent(videoId);
    final candidates = platform == ShortVideoPlatform.tiktok
        ? <String>[
            'https://api16-normal-c-useast1a.tiktokv.com/aweme/v1/play/'
                '?video_id=$encoded&ratio=$quality&line=0',
            'https://api19-normal-c-useast1a.tiktokv.com/aweme/v1/play/'
                '?video_id=$encoded&ratio=$quality&line=0',
            'https://api22-normal-c-useast1a.tiktokv.com/aweme/v1/play/'
                '?video_id=$encoded&ratio=$quality&line=0',
            'https://api-h2.tiktokv.com/aweme/v1/play/'
                '?video_id=$encoded&ratio=$quality&line=0',
          ]
        : <String>[
            'https://www.iesdouyin.com/aweme/v1/play/'
                '?video_id=$encoded&ratio=$quality&line=0',
            'https://aweme.snssdk.com/aweme/v1/play/'
                '?video_id=$encoded&ratio=$quality&line=0',
          ];
    for (final url in candidates) {
      if (await _probePlayable(url, ua, platform.referer)) {
        final resolved = ShortVideoResolved(url: url, expiresAt: 0);
        _playUrlCache[cacheKey] = resolved;
        _playUrlAt[cacheKey] = DateTime.now();
        DiagProbe.event('resolve-fallback', <String, Object?>{
          'platform': platformId,
          'videoId': videoId,
          'host': Uri.tryParse(url)?.host ?? '',
          'uaKind': ua.contains('musically') ? 'app' : 'web',
        });
        return resolved;
      }
    }
    lastPlayUrlError = 'fallback-all-failed';
    return null;
  }

  /// 只取两个字节确认地址真的能出流，别把整段视频拉下来。
  static Future<bool> _probePlayable(
    String url,
    String userAgent,
    String referer,
  ) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
      if (referer.isNotEmpty) {
        request.headers.set(HttpHeaders.refererHeader, referer);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      final mime = response.headers.contentType?.mimeType ?? '';
      final ok =
          (response.statusCode == 200 || response.statusCode == 206) &&
          !mime.contains('html');
      await response.drain<void>();
      return ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static String _metaText(dynamic value) =>
      value is String ? value.trim() : '';

  static int _metaInt(dynamic value) => value is num
      ? value.toInt()
      : int.tryParse('${value ?? ''}') ?? 0;

  /// 直链过期时间（毫秒时间戳）。原生给不出时从 URL 的签名参数里取。
  ///
  /// 抖音/TikTok 的 CDN 直链把有效期写在查询串里，常见几种写法：
  /// - `expire=1700000000`（秒）
  /// - `x-expires=1700000000`（秒，TikTok 用）
  /// - `Expires=1700000000000`（毫秒）
  /// 单位靠位数判断：10 位当秒、13 位当毫秒。取不到就返回 0（未知），
  /// 绝不瞎猜一个值——猜错会让调用方以为还新鲜，把 403 丢给播放器。
  static int _expiresAt(dynamic native, String url) {
    final fromNative = _metaInt(native);
    if (fromNative > 0) return fromNative;
    if (url.isEmpty) return 0;
    final Uri uri;
    try {
      uri = Uri.parse(url);
    } catch (_) {
      return 0;
    }
    for (final key in const [
      'expire',
      'x-expires',
      'Expires',
      'expires',
      'x-expire',
    ]) {
      final raw = uri.queryParameters[key];
      if (raw == null || raw.isEmpty) continue;
      final value = int.tryParse(raw);
      if (value == null || value <= 0) continue;
      // 10 位是秒，13 位是毫秒；其它位数按秒处理（CDN 都是这两个量级）。
      return value > 100000000000 ? value : value * 1000;
    }
    return 0;
  }

  /// 评论列表，同一条视频 10 分钟内复用，避免每次打开面板都开一次网页。
  static final Map<String, List<ShortVideoComment>> _commentCache = {};
  static final Map<String, DateTime> _commentAt = {};
  static final Map<String, String> _commentErrorCache = {};

  /// 最近一次评论抓取失败的原因：
  /// `network`（网络）/ `login`（需要登录）/ `blocked`（风控或接口没响应）/
  /// `empty`（确认没有评论）。
  static String lastCommentError = '';

  /// 让原生开一个离屏视频页，截取评论接口的响应并解析成评论列表。
  ///
  /// 收藏接口本身只有视频元数据，评论必须回到 `www.douyin.com/video/<id>`
  /// （或 TikTok 的视频页）里拿。原生侧最多等约 20 秒；这里只负责通道和缓存。
  static Future<List<ShortVideoComment>> resolveComments({
    required String platformId,
    required String videoId,
    required String userAgent,
    int limit = 40,
    bool force = false,
  }) async {
    lastCommentError = '';
    if (videoId.isEmpty) {
      lastCommentError = 'blocked';
      return const [];
    }
    final cacheKey = '$platformId:$videoId';
    final at = _commentAt[cacheKey];
    if (!force && at != null) {
      final cached = _commentCache[cacheKey];
      final age = DateTime.now().difference(at);
      // 失败结果只缓存 45 秒，避免风控/接口抖动后十分钟都翻不了身。
      final ttl = cached != null && cached.isEmpty
          ? const Duration(seconds: 45)
          : const Duration(minutes: 10);
      if (cached != null && age < ttl) {
        lastCommentError = _commentErrorCache[cacheKey] ?? '';
        return cached;
      }
    }
    _ensureHandler();
    try {
      final raw = await _channel
          .invokeMethod<dynamic>('resolveComments', {
            'platform': platformId,
            'videoId': videoId,
            'userAgent': userAgent,
            'limit': limit,
          })
          .timeout(const Duration(seconds: 26));
      final list = <ShortVideoComment>[];
      var reason = '';
      if (raw is Map) {
        final items = raw['comments'];
        if (items is List) {
          for (final item in items) {
            final comment = ShortVideoComment.fromJson(item);
            if (comment != null) list.add(comment);
          }
        }
        final detail = raw['reason'];
        if (detail is String) reason = detail;
      }
      _commentCache[cacheKey] = list;
      _commentAt[cacheKey] = DateTime.now();
      if (list.isEmpty) {
        lastCommentError = _commentReason(reason);
        _commentErrorCache[cacheKey] = lastCommentError;
        return const [];
      }
      _commentErrorCache.remove(cacheKey);
      return list;
    } catch (_) {
      lastCommentError = 'network';
      return const [];
    }
  }

  static String _commentReason(String reason) {
    switch (reason) {
      case 'login':
      case 'blocked':
      case 'network':
      case 'empty':
        return reason;
      default:
        return 'blocked';
    }
  }

  /// 展开 `v.douyin.com` / `vm.tiktok.com` 这类短链，返回最终地址。
  ///
  /// 短链的 `Location` 里就带着 videoId，只看重定向头，不下载整个页面。
  /// 最多跟 5 跳，失败返回 null（由调用方提示用户粘贴完整链接）。
  static Future<String?> expandShortLink(
    String input, {
    required String userAgent,
  }) async {
    final parsed = Uri.tryParse(_firstUrl(input));
    if (parsed == null || !parsed.hasAuthority) return null;
    if (!parsed.isScheme('http') && !parsed.isScheme('https')) return null;
    var current = parsed;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      for (var hop = 0; hop < 5; hop++) {
        final request = await client
            .getUrl(current)
            .timeout(const Duration(seconds: 8));
        request.followRedirects = false;
        request.headers.set(HttpHeaders.userAgentHeader, userAgent);
        request.headers.set(HttpHeaders.acceptHeader, '*/*');
        final response = await request.close().timeout(
          const Duration(seconds: 8),
        );
        // 必须把响应体排空，否则连接会一直占着，下一跳复用不了。
        await response.drain<void>().timeout(const Duration(seconds: 5));
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.isEmpty) {
          return response.isRedirect ? null : current.toString();
        }
        current = current.resolve(location);
      }
      return current.toString();
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 用户常把 App 的整段分享文案一起粘过来（前面有说明、后面还有
  /// `vSy:/ :8pm 05/06 i@C.hO` 这类尾巴）。这里只取第一个 http(s) 地址，
  /// 并把粘在地址末尾的标点 / 中文去掉。
  static final RegExp _urlPattern = RegExp(
    r"https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+",
    caseSensitive: false,
  );

  static final RegExp _trailingJunk = RegExp(
    r'''[.,;:!?'"）)】\]》」』”’>]+$''',
  );

  static String _firstUrl(String input) {
    final match = _urlPattern.firstMatch(input);
    if (match == null) return input.trim();
    var value = match.group(0)!;
    while (value.isNotEmpty) {
      final next = value.replaceFirst(_trailingJunk, '');
      if (next == value) break;
      value = next;
    }
    return value;
  }

  static int _downloadSeq = 0;
  static final Map<int, void Function(double)> _downloadProgress = {};

  /// 最近一次原生下载的失败原因（给体检结果用）。
  static String lastDownloadError = '';

  /// 原生 URLSession 下载，成功返回本地路径。
  ///
  /// 关键差别在于 cookie：这里把 WKWebView 的整罐 cookie 显式塞进请求头，
  /// 而 Dart 的 HttpClient 是另一套罐子，TikTok 的 CDN 认的就是前者。
  static Future<String?> nativeDownload({
    required List<String> urls,
    required String destPath,
    required String userAgent,
    required String referer,
    required String cookieDomain,
    void Function(double progress)? onProgress,
  }) async {
    final targets = urls.where((url) => url.isNotEmpty).toList(growable: false);
    if (targets.isEmpty || destPath.isEmpty) return null;
    _ensureHandler();
    final id = ++_downloadSeq;
    if (onProgress != null) _downloadProgress[id] = onProgress;
    lastDownloadError = '';
    try {
      final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'download',
        {
          'id': id,
          'urls': targets,
          'destPath': destPath,
          'userAgent': userAgent,
          'referer': referer,
          'cookieDomain': cookieDomain,
        },
      );
      final path = result?['path'];
      if (path is String && path.isNotEmpty) return path;
      final error = result?['error'];
      lastDownloadError = error is String && error.isNotEmpty
          ? error
          : '原生下载失败';
      return null;
    } catch (e) {
      lastDownloadError = '$e';
      return null;
    } finally {
      _downloadProgress.remove(id);
    }
  }

  static Future<void> start() => _channel.invokeMethod('start');

  static Future<void> stop() => _channel.invokeMethod('stop');

  static Future<void> close() => _channel.invokeMethod('close');
}

/// 一条视频评论。
class ShortVideoComment {
  const ShortVideoComment({
    required this.author,
    required this.text,
    this.likes = 0,
    this.time = 0,
    this.avatar = '',
  });

  final String author;
  final String text;
  final int likes;
  final String avatar;

  /// 平台返回的 `create_time`，单位是秒；0 表示未知。
  final int time;

  String get authorText => author.trim().isEmpty ? '匿名用户' : author.trim();

  static ShortVideoComment? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final text = '${raw['text'] ?? ''}'.trim();
    if (text.isEmpty) return null;
    final likes = raw['likes'];
    final time = raw['time'];
    return ShortVideoComment(
      author: '${raw['author'] ?? ''}'.trim(),
      text: text,
      likes: likes is num ? likes.toInt() : 0,
      time: time is num ? time.toInt() : 0,
      avatar: '${raw['avatar'] ?? ''}'.trim(),
    );
  }
}

/// 包住 `fetch` / `XMLHttpRequest`，凡是返回体里带平台特征字段的都回传原生。
String hookJs(ShortVideoPlatform platform) {
  final markers = platform.markers.map((e) => "'$e'").join(',');
  return '''
(function () {
  if (window.__kumoneShortVideoHook) { return; }
  window.__kumoneShortVideoHook = true;

  var MARKERS = [$markers];

  function interesting(text) {
    if (!text || text.length < 40) { return false; }
    for (var i = 0; i < MARKERS.length; i++) {
      if (text.indexOf(MARKERS[i]) >= 0) { return true; }
    }
    return false;
  }

  function post(url, text) {
    try {
      if (!interesting(text)) { return; }
      // 记下页面上累计见过多少条：驱动脚本靠它判断「是否已经抓够本地基线」。
      try {
        // 只数明确的视频 id 字段，避免把 "id": 之类的杂项算进去导致提前停止滚动。
        var ids = text.match(/"(?:aweme_id|item_id)"\\s*:\\s*"?([0-9]{8,})/g);
        if (ids) {
          window.__kumoneSeenCount = (window.__kumoneSeenCount || 0) + ids.length;
        }
      } catch (e) {}
      window.webkit.messageHandlers.shortvideo.postMessage({
        url: String(url),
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
            response.clone().text().then(function (text) { post(url, text); }).catch(function () {});
          } catch (e) {}
        }).catch(function () {});
      } catch (e) {}
      return promise;
    };
  }

  var open = XMLHttpRequest.prototype.open;
  var send = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (method, url) {
    this.__kumoneURL = url;
    return open.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function () {
    var xhr = this;
    try {
      xhr.addEventListener('load', function () {
        try { post(xhr.__kumoneURL, xhr.responseText); } catch (e) {}
      });
    } catch (e) {}
    return send.apply(this, arguments);
  };
})();
''';
}

/// 自动点开「收藏」tab，并持续滚到底，让列表继续分页。
///
/// `knownCount` 是本地已经有的收藏条数（0 表示没有本地基线）。
/// 一旦页面上累计见过的条目达到这个数、且连续若干轮没有新增，就停止滚动：
/// 收藏几百条时，无限滚动会把整个收藏夹从头拉一遍，用户感受到的就是
/// 「每次同步都把整个收藏夹重新解析/重新收藏一遍」。只要新增的部分抓到了，
/// 剩下的旧条目本地本来就有，没必要再滚。
String driverJs(ShortVideoPlatform platform, {int knownCount = 0}) {
  final titles = platform.tabTitles.map((e) => "'$e'").join(',');
  return '''
(function () {
  if (window.__kumoneDriver) { return; }
  var TITLES = [$titles];
  var KNOWN = $knownCount;
  var idleRounds = 0;
  var lastHeight = 0;
  window.__kumoneDriver = setInterval(function () {
    try {
      if (!window.__kumoneClickedTab) {
        var nodes = document.querySelectorAll('div,span,a,li,button');
        for (var i = 0; i < nodes.length; i++) {
          var text = (nodes[i].textContent || '').trim();
          for (var t = 0; t < TITLES.length; t++) {
            if (text === TITLES[t]) {
              nodes[i].click();
              window.__kumoneClickedTab = true;
              return;
            }
          }
        }
        return;
      }
      var height = document.body.scrollHeight;
      if (height === lastHeight) {
        idleRounds = idleRounds + 1;
      } else {
        idleRounds = 0;
        lastHeight = height;
      }
      // 滚不动了：已经到底，或者能拉的都拉完了。
      if (idleRounds >= 4) {
        clearInterval(window.__kumoneDriver);
        window.__kumoneDriver = null;
        return;
      }
      // 已经攒够本地基线那么多条、又连续两轮没有新的：就停，不再无谓地翻旧数据。
      if (KNOWN > 0 && window.__kumoneSeenCount >= KNOWN && idleRounds >= 2) {
        clearInterval(window.__kumoneDriver);
        window.__kumoneDriver = null;
        return;
      }
      window.scrollTo(0, height);
    } catch (e) {}
  }, 1200);
})();
''';
}
