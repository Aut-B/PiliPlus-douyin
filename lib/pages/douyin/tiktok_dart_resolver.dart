import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/pages/douyin/diag_probe.dart';
import 'package:PiliPlus/pages/douyin/models.dart';

/// TikTok 视频页的一次纯 Dart 解析结果。
///
/// 安卓没有 `piliplus/shortvideo_web` 原生通道，拿不到 WKWebView 的 cookie，
/// 也开不了离屏网页。这里直接用 `HttpClient` 取移动版视频页：页面本身会下发
/// `tt_chain_token`，而 CDN 只认这个 cookie（实测只带它就能 206）。
class TikTokPageResult {
  const TikTokPageResult({
    this.resolved,
    this.cookies = const <String, String>{},
    this.pageBytes = 0,
    this.pageMs = 0,
    this.reason = '',
  });

  /// 解析成功时的直链与元数据；失败为 null。
  final ShortVideoResolved? resolved;

  /// 页面 `Set-Cookie` 解析出来的 cookie（按名字去重）。
  final Map<String, String> cookies;
  final int pageBytes;
  final int pageMs;

  /// `network` / `blocked` / `notfound` / `ok`。
  final String reason;

  bool get ok => resolved != null;

  String get cookieHeader => cookies.entries
      .map((entry) => '${entry.key}=${entry.value}')
      .join('; ');
}

class _CachedPage {
  const _CachedPage({required this.page, required this.at});

  final TikTokPageResult page;
  final DateTime at;
}

class _CachedCookies {
  const _CachedCookies({required this.cookies, required this.at});

  final Map<String, String> cookies;
  final DateTime at;
}

/// 跨平台的 TikTok 页面解析器（纯 Dart，不碰原生通道）。
///
/// 结果与 cookie 按 videoId 缓存 20 分钟，和 `ShortVideoWeb._playUrlAt` 的
/// 直链 TTL 保持一致。失败结果不缓存，避免一次网络抖动把条目钉死 20 分钟。
abstract final class TikTokDartResolver {
  static const Duration _ttl = Duration(minutes: 20);
  static final Map<String, _CachedPage> _cache = {};
  static final Map<String, _CachedCookies> _cookieCache = {};
  static final Map<String, Future<TikTokPageResult>> _inflight = {};

  /// 取缓存结果；过期或没有则返回 null。
  static TikTokPageResult? cached(String videoId) {
    if (videoId.isEmpty) return null;
    final entry = _cache[videoId];
    if (entry == null) return null;
    if (DateTime.now().difference(entry.at) >= _ttl) {
      _cache.remove(videoId);
      return null;
    }
    return entry.page;
  }

  /// 页面下发过 cookie 但没解析出直链时，cookie 仍可能救活手里那条直链。
  static Map<String, String>? cachedCookies(String videoId) {
    if (videoId.isEmpty) return null;
    final entry = _cookieCache[videoId];
    if (entry == null) return null;
    if (DateTime.now().difference(entry.at) >= _ttl) {
      _cookieCache.remove(videoId);
      return null;
    }
    return entry.cookies;
  }

  /// 解析一条 TikTok 视频页。同一 videoId 的并发请求会复用同一次抓取。
  ///
  /// [cookie] 由调用方传入（通常来自 `ShortVideoWeb.cookieHeader('tiktok.com')`），
  /// 这里刻意**不** import `web.dart`——后者已经 import 了本文件，反过来会成环。
  /// 带上会话 cookie 的意义：已登录的页面才会直接下发 `playAddr`，未登录时
  /// TikTok 常回一个只有播放器壳、没有 playAddr 的页面（208 里
  /// `bytes=163003 pick=none` 就是这种）。
  static Future<TikTokPageResult> resolve(
    String videoId, {
    bool force = false,
    String cookie = '',
  }) {
    if (videoId.isEmpty) {
      return Future<TikTokPageResult>.value(
        const TikTokPageResult(reason: 'notfound'),
      );
    }
    if (!force) {
      final hit = cached(videoId);
      if (hit != null) return Future<TikTokPageResult>.value(hit);
      final running = _inflight[videoId];
      if (running != null) return running;
    }
    final task = _fetch(videoId, cookie);
    _inflight[videoId] = task;
    return task.whenComplete(() {
      if (identical(_inflight[videoId], task)) {
        _inflight.remove(videoId);
      }
    });
  }

