import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/pages/douyin/device.dart';
import 'package:PiliPlus/pages/douyin/diag_probe.dart';
import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/perf.dart';
import 'package:PiliPlus/pages/douyin/repo.dart';
import 'package:PiliPlus/pages/douyin/tiktok_android_webview.dart';
import 'package:PiliPlus/pages/douyin/tiktok_dart_resolver.dart';
import 'package:PiliPlus/pages/douyin/web_page.dart';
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
  static void Function(String body, String url)? onPayload;

  /// 原生那边的状态文字（页面加载、抓取进度、错误）。
  static void Function(String text)? onStatus;

  /// 用户关掉网页。
  static void Function()? onClosed;

  /// 页面兜底抓到的视频 id（DOM 里的 `/video/<id>` 链接）。
  ///
  /// 2026-12-27 用户实测：TikTok 收藏接口报「出错了」时一条 payload 都没有，
  /// 但页面卡片还在。这条旁路不依赖接口，直接从 DOM 拿 id 落库。
  static void Function(List<String> ids)? onDomIds;

  static void _ensureHandler() {
    if (_installed) return;
    _installed = true;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments;
      switch (call.method) {
        case 'payload':
          if (args is Map && args['body'] is String) {
            onPayload?.call(
              args['body'] as String,
              (args['url'] as String?) ?? '',
            );
          }
        case 'favState':
          // iOS 原生每 5 秒上报一次：href / 收藏 tab 候选数 / 是否命中收藏请求。
          if (args is Map) {
            DiagProbe.event('web-page-state', <String, Object?>{
              'platform': 'tiktok',
              'finalUrl': args['href'],
              'favTabCandidates': args['cand'],
              'favoritesHit': args['hit'],
              'tabClicked': args['clicked'],
              'seenCount': args['seen'],
              'bodyTextHead': args['text'],
            });
          }
        case 'domIds':
          if (args is Map && args['ids'] is List) {
            final ids = <String>[
              for (final e in (args['ids'] as List))
                if (e is String && e.isNotEmpty) e,
            ];
            if (ids.isNotEmpty) onDomIds?.call(ids);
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
    try {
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
    } on MissingPluginException {
      // Android 没有 piliplus/shortvideo_web 原生实现（整个通道层是空的）。
      // 以前这里直接抛出去，用户看到「打开网页失败：MissingPluginException」，
      // 连登录 TikTok 的机会都没有，也就拿不到 cookie。
      // 现在退回 Dart 侧的 flutter_inappwebview 页面（Android 已注册该插件）。
      lastPlayUrlError = 'no-native-channel';
      await DouyinWebPage.open(
        platform,
        knownCount: knownCount,
        loginFirst: loginFirst,
        autoStart: autoStart,
      );
      // 安卓网页走 Dart 路由，原生不会发 closed：这里补一次，让列表页重新
      // 读库并显示结论（否则「直连同步」结束后列表还停在旧条数）。
      onClosed?.call();
      return;
    }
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
      // 空串不能进缓存：用户刚在网页里登录，下一次必须重新读 cookie，
      // 否则 5 分钟内一直拿着登录前的空值。
      if (header.isNotEmpty) {
        _cookieCache[domain] = header;
        _cookieAt[domain] = DateTime.now();
      } else {
        _cookieCache.remove(domain);
        _cookieAt.remove(domain);
      }
      return header;
    } catch (_) {
      // 安卓没有原生通道：退回系统 CookieManager（Kotlin 通道 / inappwebview
      // 的登录态都落在同一份 android.webkit.CookieManager 里）。
      if (TikTokAndroidWebView.supported) {
        return TikTokAndroidWebView.cookie(domain);
      }
      return '';
    }
  }

  /// 原生网页 cookie 里有没有登录会话。
  ///
  /// 返回 `null` 表示当前平台没有原生通道（Android 走纯 Dart 兜底），
  /// 不能当成「未登录」处理。
  static Future<bool?> hasSession(String domain) async {
    if (domain.isEmpty) return null;
    _ensureHandler();
    try {
      return await _channel.invokeMethod<bool>('hasSession', {
        'domain': domain,
      });
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 让原生开一个离屏网页，把站点会话 cookie 续一次。
  ///
  /// WKWebView 的 cookie 只在真正加载网页时才会被站点重新下发；单纯读
  /// cookie 罐不会触发续期。返回刷新后是否已有会话，`null` 表示没有原生通道。
  static Future<bool?> refreshSession({
    required String domain,
    required String url,
    required String userAgent,
  }) async {
    if (domain.isEmpty || url.isEmpty) return null;
    _ensureHandler();
    try {
      final refreshed = await _channel.invokeMethod<bool>('refreshSession', {
        'domain': domain,
        'url': url,
        'userAgent': userAgent,
      });
      // 不管这次有没有会话，网页加载都可能轮换了 cookie 值：清掉缓存，
      // 下一次 cookieHeader 直接回原生读新值。
      _cookieAt.remove(domain);
      _cookieCache.remove(domain);
      return refreshed;
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  static final Map<String, DateTime> _sessionRefreshAt = {};

  /// 解析前确认会话：只有明确「没有会话」时才让原生续一次。
  ///
  /// 同一平台 2 分钟内只续一次：批量补元数据 / 连续粘贴时，未登录用户
  /// 不会每条都等一遍网页加载。
  static Future<bool> _refreshSessionIfNeeded(
    ShortVideoPlatform platform,
  ) async {
    final domain = platform.cookieDomainNeedle;
    final session = await hasSession(domain);
    if (session != false) return false;
    final at = _sessionRefreshAt[domain];
    if (at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 2)) {
      return false;
    }
    _sessionRefreshAt[domain] = DateTime.now();
    final refreshed = await refreshSession(
      domain: domain,
      url: platform.homeUrl,
      userAgent: platform.userAgent,
    );
    // 只有真的续出会话才算「已刷新」；否则让解析失败后再纠错一次，
    // 避免 cookie 写入稍慢时白白跳过重试。
    return refreshed == true;
  }

  /// 只丢掉某个站点的 cookie 缓存（含会话续期节流）。
  ///
  /// 网页登录回来 / 关掉网页时用：不连带清掉直链和评论缓存。
  static void clearCookieCacheFor(String domain) {
    if (domain.isEmpty) return;
    _cookieCache.remove(domain);
    _cookieAt.remove(domain);
    _sessionRefreshAt.remove(domain);
  }

  static void clearCookieCache() {
    _cookieCache.clear();
    _cookieAt.clear();
    _sessionRefreshAt.clear();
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
    // 纯 Dart 解析器也有自己的 20 分钟缓存；不清掉的话，播放失败后的
    // 「重新解析」会原样拿回同一个坏地址。只清 TikTok，抖音不碰。
    // 键必须与解析时一致：解析传的是 `resolveId`（TikTok = 条目 id），
    // 这里再用旧有的 `videoId` 会清不到真正那一格。
    if (video.platform == ShortVideoPlatform.tiktok.id &&
        video.resolveId.isNotEmpty) {
      TikTokDartResolver.clear(video.resolveId);
    }
  }

  /// 重新解析出来的直链，20 分钟内复用。
  static final Map<String, ShortVideoResolved> _playUrlCache = {};
  static final Map<String, DateTime> _playUrlAt = {};

  /// 最近一次直链解析失败的原因：
  /// `network`（网络）/ `login`（需要登录）/ `blocked`（风控或验证）/
  /// `empty`（页面正常但没有可播地址）/ `notfound`（解析不到）。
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
    String? detailId,
    required String userAgent,
    bool force = false,
    bool ensureLogin = false,
  }) {
    // 解析总预算：15s。
    //
    // iPad 上 TikTok 的页面常常没有「用户点的那条 id」的对象，于是候选页
    // （0/1/2）各 12s 超时 + Dart 兜底 8s/12s，用户要干等 30–40 秒才看到失败。
    // 这里给整条链路一个硬上限，超了立刻判「未解析」，先把体感救回来；
    // 后台那条原生解析即使later 返回也不会再影响 UI（future 已收尾）。
    return _resolvePlayUrl(
      platformId: platformId,
      videoId: videoId,
      detailId: detailId,
      userAgent: userAgent,
      force: force,
      ensureLogin: ensureLogin,
      retried: false,
    ).timeout(const Duration(seconds: 15), onTimeout: () {
      lastPlayUrlError = 'timeout';
      DiagProbe.event('resolve-budget-timeout', <String, Object?>{
        'platform': platformId,
        'videoId': videoId,
      });
      return null;
    });
  }

  /// [retried] 是内部标记：会话续期后只再解析一次，避免反复等网页。
  static Future<ShortVideoResolved?> _resolvePlayUrl({
    required String platformId,
    required String videoId,
    String? detailId,
    required String userAgent,
    required bool force,
    required bool ensureLogin,
    required bool retried,
  }) async {
    lastPlayUrlError = '';
    // 两条 id 语义不同，不能互相顶替：
    // - videoId 是 play_addr.uri，Dart 兜底拼 `aweme/v1/play/?video_id=` 用它；
    // - detailId 是 aweme / item id，iOS 原生详情页地址用它。
    // 只补元数据时 detailId 非空即可（此时没有 videoId，Dart 兜底拼不出地址，
    // 但原生通道能拿回标题/作者）。
    final nativeId = (detailId != null && detailId.isNotEmpty)
        ? detailId
        : videoId;
    if (videoId.isEmpty && nativeId.isEmpty) {
      lastPlayUrlError = 'notfound';
      return null;
    }
    final platform = ShortVideoPlatform.fromId(platformId);
    // 缓存键优先用条目 id（`nativeId` = aweme / item id），不用 `videoId`。
    //
    // `videoId` 在抖音上是 `play_addr.uri`、在 TikTok 历史上还错取过
    // `video.id`，两者都不是条目的唯一身份。2026-12-09 用户实测「点 A 播成 B」：
    // 一旦 `videoId` 与条目对不上，键就塌成同一个槽，谁先解析成功别的条目
    // 就读谁的地址。条目 id 才是唯一身份，键必须钉在它上面。
    final cacheKey = '$platformId:$nativeId';
    final at = _playUrlAt[cacheKey];
    if (!force &&
        at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 20)) {
      final cached = _playUrlCache[cacheKey];
      if (cached != null && cached.url.isNotEmpty) return cached;
    }
    // 用户主动粘贴 / 导入链接时，先把过期或缺失的网页会话续一次，
    // 再回视频页解析；后台补元数据不主动等这一次网页加载。
    var sessionRefreshed = false;
    if (ensureLogin && platform != null) {
      sessionRefreshed = await _refreshSessionIfNeeded(platform);
    }
    _ensureHandler();
    try {
      final raw = await _channel.invokeMethod<dynamic>('resolvePlayUrl', {
        'platform': platformId,
        // 原生详情页认 aweme / item id（detailId），不是 play_addr.uri。
        'videoId': nativeId,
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
            //
            // 注意：原生在 `video.cover` 缺失时会回退到 `origin_cover` /
            // `dynamic_cover`（ios/Runner/ShortVideoNative.swift:2357-2361），
            // 返回的只有一条 URL，Dart 侧分不出出处（同一 CDN、同一种变换串）。
            // 因此「补封面」链路不采信这里的 cover，只认解析链路的
            // `video.cover`（见 view.dart `_backfillMetaRound`）。这里保留原样
            // 只为「粘贴链接导入」那条老路径的既有行为不变。
            cover: ShortVideo.thumbnailCover(_metaText(raw['cover'])),
            durationMs: _metaInt(raw['durationMs']),
            // 原生能给出 CDN 的过期时间就带上；给不出就 0，再由下面从
            // URL 自己的签名参数里兜一层。两条都拿不到才算「未知」。
            expiresAt: _expiresAt(raw['expiresAt'], value),
            // 原生只有在「按条目 id 裁窗口取到」时才给 idVerified。
            verified: raw['idVerified'] == true,
          );
        }
        final detail = raw['reason'];
        if (detail is String) reason = detail;
      } else if (raw is String && raw.isNotEmpty) {
        // 兼容旧原生只返回 URL 的情况。
        resolved = ShortVideoResolved(url: raw);
      }
      // 原生给的地址也要过一道媒体校验：2026-12-08 实证（build 207 / iPad14,5）
      // 原生 `pickAnyCDN` 把一条 `www.tiktok.com` 的网页地址当成直链返回
      // （`pick=cdn`），Dart 侧照单全收交给 mpv → 打开的是 HTML，零字节、
      // `positionMs` 恒 0、`expiresIn=-1`，表现成「解析成功但播不了」。
      // 命中就当作没解析出来，走下面的兜底（长期接口 / 带 cookie 的网页）。
      if (resolved != null && resolved.url.isNotEmpty && !_isMediaAddress(resolved.url)) {
        DiagProbe.event('resolve-reject-page-url', <String, Object?>{
          'platform': platformId,
          'videoId': videoId,
          'host': Uri.tryParse(resolved.url)?.host ?? '',
          'path': Uri.tryParse(resolved.url)?.path ?? '',
        });
        resolved = null;
        if (reason.isEmpty) reason = 'empty';
      }
      // 原生返回也可能是「有地址、元数据全空」的空壳。
      //
      // 2026-12-09 用户截图：抖音收藏里几条条目有真标题，但作者空、时长
      // 显示 0:00、没有封面，点开是黑屏。这类条目地址本身也多半是空的：
      // 抖音长期接口 `aweme/v1/play/?video_id=` 对无效 id 回 **200 + 0 字节**，
      // 而这里的原生路径以前只被 `_isMediaAddress`（拒 HTML 页面地址）挡一道，
      // 零字节照样通过——那道校验以前只写在 Dart 兜底里（[_probePlayable]），
      // 原生成功返回这一条漏了。
      //
      // 只在「元数据明显不全」时探测：完整解析一定带标题 + 作者 + 时长，
      // 那类不做探测，免得每次起播/预取都多一次网络往返（6S 上很值钱）。
      if (resolved != null &&
          resolved.url.isNotEmpty &&
          (resolved.title.trim().isEmpty ||
              resolved.author.trim().isEmpty ||
              resolved.durationMs <= 0)) {
        final ok = await _probePlayable(
          resolved.url,
          userAgent,
          platform?.referer ?? '',
        );
        if (!ok) {
          DiagProbe.event('resolve-reject-empty-media', <String, Object?>{
            'platform': platformId,
            'videoId': videoId,
            'host': Uri.tryParse(resolved.url)?.host ?? '',
            'durationMs': resolved.durationMs,
          });
          resolved = null;
          if (reason.isEmpty) reason = 'empty';
        }
      }
      if (resolved == null || resolved.url.isEmpty) {
        var failure = _playReason(reason);
        // 登录态 / 风控失败：先让网页把会话续一次，再解析一次。
        // ensureLogin 已经在解析前续过的，不再重复等一遍网页。
        if (!retried &&
            platform != null &&
            (failure == 'login' || failure == 'blocked') &&
            !sessionRefreshed) {
          final session = await hasSession(platform.cookieDomainNeedle);
          // 明确没有会话时不用等网页加载，直接提示去登录。
          if (session != false) {
            final refreshed = await refreshSession(
              domain: platform.cookieDomainNeedle,
              url: platform.homeUrl,
              userAgent: platform.userAgent,
            );
            sessionRefreshed = true;
            // null = 没有原生通道（Android 兜底），别重复走一遍。
            if (refreshed == true) {
              final again = await _resolvePlayUrl(
                platformId: platformId,
                videoId: videoId,
                detailId: detailId,
                userAgent: userAgent,
                force: true,
                ensureLogin: false,
                retried: true,
              );
              if (again != null) return again;
              failure = _playReason(lastPlayUrlError);
            }
          }
        }
        // 没续期却仍被判 login、而 cookie 里确实有会话：更像页面文字误判，
        // 别再让已登录用户去登录。
        if (failure == 'login' && platform != null && !sessionRefreshed) {
          final session = await hasSession(platform.cookieDomainNeedle);
          if (session == true) failure = 'empty';
        }
        lastPlayUrlError = failure;
        // Android 没有 shortvideo_web 原生通道（见 _channel），invokeMethod 会
        // 抛 MissingPluginException，落到下面的 catch。但即使用别的方式走到这里，
        // 也先试一次纯 Dart 解析，别直接判死。
        if (platform == ShortVideoPlatform.tiktok && videoId.isNotEmpty) {
          final dart = await _resolveTiktokViaDart(
            videoId: videoId,
            cacheKey: cacheKey,
            force: force,
          );
          if (dart != null) return dart;
        }
        return _resolvePlayUrlFallback(
          platformId: platformId,
          videoId: videoId,
          cacheKey: cacheKey,
          nativeReason: lastPlayUrlError,
        );
      }
      _playUrlCache[cacheKey] = resolved;
      _playUrlAt[cacheKey] = DateTime.now();
      return resolved;
    } on MissingPluginException {
      // Android 侧没有实现 piliplus/shortvideo_web，开离屏网页解析这条路不存在。
      // 先走纯 Dart 页面解析（页面 cookie + camelCase playAddr）；只有它也失败，
      // 才落到长期播放接口兜底。
      lastPlayUrlError = 'no-native-channel';
      if (platform == ShortVideoPlatform.tiktok && videoId.isNotEmpty) {
        final dart = await _resolveTiktokViaDart(
          videoId: videoId,
          cacheKey: cacheKey,
          force: force,
        );
        if (dart != null) return dart;
      }
      return _resolvePlayUrlFallback(
        platformId: platformId,
        videoId: videoId,
        cacheKey: cacheKey,
        nativeReason: platform == ShortVideoPlatform.tiktok
            ? lastPlayUrlError
            : '',
      );
    } catch (_) {
      lastPlayUrlError = 'network';
      return null;
    }
  }

  /// 纯 Dart 解析 TikTok 视频页：页面 cookie + camelCase playAddr。
  ///
  /// 只作为原生通道不可用（MissingPluginException）或原生返回空时的兜底；
  /// iOS 原生成功时不会走到这里。
  ///
  /// 会先取一次 `tiktok.com` 的会话 cookie 再取页：208（iPad14,5）里
  /// `pageBytes=163003` 却 `pick=none`，就是空罐拿到播放器壳页的结果。
  /// cookie 以纯字符串传进 resolver，避免本文件与 resolver 互相 import 成环。
  static Future<ShortVideoResolved?> _resolveTiktokViaDart({
    required String videoId,
    required String cacheKey,
    required bool force,
  }) async {
    // 安卓优先走真 WebView：系统 CookieManager 带登录态，页面结构化 JSON 里
    // 按 id 挑对象；纯 Dart 抓页面在安卓拿不到 cookie（只有壳页）。
    if (TikTokAndroidWebView.supported) {
      // 先 headless inappwebview（插件已在本项目长期使用，最稳），
      // 再自写 Kotlin 通道兜底。
      var viaWebView = await TikTokAndroidWebView.resolveHeadless(
        videoId,
        userAgent: ShortVideoPlatform.tiktok.mobileUserAgent,
      );
      viaWebView ??= await TikTokAndroidWebView.resolve(
        videoId,
        userAgent: ShortVideoPlatform.tiktok.mobileUserAgent,
      );
      if (viaWebView != null && viaWebView.url.isNotEmpty) {
        _playUrlCache[cacheKey] = viaWebView;
        _playUrlAt[cacheKey] = DateTime.now();
        return viaWebView;
      }
    }
    var cookie = '';
    try {
      cookie = await cookieHeader(ShortVideoPlatform.tiktok.cookieDomainNeedle);
    } catch (_) {}
    final page = await TikTokDartResolver.resolve(
      videoId,
      force: force,
      cookie: cookie,
    );
    final resolved = page.resolved;
    if (resolved == null || resolved.url.isEmpty) {
      lastPlayUrlError = page.reason.isEmpty ? 'notfound' : page.reason;
      return null;
    }
    _playUrlCache[cacheKey] = resolved;
    _playUrlAt[cacheKey] = DateTime.now();
    return resolved;
  }

  /// 纯 Dart 兜底：不开网页，直接用 videoId 拼长期播放接口。
  ///
  /// 这条路不依赖 WKWebView/WebView，所以 Android 也能用。TikTok 的
  /// `aweme/v1/play/` 只认 App UA（见 tiktokAppUserAgent），抖音认网页 UA。
  /// 能连通就直接交给播放器流式播放，不落盘。
  ///
  /// 注意：TikTok 的 `aweme/v1/play/` 四个域名实测全返回 HTTP 400，只是
  /// 最后兜底，排在 [TikTokDartResolver] 之后，不要再往里加域名或重试。
  static Future<ShortVideoResolved?> _resolvePlayUrlFallback({
    required String platformId,
    required String videoId,
    required String cacheKey,
    required String nativeReason,
  }) async {
    final platform = ShortVideoPlatform.fromId(platformId);
    if (platform == null) return null;
    // 兜底只会拼 `aweme/v1/play/?video_id=`，认的是 play_addr.uri。
    // 只补元数据（只有 detailId、没有 videoId）时这里拼不出可用地址，
    // 直接返回 null，别拿 aweme id 去拼一条注定 400 的 URL。
    if (videoId.isEmpty) return null;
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
        // 这条兜底只能拼出地址，给不出标题/作者/封面/时长。
        // 标 metaIncomplete，导入路径据此走「只拿到地址」的提示，
        // 不再把空元数据当成完整解析结果落库。
        final resolved = ShortVideoResolved(
          url: url,
          expiresAt: 0,
          metaIncomplete: true,
        );
        _playUrlCache[cacheKey] = resolved;
        _playUrlAt[cacheKey] = DateTime.now();
        DiagProbe.event('resolve-fallback', <String, Object?>{
          'platform': platformId,
          'videoId': videoId,
          'host': Uri.tryParse(url)?.host ?? '',
          'uaKind': ua.contains('musically') ? 'app' : 'web',
          'hasCookie': _sessionCookie.isNotEmpty,
          'metaIncomplete': true,
        });
        return resolved;
      }
    }
    // 长期接口全挂时（实测 tiktokv 四个域名都回 400 JSON），如果用户在
    // WebView 里登录过，就用带 cookie 的网页播放页去要一条新鲜直链。
    if (_sessionCookie.isNotEmpty) {
      final viaPage = await _resolveViaWebPage(
        platform: platform,
        videoId: videoId,
      );
      if (viaPage != null && viaPage.isNotEmpty) {
        // 同 _resolvePlayUrlFallback：只有地址、没有元数据。
        final resolved = ShortVideoResolved(
          url: viaPage,
          expiresAt: 0,
          metaIncomplete: true,
          // 网页兜底已按本条 id 裁过窗口，属于 id 校验通过。
          verified: true,
        );
        _playUrlCache[cacheKey] = resolved;
        _playUrlAt[cacheKey] = DateTime.now();
        DiagProbe.event('resolve-via-page', <String, Object?>{
          'platform': platformId,
          'videoId': videoId,
          'host': Uri.tryParse(viaPage)?.host ?? '',
          'hasCookie': true,
          'metaIncomplete': true,
        });
        return resolved;
      }
    }
    // 兜底探测也失败时保留原生给的原因：login / blocked / network / empty
    // 比笼统的 fallback-all-failed 更有指导性。
    lastPlayUrlError =
        nativeReason.isEmpty ? 'fallback-all-failed' : nativeReason;
    return null;
  }

  /// 带 cookie 请求视频页，从 HTML / 内嵌 JSON 里抠出 playAddr 直链。
  ///
  /// 这是 Android 上「有登录态但没有原生通道」时唯一能拿到新鲜直链的路：
  /// 长期接口已死、收藏里的旧直链早过期，只有网页本身会下发新的签名地址。
  static Future<String?> _resolveViaWebPage({
    required ShortVideoPlatform platform,
    required String videoId,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final path = platform == ShortVideoPlatform.tiktok
          ? 'https://www.tiktok.com/@i/video/$videoId'
          : 'https://www.douyin.com/video/$videoId';
      final request = await client.getUrl(Uri.parse(path));
      request.headers.set(HttpHeaders.userAgentHeader, platform.userAgent);
      request.headers.set(HttpHeaders.refererHeader, platform.referer);
      request.headers.set(HttpHeaders.cookieHeader, _sessionCookie);
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      if (response.statusCode != 200) {
        await response.drain<void>();
        return null;
      }
      final text = await response.transform(utf8.decoder).join();
      // TikTok 只认「属于本条 id」的那段：整页第一个 playAddr 往往是推荐流
      // 第一条，直接拿来就是播成别人的视频（2026-12-12 用户复测仍是稳定串台）。
      if (platform == ShortVideoPlatform.tiktok) {
        final scoped = TikTokDartResolver.scopeToId(text, videoId);
        if (scoped == null) {
          DiagProbe.event('webpage-scope-miss', <String, Object?>{
            'videoId': videoId,
            'pageBytes': text.length,
          });
          return null;
        }
        return _pickPlayAddr(scoped, platform);
      }
      return _pickPlayAddr(text, platform);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 从页面文本里挑第一个像播放地址的 URL。
  ///
  /// TikTok 的 `playAddr` / 抖音的 `play_addr.url_list` 都是 JSON 里的字符串，
  /// 页面可能内嵌成转义形式（`\u002F`、`\/`），所以先把转义还原再匹配。
  static String? _pickPlayAddr(String raw, ShortVideoPlatform platform) {
    var text = raw;
    if (text.contains(r'\u002F') || text.contains(r'\/')) {
      text = text
          .replaceAll(r'\u002F', '/')
          .replaceAll(r'\u002f', '/')
          .replaceAll(r'\/', '/');
    }
    final patterns = platform == ShortVideoPlatform.tiktok
        ? <RegExp>[
            RegExp(r'"playAddr"\s*:\s*"(https:[^"]+)"'),
            RegExp(r'"downloadAddr"\s*:\s*"(https:[^"]+)"'),
          ]
        : <RegExp>[
            RegExp(r'"play_addr"\s*:\s*\{[^}]*?"url_list"\s*:\s*\[\s*"(https:[^"]+)"'),
            RegExp(r'"playApi"\s*:\s*"(https:[^"]+)"'),
          ];
    for (final re in patterns) {
      final m = re.firstMatch(text);
      if (m != null) {
        final url = m.group(1);
        if (url == null || !url.startsWith('http')) continue;
        // 页面主机不是媒体主机。2026-12-08 实证：原生 `pickAnyCDN` 全量扫页面
        // 文本，把一条 `www.tiktok.com/...` 的网页地址当成直链交出去，mpv 打开
        // 的是 HTML（零字节、positionMs 恒 0），表现成「解析成功但播不了」。
        // 这里同样拦一道：站点自己的页面域名、且不是 `aweme/v1/play/` → 丢弃。
        // 注意不能按域名后缀一刀切：TikTok 真 CDN 是
        // `v16-webapp-prime.us.tiktok.com`，抖音真接口是
        // `www.iesdouyin.com/aweme/v1/play/`，两者都必须放行。
        if (!_isMediaAddress(url)) continue;
        return url;
      }
    }
    return null;
  }

  /// 站点页面主机（非媒体），命中且不是播放接口即判为非媒体地址。
  static const Set<String> _pageHosts = <String>{
    'www.tiktok.com',
    'm.tiktok.com',
    'www.douyin.com',
    'm.douyin.com',
    'www.iesdouyin.com',
  };

  static bool _isMediaAddress(String url) {
    final uri = Uri.tryParse(url);
    final host = uri?.host.toLowerCase() ?? '';
    if (host.isEmpty) return false;
    if (!_pageHosts.contains(host)) return true;
    return uri!.path.contains('aweme/v1/play');
  }

  static String _playReason(String reason) {
    switch (reason) {
      case 'login':
      case 'blocked':
      case 'network':
      case 'empty':
      case 'notfound':
        return reason;
      default:
        return 'notfound';
    }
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
      final statusOk =
          response.statusCode == 200 || response.statusCode == 206;
      // 必须真的读到至少 1 个字节才算可播。
      //
      // 2026-12-09 实证：抖音长期接口 `aweme/v1/play/?video_id=` 对无效/过期 id
      // 返回 **HTTP 200 + content-length: 0 + 无 Content-Type**（两个域名
      // iesdouyin / snssdk 都一样）。旧判据只看「200 且 mime 不含 html」——
      // 空响应的 mime 是 ''，不含 html，于是被判成「可播」，把一条 0 字节地址
      // 存进收藏。表现就是用户看到的：标题/作者/封面/时长全空、播放黑屏、
      // 缓存只有 2 秒音频然后回头重播。
      //
      // 现在要求 content-length > 0（若有该头）且实际读到的字节数 > 0。
      final declared = response.contentLength;
      var readBytes = 0;
      try {
        await for (final chunk in response) {
          readBytes += chunk.length;
          // 只确认能出流，不把整段视频拉下来。
          if (readBytes > 0) break;
        }
      } catch (_) {
        // 读到一半断开：已读到的字节数仍然有效，交给下面的判断。
      }
      final ok = statusOk &&
          !mime.contains('html') &&
          declared != 0 &&
          readBytes > 0;
      if (!ok) {
        DiagProbe.event('probe-not-playable', <String, Object?>{
          'host': Uri.tryParse(url)?.host ?? '',
          'status': response.statusCode,
          'declared': declared,
          'read': readBytes,
          'mime': mime,
        });
      }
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

  /// 从 WebView 抓到的响应体里解析条目并落库（Android 兜底链路用）。
  ///
  /// 与 iOS 原生走的是**同一个解析器**（[ShortVideoParser.parseIncremental]），
  /// 所以两端存下来的收藏结构完全一致，WebDAV 同步也能互通。
  /// 返回本次新增条数。
  /// 收藏夹接口的特征：TikTok 是 `/api/favorite/item_list`，
  /// 抖音是 `listcollection` / `collection`。
  ///
  /// 2026-12-15 用户实测：解析显示 120 多条，回列表只有十几条，而且**全都不是
  /// 他收藏夹里的视频**。根因是 hook 只要响应体里带 playAddr 就回传——安卓打开
  /// 网页后停在的是推荐流（For You），于是把推荐流前十几条当收藏入库了。
  /// 现在只认收藏夹接口：来源 URL 不在白名单里就整段丢弃，并记
  /// `ingest-rejected-source` 方便诊断核对。
  static bool isFavoritesSource(String url, ShortVideoPlatform platform) {
    if (url.isEmpty) return false;
    final u = url.toLowerCase();
    if (platform == ShortVideoPlatform.tiktok) {
      // 2026-12-18 6S 诊断实锤：TikTok 网页「收藏」用的是
      // **/api/user/collect/item_list**（collect，不是 collect**ion**）。
      // 之前只认 /api/favorite 和 /collection，于是 17 条真收藏全被误拒。
      return u.contains('/api/favorite') ||
          u.contains('/api/user/collect') ||
          // TikTok 收藏「合集」里的条目走 /api/mix/item_list；合集列表本身
          // 也带 collect 路径。2026-12-27 用户收藏页改版成「作品 / 合集」。
          u.contains('/api/mix/item_list') ||
          u.contains('/collection');
    }
    return u.contains('listcollection') ||
        u.contains('collection') ||
        u.contains('favorite_collection');
  }

  /// 本次抓取的累计统计（供「共解析 / 入库 / 跳过」播报与诊断用）。
  static int ingestAddedTotal = 0;
  static int ingestSkippedTotal = 0;
  static int ingestRejectedTotal = 0;
  static int ingestCrossPlatformTotal = 0;

  /// 每个平台各入库多少 —— 诊断里一眼看出「tiktok 抓到没有、douyin 抓到没有」。
  static final Map<String, int> ingestAddedByPlatform = <String, int>{};

  static void resetIngestTotals() {
    ingestAddedTotal = 0;
    ingestSkippedTotal = 0;
    ingestRejectedTotal = 0;
    ingestCrossPlatformTotal = 0;
    ingestAddedByPlatform.clear();
  }

  /// 页面实际来自哪个平台（按 host 判），用于挡住「tiktok 页面抓到抖音数据」
  /// 这类跨桶写入。
  static String _hostPlatform(String url) {
    final host = (Uri.tryParse(url)?.host ?? '').toLowerCase();
    if (host.contains('tiktok')) return 'tiktok';
    if (host.contains('douyin') ||
        host.contains('iesdouyin') ||
        host.contains('snssdk')) {
      return 'douyin';
    }
    return '';
  }

  static int ingestCapturedBody({
    required String body,
    required ShortVideoPlatform platform,
    String sourceUrl = '',
  }) {
    if (body.isEmpty) return 0;
    // 跨平台响应一律不写：页面 host 与目标平台不符 → 记 rejected-crossplatform。
    final hostPlatform = _hostPlatform(sourceUrl);
    if (hostPlatform.isNotEmpty && hostPlatform != platform.id) {
      ingestCrossPlatformTotal++;
      DiagProbe.event('ingest-rejected-crossplatform', <String, Object?>{
        'target': platform.id,
        'hostPlatform': hostPlatform,
        'url': sourceUrl.length > 160 ? sourceUrl.substring(0, 160) : sourceUrl,
        'items': ShortVideoParser.countItems(body),
        'total': ingestCrossPlatformTotal,
      });
      return 0;
    }
    if (!isFavoritesSource(sourceUrl, platform)) {
      final items = ShortVideoParser.countItems(body);
      ingestRejectedTotal += items;
      DiagProbe.event('ingest-rejected-source', <String, Object?>{
        'platform': platform.id,
        'url': sourceUrl.length > 160 ? sourceUrl.substring(0, 160) : sourceUrl,
        'bytes': body.length,
        // 这份响应里有几条被丢掉了（不是收藏夹接口 → 一律不写库）。
        'rejectedItems': items,
        'rejectedTotal': ingestRejectedTotal,
      });
      return 0;
    }
    final existing = ShortVideoRepo.load(platform);
    final knownKeys = existing.map((e) => e.key).toSet();
    final result = ShortVideoParser.parseIncremental(
      body,
      platform,
      knownKeys: knownKeys,
    );
    if (result.videos.isEmpty) {
      if (result.parsed > 0) {
        DiagProbe.event('ingest-dropped', <String, Object?>{
          'platform': platform.id,
          'items': ShortVideoParser.countItems(body),
          'parsed': result.parsed,
          'shape': ShortVideoParser.describeFirstItem(body),
          'bodyHead': body.length > 300 ? body.substring(0, 300) : body,
        });
      }
      return 0;
    }
    ShortVideoRepo.unmarkDeleted(
      platform,
      result.videos.map((e) => e.key).toList(),
    );
    // 抓取到的直链是本机页面会话签发的，打上本机标记：同步到别的设备后
    // 对方一看 device 不是自己就会重新解析，而不是拿这条去撞 403。
    final ingested = result.videos
        .map(
          (e) => e.copyWith(
            playUrlDevice: e.playUrl.isNotEmpty ? ShortVideoDevice.id : null,
          ),
        )
        .toList();
    ShortVideoRepo.save(platform, <ShortVideo>[...existing, ...ingested]);
    ingestAddedTotal += result.videos.length;
    ingestSkippedTotal += result.skipped;
    ingestAddedByPlatform[platform.id] =
        (ingestAddedByPlatform[platform.id] ?? 0) + result.videos.length;
    DiagProbe.event('${platform.id}-favorites', <String, Object?>{
      'added': result.videos.length,
      'addedSoFar': ingestAddedByPlatform[platform.id],
      'skipped': result.skipped,
    });
    // 逐条记 id：这份响应来自收藏夹接口，所以里面的条目就是收藏。
    // 用户要能「按 id 核对这确实是我收藏的那些」，这行就是证据。
    final verifiedIds = result.videos
        .take(200)
        .map((v) => '${v.platform}:${v.id}')
        .toList(growable: false);
    DiagProbe.event('favorites-verified', <String, Object?>{
      'platform': platform.id,
      'count': result.videos.length,
      'ids': verifiedIds,
      'sourceUrl': sourceUrl.length > 160
          ? sourceUrl.substring(0, 160)
          : sourceUrl,
    });
    DiagProbe.event('ingest-captured', <String, Object?>{
      'platform': platform.id,
      'added': result.videos.length,
      'skipped': result.skipped,
      'sourceHost': Uri.tryParse(sourceUrl)?.host ?? '',
      'addedTotal': ingestAddedTotal,
      'skippedTotal': ingestSkippedTotal,
      'rejectedTotal': ingestRejectedTotal,
    });
    return result.videos.length;
  }

  /// 缓存网页登录 cookie（Android 侧从 WebView 的 CookieManager 取出来）。
  ///
  /// 只存在内存里给播放/缓存链路用，不写日志、不落盘——cookie 值绝不进诊断包
  /// （沿用既有约束：日志只记名字和长度）。
  static void cacheCookie(String cookie) {
    _sessionCookie = cookie;
  }

  /// 当前可用的网页 cookie。Android 上由 WebView 登录后写入；
  /// iOS 上原生通道自己管理，这里返回空串即可。
  static String get sessionCookie => _sessionCookie;

  static String _sessionCookie = '';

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
      // 页面自己发出了收藏接口请求 → 告诉 driver「已经命中」，别再重复点 tab。
      try {
        if (String(url).indexOf('/api/favorite') >= 0
            || String(url).indexOf('/api/user/collect') >= 0
            || String(url).indexOf('/api/mix/item_list') >= 0
            || String(url).indexOf('collection') >= 0) {
          window.__kumoneFavHit = true;
        }
      } catch (e) {}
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
  return """
(function () {
  if (window.__kumoneDriver) { return; }
  var TITLES = [$titles];
  var KNOWN = $knownCount;
  var idleRounds = 0;
  var lastHeight = 0;
  var tries = 0;

  function norm(s) {
    return (s || '').replace(/[\s\u00a0]+/g, '').toLowerCase();
  }
  function hit(text) {
    var t = norm(text).replace(/^[0-9]+/, '');
    for (var i = 0; i < TITLES.length; i++) {
      var n = norm(TITLES[i]);
      if (!n) continue;
      if (t === n || t.indexOf(n) === 0) return true;
    }
    return false;
  }
  function clickEl(el) {
    try { el.scrollIntoView({block: 'center'}); } catch (e) {}
    try { el.click(); } catch (e) {}
    try {
      ['pointerdown', 'mousedown', 'pointerup', 'mouseup'].forEach(function (t) {
        el.dispatchEvent(new MouseEvent(t, {bubbles: true, cancelable: true, view: window}));
      });
    } catch (e) {}
    return true;
  }
  // 1) 属性直命中（TikTok/抖音 tab 常带 data-e2e / aria-label / href）
  function clickByAttribute() {
    var sels = [
      '[data-e2e*="favor" i]',
      '[data-e2e*="collection" i]',
      '[aria-label*="favor" i]',
      '[aria-label*="\u6536\u85cf"]',
      'a[href*="favorite"]',
      'a[href*="showTab=favor"]',
      'a[href*="collection"]',
      '[role="tab"]'
    ];
    for (var i = 0; i < sels.length; i++) {
      var list = document.querySelectorAll(sels[i]);
      for (var j = 0; j < list.length; j++) {
        var el = list[j];
        if (hit(el.textContent) || hit(el.getAttribute('aria-label') || '')) {
          return clickEl(el);
        }
      }
    }
    return false;
  }
  // 2) 文本模糊：整页可点元素里找「收藏/Favorites」这类标签
  function clickByText() {
    var nodes = document.querySelectorAll('a,button,li,[role="tab"],div,span');
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      if (el.children && el.children.length > 3) continue;
      if (hit(el.textContent)) {
        return clickEl(el);
      }
    }
    return false;
  }

  // 3) 合集：TikTok 收藏页有「作品 / 合集」两个子 tab。作品为空或报错时
  // 点合集，再把每个合集的链接收集起来（原生逐个进入合集抓取）。
  function clickCollectionsTab() {
    var nodes = document.querySelectorAll('a,button,div,span,[role="tab"]');
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      if (el.children && el.children.length > 3) continue;
      var t = norm(el.textContent);
      if (!t) continue;
      if (t.indexOf('\u5408\u96c6') === 0 || t.indexOf('collection') === 0) {
        return clickEl(el);
      }
    }
    return false;
  }
  function collectCollectionLinks() {
    try {
      var links = document.querySelectorAll('a[href*="/collection/"]');
      var arr = [];
      var seen = {};
      for (var i = 0; i < links.length; i++) {
        var h = links[i].href || '';
        if (!h || seen[h]) continue;
        seen[h] = 1;
        arr.push(h);
      }
      // 卡片可能不是 <a>（是带 onClick 的 div）：从页面 HTML 里扫合集链接兜底。
      if (arr.length === 0) {
        try {
          var html = document.documentElement.innerHTML || '';
          var re = /https?:\/\/www\.tiktok\.com\/@[^"'\s<>]+\/collection\/[^"'\s<>]+/g;
          var m;
          while ((m = re.exec(html)) && arr.length < 24) {
            if (seen[m[0]]) continue;
            seen[m[0]] = 1;
            arr.push(m[0]);
          }
        } catch (e) {}
      }
      if (arr.length > 0) {
        window.__kumoneCollections = arr;
      }
    } catch (e) {}
  }

  window.__kumoneDriver = setInterval(function () {
    try {
      tries++;
      // 页面自己报错（接口 5xx / 风控）：记下来，让诊断能一眼看出「接口没数据」。
      try {
        var bodyText = (document.body.innerText || '');
        if (/出错了|很抱歉|Something went wrong|Please try again/i.test(bodyText)) {
          window.__kumoneFavError = true;
          // 报错页上有「刷新」按钮：自动点一次（最多 2 次），很多情况刷新即恢复。
          if ((window.__kumoneRetries || 0) < 2 && tries % 5 === 0) {
            var btn = null;
            var cands = document.querySelectorAll('button,[role="button"],a');
            for (var bi = 0; bi < cands.length; bi++) {
              var bt = norm(cands[bi].textContent);
              if (bt === '\u5237\u65b0' || bt === 'retry' || bt === '\u91cd\u8bd5') {
                btn = cands[bi];
                break;
              }
            }
            if (btn) {
              window.__kumoneRetries = (window.__kumoneRetries || 0) + 1;
              try { btn.click(); } catch (e) {}
            }
          }
        }
      } catch (e) {}
      // 页面自己发出过收藏接口请求（hook 里置位）就不再点，避免反复跳。
      if (!window.__kumoneFavHit) {
        var clicked = clickByAttribute() || clickByText();
        if (clicked) {
          window.__kumoneClickedTab = true;
        }
      }
      // TikTok 收藏改版成「作品 / 合集」两个子 tab（2026-12-27 用户截图：
      // 作品 0 / 合集 7，作品区还报「出错了」）。只有作品区没抓到东西时才
      // 切到合集，别把有数据的作品页切走。
      var noFavYet = !window.__kumoneFavHit
        && (window.__kumoneSeenCount || 0) === 0;
      if (tries >= 6 && noFavYet && !window.__kumoneClickedCollections) {
        if (clickCollectionsTab()) {
          window.__kumoneClickedCollections = true;
        }
      }
      if (window.__kumoneClickedCollections) {
        collectCollectionLinks();
      }
      var height = document.body.scrollHeight;
      if (height === lastHeight) {
        idleRounds = idleRounds + 1;
      } else {
        idleRounds = 0;
        lastHeight = height;
      }
      var hasCollections = window.__kumoneCollections
        && window.__kumoneCollections.length > 0;
      if (idleRounds >= 6 && (window.__kumoneFavHit || hasCollections)) {
        clearInterval(window.__kumoneDriver);
        window.__kumoneDriver = null;
        return;
      }
      if (idleRounds >= 16) {
        clearInterval(window.__kumoneDriver);
        window.__kumoneDriver = null;
        return;
      }
      if (KNOWN > 0 && window.__kumoneSeenCount >= KNOWN && idleRounds >= 2) {
        clearInterval(window.__kumoneDriver);
        window.__kumoneDriver = null;
        return;
      }
      window.scrollTo(0, height);
    } catch (e) {}
  }, 1200);
})();
""";
}

/// 页面兜底：从 DOM 里收集视频卡片链接（`/video/<id>`），返回 JSON 数组字符串。
///
/// 2026-12-27：TikTok 收藏接口整页报「出错了」时一条 payload 都没有，但页面
/// 卡片还在。这条旁路不依赖接口，把 id 直接交回 Dart 落库（播放时按 id 现解析）。
String domIdsJs() => r"""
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
""";