  /// 把解析器缓存里的 cookie 合并进 [existing]。
  ///
  /// 安卓上 `ShortVideoWeb.cookieHeader` 走原生通道会抛 MissingPluginException，
  /// 调用方拿到空串；这里回退到页面下发的 cookie，至少保证 `tt_chain_token`
  /// 能带给 CDN。iOS 原生 cookie 正常时 `allowFetch` 传 false，不做额外请求。
  static Future<String> ensureCookie(
    String videoId, {
    String existing = '',
    bool allowFetch = true,
  }) async {
    if (videoId.isEmpty) return existing;
    // 原生 cookie 已经带了 CDN 唯一认的 tt_chain_token，不需要再抓页面。
    if (_hasCookie(existing, 'tt_chain_token')) return existing;
    var cookies = cachedCookies(videoId);
    if (cookies == null && allowFetch) {
      final page = await resolve(videoId);
      if (page.cookies.isNotEmpty) cookies = page.cookies;
    }
    if (cookies == null || cookies.isEmpty) return existing;
    final fresh = cookies.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('; ');
    return _mergeCookie(existing, fresh);
  }

  /// 只清某一条，或传空清全部。
  static void clear([String? videoId]) {
    if (videoId == null || videoId.isEmpty) {
      _cache.clear();
      _cookieCache.clear();
      _inflight.clear();
      return;
    }
    _cache.remove(videoId);
    _cookieCache.remove(videoId);
  }

  static Future<TikTokPageResult> _fetch(String videoId, String cookie) async {
    final platform = ShortVideoPlatform.tiktok;
    // 页面必须用移动 Safari UA 取：桌面 UA 拿到的是另一套（常常没有
    // playAddr），移动页才会下发 tt_chain_token 和 camelCase 直链。
    final ua = platform.mobileUserAgent;
    final sw = Stopwatch()..start();
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    var pageBytes = 0;
    var status = -1;
    try {
      final uri = Uri.parse('https://www.tiktok.com/@i/video/$videoId');
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 8));
      request.headers.set(HttpHeaders.userAgentHeader, ua);
      request.headers.set(HttpHeaders.refererHeader, platform.referer);
      request.headers.set(
        HttpHeaders.acceptLanguageHeader,
        'en-US,en;q=0.9',
      );
      request.headers.set(
        HttpHeaders.acceptHeader,
        'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
      );
      // 带会话 cookie：登录态页面才直接给 playAddr；空罐时 TikTok 会回一个
      // 只有播放器壳的页面（`bytes` 有值但 `pick=none`），看起来像「取到了」。
      if (cookie.isNotEmpty) {
        request.headers.set(HttpHeaders.cookieHeader, cookie);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      status = response.statusCode;
      final cookies = _collectCookies(response);
      final bytes = await response
          .fold<List<int>>(<int>[], (buffer, chunk) {
            buffer.addAll(chunk);
            return buffer;
          })
          .timeout(const Duration(seconds: 12));
      pageBytes = bytes.length;
      final text = utf8.decode(bytes, allowMalformed: true);
      final ms = sw.elapsedMilliseconds;
      String reason;
      ShortVideoResolved? resolved;
      if (status == 403 || status == 429) {
        reason = 'blocked';
      } else if (status == 404 || status == 410) {
        reason = 'notfound';
      } else if (status != 200) {
        reason = 'network';
      } else {
        // 和原生侧同一条规矩：只从「属于这条 id」的对象里取，避免拿到推荐流
        // 第一条别人的视频（2026-12-10 iPad 实测：重解析多少次都是同一支错片）。
        // 先走结构化 JSON（按 id 挑对象）；拿不到再退回按 id 裁文本窗口。
        final byJson = pickItemByJson(
          _extractUniversalData(text) ?? text,
          videoId,
        ) ?? pickItemByJson(text, videoId);
        if (byJson != null) {
          resolved = byJson;
          reason = 'ok';
        }
        final scoped = byJson != null ? null : _scopeToId(text, videoId);
        final playAddr = scoped == null ? null : _pickPlayAddr(scoped);
        if (playAddr != null && scoped != null) {
          resolved = ShortVideoResolved(
            url: playAddr,
            title: _pickString(scoped, 'desc') ?? '',
            author: _pickString(scoped, 'nickname') ?? '',
            cover: ShortVideo.thumbnailCover(
              _pickString(scoped, 'cover') ?? '',
            ),
            durationMs: _pickDurationMs(scoped),
            expiresAt: _expiresAt(playAddr),
            // 只从本条 id 的对象窗口里取，属于 id 校验通过。
            verified: true,
          );
          reason = 'ok';
        } else if (_looksBlocked(text)) {
          reason = 'blocked';
        } else {
          // 视频页里没有本条 id 的对象（整页只有推荐流）→ 换一条更准的路：
          // 去作者主页搜这一条（用户 2026-12-12 建议：主页里全是该作者作品，
          // 按 id 找比整页第一个准得多）。只有 author 看起来像 handle 时才走。
          final viaAuthor = await _fetchViaAuthorPage(videoId, cookie);
          if (viaAuthor != null) {
            resolved = viaAuthor;
            reason = 'ok';
          } else {
            reason = 'notfound';
          }
        }
      }
      final page = TikTokPageResult(
        resolved: resolved,
        cookies: cookies,
        pageBytes: pageBytes,
        pageMs: ms,
        reason: reason,
      );
      if (resolved != null) {
        _cache[videoId] = _CachedPage(page: page, at: DateTime.now());
      }
      if (status == 200 && cookies.isNotEmpty) {
        _cookieCache[videoId] = _CachedCookies(
          cookies: cookies,
          at: DateTime.now(),
        );
      }
      final names = cookies.keys.toList()..sort();
      DiagProbe.event('dart-resolve', <String, Object?>{
        'videoId': videoId,
        'pageBytes': pageBytes,
        'pageMs': ms,
        'cookieNames': names,
        // 只记「带没带 / 多长」，绝不把 cookie 值写进日志。空罐取页时
        // TikTok 会回一个不含 playAddr 的壳页（bytes 有值、pick 为空），
        // 没有这个字段就分不清是「页面没给」还是「我们没带登录态」。
        'sentCookieLen': cookie.length,
        'pick': resolved == null ? '' : 'camel',
        'playAddrHost': resolved == null
            ? ''
            : (Uri.tryParse(resolved.url)?.host ?? ''),
        'reason': reason,
        'status': status,
      });
      return page;
    } on TimeoutException {
      return _failed(videoId, 'network', sw, pageBytes, status, cookie.length);
    } on SocketException {
      return _failed(videoId, 'network', sw, pageBytes, status, cookie.length);
    } catch (_) {
      return _failed(videoId, 'network', sw, pageBytes, status, cookie.length);
    } finally {
      client.close(force: true);
    }
  }

  static TikTokPageResult _failed(
    String videoId,
    String reason,
    Stopwatch sw,
    int pageBytes,
    int status,
    int sentCookieLen,
  ) {
    final page = TikTokPageResult(
      pageBytes: pageBytes,
      pageMs: sw.elapsedMilliseconds,
      reason: reason,
    );
    DiagProbe.event('dart-resolve', <String, Object?>{
      'videoId': videoId,
      'pageBytes': pageBytes,
      'pageMs': page.pageMs,
      'cookieNames': const <String>[],
      'sentCookieLen': sentCookieLen,
      'pick': '',
      'playAddrHost': '',
      'reason': reason,
      'status': status,
    });
    return page;
  }

  /// 先从原始 `Set-Cookie` 头逐条收，再用 `response.cookies` 覆盖。
  ///
  /// `response.cookies` 遇到畸形 Set-Cookie 会整段抛异常；只靠它可能把
  /// `tt_chain_token` 一起丢掉。原始头先兜底，解析结果再覆盖掉引号等差异。
  static Map<String, String> _collectCookies(HttpClientResponse response) {
    final cookies = <String, String>{};
    for (final raw
        in response.headers[HttpHeaders.setCookieHeader] ?? const <String>[]) {
      final first = raw.split(';').first;
      final eq = first.indexOf('=');
      if (eq <= 0) continue;
      final name = first.substring(0, eq).trim();
      if (name.isEmpty) continue;
      cookies[name] = first.substring(eq + 1).trim();
    }
    try {
      for (final cookie in response.cookies) {
        if (cookie.name.isEmpty) continue;
        cookies[cookie.name] = cookie.value;
      }
    } catch (_) {}
    return cookies;
  }

  /// 把整页裁到「属于这条 id」的那个对象。
  ///
  /// 2026-12-10 iPad 实测：TikTok 每次重解析都拿到同一支别人的视频。
  /// `@i/video/<id>` 页里除了本条，常还嵌推荐流；整页取第一个 `playAddr`
  /// 就是推荐第一条。这里按 `"id":"<videoId>"` 起截一段（到下一个 `"id":`），
  /// 取不到就返回 null——宁可判「未解析」，也不播别人的。
  /// 结构化取对象：把响应体当 JSON 解析，递归找 `id/awemeId/itemId == videoId`
  /// 的那个 item，再从它的 `video.playAddr` / `play_addr.url_list` /
  /// `bitrateInfo[].PlayAddr.UrlList` 里取地址。
  ///
  /// 为什么不再用「按 `"id":"<id>"` 往后截 2 万字符」：对象里 `author`、`music`
  /// 各自也带 `"id"`，窗口常在 `video.playAddr` 之前就被切断——于是要么取不到、
  /// 要么落到别处，「偶尔对、多数错」就是这么来的（2026-12-12/14 用户实测）。
  ///
  /// 解析不出 JSON（页面是 HTML 壳）就返回 null，由调用方判未解析。
  /// 从 HTML 页面里抽 `__UNIVERSAL_DATA_FOR_REHYDRATION__` 的 JSON 文本。
  ///
  /// 2026-12-31 实测：TikTok 视频页是 HTML，结构化数据在
  /// `<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">`
  /// 里，整页 `jsonDecode` 必失败。抽出来再按 id 找 item。
  static String? _extractUniversalData(String html) {
    for (final marker in const <String>[
      'id="__UNIVERSAL_DATA_FOR_REHYDRATION__"',
      "id='__UNIVERSAL_DATA_FOR_REHYDRATION__'",
    ]) {
      final at = html.indexOf(marker);
      if (at < 0) continue;
      final gt = html.indexOf('>', at + marker.length);
      if (gt < 0) continue;
      final end = html.indexOf('</script>', gt + 1);
      if (end < 0) continue;
      final json = html.substring(gt + 1, end).trim();
      if (json.isNotEmpty) return json;
    }
    return null;
  }

  static ShortVideoResolved? pickItemByJson(String body, String videoId) {
    if (videoId.isEmpty) return null;
    Object? root;
    try {
      root = jsonDecode(body);
    } catch (_) {
      return null;
    }
    Map<String, dynamic>? found;
    void walk(Object? node) {
      if (found != null) return;
      if (node is Map) {
        for (final k in const ['id', 'awemeId', 'aweme_id', 'itemId', 'item_id']) {
          final v = node[k];
          if (v is String && v == videoId) {
            found = node.cast<String, dynamic>();
            return;
          }
        }
        for (final v in node.values) {
          walk(v);
        }
      } else if (node is List) {
        for (final v in node) {
          walk(v);
        }
      }
    }
    walk(root);
    final item = found;
    if (item == null) return null;
    final video = item['video'];
    if (video is! Map) return null;
    String? url;
    // camelCase：playAddr 直接是字符串，或 {UrlList:[...]}
    final camel = video['playAddr'];
    if (camel is String && camel.startsWith('http')) {
      url = camel;
    } else if (camel is Map) {
      final l = camel['UrlList'] ?? camel['urlList'];
      if (l is List) {
        url = l.whereType<String>().firstWhere(
          (e) => e.startsWith('http'),
          orElse: () => '',
        );
      }
    }
    // snake_case：play_addr.url_list
    url ??= () {
      final p = video['play_addr'];
      if (p is Map) {
        final l = p['url_list'];
        if (l is List) {
          return l.whereType<String>().firstWhere(
            (e) => e.startsWith('http'),
            orElse: () => '',
          );
        }
      }
      return null;
    }();
    // bitrateInfo[].PlayAddr.UrlList
    if (url == null || url.isEmpty) {
      final bits = video['bitrateInfo'];
      if (bits is List) {
        for (final b in bits) {
          if (b is! Map) continue;
          final pa = b['PlayAddr'];
          if (pa is! Map) continue;
          final l = pa['UrlList'];
          if (l is List) {
            final u = l.whereType<String>().firstWhere(
              (e) => e.startsWith('http'),
              orElse: () => '',
            );
            if (u.isNotEmpty) {
              url = u;
              break;
            }
          }
        }
      }
    }
    if (url == null || url.isEmpty) return null;
    final author = item['author'];
    final dur = video['duration'];
    return ShortVideoResolved(
      url: url,
      title: '${item['desc'] ?? ''}',
      author: author is Map
          ? '${author['nickname'] ?? author['uniqueId'] ?? ''}'
          : '',
      cover: ShortVideo.thumbnailCover(
        '${(video['cover'] is Map) ? ((video['cover'] as Map)['url_list'] is List ? ((video['cover'] as Map)['url_list'] as List).firstWhere((e) => e is String && e.startsWith('http'), orElse: () => '') : '') : (video['cover'] ?? '')}',
      ),
      durationMs: dur is num ? dur.toInt() : 0,
      expiresAt: _expiresAt(url),
      verified: true,
    );
  }

  /// 公开入口：[web.dart] 的网页兜底也要按 id 裁窗口。
  static String? scopeToId(String text, String videoId) =>
      _scopeToId(text, videoId);

  static String? _scopeToId(String text, String videoId) {
    if (videoId.isEmpty) return null;
    final needles = <String>[
      '"id":"$videoId"',
      '"id": "$videoId"',
      '"aweme_id":"$videoId"',
      '"awemeId":"$videoId"',
      '"itemId":"$videoId"',
    ];
    int best = -1;
    for (final needle in needles) {
      final at = text.indexOf(needle);
      if (at >= 0 && (best < 0 || at < best)) best = at;
    }
    if (best < 0) return null;
    final rest = text.substring(best);
    final window = rest.length > 20000 ? rest.substring(0, 20000) : rest;
    var from = 32;
    while (true) {
      final next = window.indexOf('"id":', from);
      if (next < 0) return window;
      final tail = window.substring(next + 5).trimLeft();
      if (tail.startsWith('"$videoId"')) {
        // 同一视频的 id（itemStruct 后紧跟 "video":{"id":"<同一 id>"}）不是
        // 新对象，继续往后找；否则窗口在 playAddr 之前就被切掉。
        from = next + 5;
        continue;
      }
      return window.substring(0, next);
    }
  }

  /// 从页面里取 `playAddr`（camelCase），反转义后要求是 http + `/video/tos/`。
  static String? _pickPlayAddr(String text) {
    for (final key in const <String>['playAddr', 'downloadAddr']) {
      for (final raw in _rawJsonStrings(text, key)) {
        final url = _jsonUnescape(raw).trim();
        if (_isPlayable(url)) return url;
      }
    }
    return null;
  }

  static bool _isPlayable(String url) {
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return false;
    }
    return url.contains('/video/tos/');
  }

  static String? _pickString(String text, String key) {
    for (final raw in _rawJsonStrings(text, key)) {
      final value = _jsonUnescape(raw).trim();
      if (value.isNotEmpty) return value;
    }
    return null;
  }

  /// 页面可能是原始 JSON，也可能把整段 JSON 塞进字符串（键和引号多一层 `\`）。
  static Iterable<String> _rawJsonStrings(String text, String key) sync* {
    final escaped = RegExp.escape(key);
    final raw = RegExp(
      '"' + escaped + r'"\s*:\s*"((?:[^"\\]|\\.)*)"',
    );
    for (final match in raw.allMatches(text)) {
      final value = match.group(1);
      if (value != null) yield value;
    }
    final nested = RegExp(
      r'\\"' + escaped + r'\\"\s*:\s*\\"((?:[^"\\]|\\\\.)*)\\"',
    );
    for (final match in nested.allMatches(text)) {
      final value = match.group(1);
      if (value != null) yield value;
    }
  }

  /// JSON 字符串反转义：`\u002F` → `/`、`\/` → `/`、`\u0026` → `&`。
  ///
  /// 页面有双重转义时一次解不干净，循环到不再变化为止（最多 3 轮）。
  static String _jsonUnescape(String raw) {
    var value = raw;
    for (var pass = 0; pass < 3; pass++) {
      final next = _unescapeOnce(value);
      if (next == value) break;
      value = next;
    }
    return value;
  }

  static String _unescapeOnce(String source) {
    final buffer = StringBuffer();
    for (var i = 0; i < source.length; i++) {
      final ch = source[i];
      if (ch != '\\' || i + 1 >= source.length) {
        buffer.write(ch);
        continue;
      }
      final next = source[i + 1];
      if (next == 'u' && i + 5 < source.length) {
        final code = int.tryParse(source.substring(i + 2, i + 6), radix: 16);
        if (code != null) {
          buffer.writeCharCode(code);
          i += 5;
          continue;
        }
      }
      switch (next) {
        case '/':
        case '"':
        case '\\':
          buffer.write(next);
          i++;
        case 'n':
          buffer.write('\n');
          i++;
        case 'r':
          buffer.write('\r');
          i++;
        case 't':
          buffer.write('\t');
          i++;
        case 'b':
          buffer.write('\b');
          i++;
        case 'f':
          buffer.write('\f');
          i++;
        default:
          buffer.write(ch);
      }
    }
    return buffer.toString();
  }

  static int _pickDurationMs(String text) {
    final match = RegExp(r'"duration"\s*:\s*(\d+)').firstMatch(text);
    if (match == null) return 0;
    final seconds = int.tryParse(match.group(1) ?? '');
    if (seconds == null || seconds <= 0) return 0;
    return seconds * 1000;
  }

  /// 直链过期时间（毫秒时间戳），取不到返回 0。
  static int _expiresAt(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return 0;
    for (final key in const <String>[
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
      return value > 100000000000 ? value : value * 1000;
    }
    return 0;
  }

  static bool _looksBlocked(String text) {
    final lower = text.toLowerCase();
    for (final marker in const <String>[
      'captcha',
      'verify',
      'access denied',
      'too many requests',
      'unusual traffic',
    ]) {
      if (lower.contains(marker)) return true;
    }
    return false;
  }

  static String _mergeCookie(String existing, String fresh) {
    final merged = <String, String>{};
    void absorb(String header) {
      for (final part in header.split(';')) {
        final item = part.trim();
        if (item.isEmpty) continue;
        final eq = item.indexOf('=');
        if (eq <= 0) continue;
        merged[item.substring(0, eq)] = item.substring(eq + 1);
      }
    }

    // 已有 cookie 优先（原生会话更权威），页面 cookie 只补缺失的名字。
    absorb(fresh);
    absorb(existing);
    return merged.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('; ');
  }

  static bool _hasCookie(String header, String name) {
    for (final part in header.split(';')) {
      if (part.trim().startsWith('$name=')) return true;
    }
    return false;
  }

  /// 作者主页路线：`https://www.tiktok.com/@<handle>`，仍按条目 id 裁窗口取地址。
  ///
  /// 只在 known handle（无空格、2~30 位字母数字下划线点）时走；否则返回 null。
  static Future<ShortVideoResolved?> _fetchViaAuthorPage(
    String videoId,
    String cookie,
  ) async {
    final handle = _authorHandle;
    if (handle == null || handle.isEmpty) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final uri = Uri.parse('https://www.tiktok.com/@$handle');
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.userAgentHeader, ShortVideoPlatform.tiktok.mobileUserAgent);
      request.headers.set(HttpHeaders.refererHeader, ShortVideoPlatform.tiktok.referer);
      if (cookie.isNotEmpty) request.headers.set(HttpHeaders.cookieHeader, cookie);
      final response = await request.close().timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) { await response.drain<void>(); return null; }
      final text = await response.transform(utf8.decoder).join();
      final scoped = _scopeToId(text, videoId);
      if (scoped == null) {
        DiagProbe.event('author-page-scope-miss', <String, Object?>{
          'videoId': videoId, 'handle': handle, 'pageBytes': text.length,
        });
        return null;
      }
      final url = _pickPlayAddr(scoped);
      if (url == null) return null;
      DiagProbe.event('author-page-hit', <String, Object?>{
        'videoId': videoId, 'handle': handle,
        'host': Uri.tryParse(url)?.host ?? '',
      });
      return ShortVideoResolved(
        url: url,
        title: _pickString(scoped, 'desc') ?? '',
        author: _pickString(scoped, 'nickname') ?? '',
        cover: ShortVideo.thumbnailCover(_pickString(scoped, 'cover') ?? ''),
        durationMs: _pickDurationMs(scoped),
        expiresAt: _expiresAt(url),
        verified: true,
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 当前要解析的作者 handle（由调用方在请求前设置；空表示未知）。
  static String? _authorHandle;
  static void setAuthorHint(String? handle) {
    final h = (handle ?? '').trim().replaceAll('@', '');
    _authorHandle = RegExp(r'^[A-Za-z0-9._]{2,30}$').hasMatch(h) ? h : null;
  }

}
