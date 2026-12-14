import 'dart:async' show Timer, unawaited;
import 'dart:io' show File;

import 'package:PiliPlus/pages/douyin/cache.dart';
import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/playlist.dart';
import 'package:PiliPlus/pages/douyin/queue.dart';
import 'package:PiliPlus/pages/douyin/repo.dart';
import 'package:PiliPlus/pages/douyin/web.dart';

/// 播放列表 / 正在播的后台落盘器。
///
/// 签名直链会过期，TikTok 尤其容易隔天就 403；只有本地文件才算「随时能播的
/// 收藏」。这里串行把播放列表和最近起播的条目补下到持久目录，不阻塞收藏页
/// 刷新。收藏夹本身不再全量预下载——6S 只有 16G，收藏越多越会吃光磁盘。
abstract final class ShortVideoAutoCache {
  static bool _running = false;
  static bool _pending = false;
  static Timer? _retryTimer;

  /// 上次读取开关的时间，避免每次 schedule 都读一遍 GStorage。
  static bool? _enabledCache;

  /// 自动缓存是否开启。默认关：6S 只有 16G，清完缓存必须真的清干净。
  static bool get enabled {
    final cached = _enabledCache;
    if (cached != null) return cached;
    return _enabledCache = ShortVideoRepo.loadAutoCache();
  }

  static void setEnabled(bool value) {
    _enabledCache = value;
    ShortVideoRepo.saveAutoCache(value);
    if (!value) {
      // 关掉时把在途的重试也一并停掉，否则 90s 后还会自己再跑一轮。
      _retryTimer?.cancel();
      _retryTimer = null;
      _pending = false;
      _attempts.clear();
    }
  }

  /// 每条失败次数：坏条目不能无限重试把电和流量耗光。
  static final Map<String, int> _attempts = {};
  static const int maxAttempts = 8;

  /// 每条最后一次失败原因。以前只有「0/37」这种数字，看不出是 403、
  /// 网页当视频、还是地址全空；把原因带进体检结果才能定位。
  static final Map<String, String> _errors = {};

  static int lastFailed = 0;
  static int lastDoneAt = 0;

  /// 按平台收集待缓存条目；[platform] 为空时返回全部（合并播放列表里的）。
  ///
  /// 分开收集是为了让两个平台的自动缓存互不干扰：抖音的下载失败/被淘汰
  /// 不会牵动 TikTok 的队列，反之亦然。
  static List<ShortVideo> collectVideos({String platform = ''}) {
    final byKey = <String, ShortVideo>{};
    // 正在播 / 刚播过的条目优先，容量不够时也要先保住它们。
    final recent = _recentKeys();
    if (recent.isNotEmpty) {
      for (final video in ShortVideoRepo.loadAll()) {
        if (platform.isNotEmpty && video.platform != platform) continue;
        if (!recent.contains(video.key)) continue;
        byKey.putIfAbsent(video.key, () => video);
      }
    }
    // 播放列表是用户明确要连着播的，整份都值得落盘。
    for (final item in ShortVideoPlaylistRepo.load()) {
      final video = item.short;
      if (video == null) continue;
      if (platform.isNotEmpty && video.platform != platform) continue;
      byKey.putIfAbsent(video.key, () => video);
    }
    return byKey.values.toList(growable: false);
  }

  /// 最近起播的 key（最多两条）：第一条是正在播，第二条是刚播过的。
  ///
  /// 顺序由 [ShortVideoMediaCache.localPath] 在播放解析入口显式维护，
  /// 不再从 [ShortVideoPlayStats] 的 Set 尾部推断（重复 add 不会重排）。
  static List<String> _recentKeys() =>
      ShortVideoMediaCache.recentPlaybackKeys(2);

  /// 先更新保护名单再单独下载：下载成功后顺手清理不受保护的旧文件。
  ///
  /// 开关关闭时仍会刷新保护名单并压一次上限——这两步只做「淘汰」，
  /// 不会把任何视频写回磁盘，清完缓存之后目录不会自己长回来。
  static void refreshProtection() {
    final videos = collectVideos();
    ShortVideoMediaCache.protect(
      videos.map((video) => video.key),
      keep: _recentKeys(),
    );
    // 旧版本可能已经把整个收藏夹落了盘；这里立刻压一次，不必等下一次下载。
    unawaited(ShortVideoMediaCache.enforceLimit());
  }

  static void schedule() {
    // 关掉时连保护名单都不刷：只做「删除」，不做「补回」。
    if (!enabled) return;
    if (_running) {
      _pending = true;
      return;
    }
    _running = true;
    unawaited(_run().whenComplete(() {
      _running = false;
      if (_pending) {
        _pending = false;
        schedule();
      }
    }));
  }

  static Future<void> _run() async {
    final all = collectVideos();
    final keep = _recentKeys();
    ShortVideoMediaCache.protect(
      all.map((video) => video.key),
      keep: keep,
    );
    // 先按机型硬上限清一轮，别让旧缓存挤占新条目的空间。
    // prune 内部已经按平台分别压，这里不用再分。
    await ShortVideoMediaCache.enforceLimit();
    // 两个平台分开下：各算各的占用、各比各的上限。混在一起算的话，
    // 抖音那批长期可用的缓存会被 TikTok 反复过期的条目挤掉。
    var failed = 0;
    for (final platform in const ['douyin', 'tiktok']) {
      final videos = all
          .where((video) => video.platform == platform)
          .toList(growable: false);
      if (videos.isEmpty) continue;
      final limit = ShortVideoMediaCache.platformLimitBytes(platform);
      final sizes = await ShortVideoMediaCache.sizeByPlatform();
      var used = sizes[platform] ?? 0;
      for (final video in videos) {
        if (used >= limit && !keep.contains(video.key)) break;
        // 单条失败绝不能中断整批：以前一个 403 会让后面的收藏全部不下。
        try {
          if (await ShortVideoMediaCache.localPath(
                video,
                track: false,
              ) !=
              null) {
            _attempts.remove(video.key);
            continue;
          }
          if ((_attempts[video.key] ?? 0) >= maxAttempts) continue;
          final result = await _fetchOne(video);
          if (!result.ok) {
            failed++;
            continue;
          }
          final path = result.path;
          if (path != null) {
            try {
              used += await File(path).length();
            } catch (_) {}
          }
          if (used >= limit) break;
        } catch (_) {
          _bump(video.key);
          failed++;
        }
      }
    }
    lastFailed = failed;
    lastDoneAt = DateTime.now().millisecondsSinceEpoch;
    if (failed > 0) _scheduleRetry();
  }

  static Future<ShortVideoDownload> _fetchOne(ShortVideo video) async {
    final platform =
        ShortVideoPlatform.fromId(video.platform) ?? ShortVideoPlatform.douyin;
    final cookie = await ShortVideoWeb.cookieHeader(
      platform.cookieDomainNeedle,
    );
    final stable = stableUrls(video, quality: stableQualityForCurrentDevice());
    var urls = <String>[
      // TikTok 的长期地址优先；签名直链兜底。
      if (platform == ShortVideoPlatform.tiktok) ...stable,
      if (video.playUrl.isNotEmpty) video.playUrl,
      if (platform != ShortVideoPlatform.tiktok) ...stable,
    ];
    // TikTok 现在没有长期地址、库存地址又被清过一次，列表会空。
    // 先按条目 id 解析一条（verified 才用），否则「缓存 TikTok」永远 0 条。
    if (urls.isEmpty && video.resolveId.isNotEmpty) {
      final resolved = await ShortVideoWeb.resolvePlayUrl(
        platformId: platform.id,
        videoId: video.resolveId,
        userAgent: platform.userAgent,
      );
      if (resolved != null && resolved.verified && resolved.url.isNotEmpty) {
        urls = <String>[resolved.url];
      }
    }
    if (urls.isEmpty) {
      _bump(video.key);
      _errors[video.key] = 'no-verified-url';
      return const ShortVideoDownload(error: '还没解析出可播地址，点开这条播一次即可缓存');
    }
    final result = await ShortVideoMediaCache.download(
      video,
      urls: urls,
      userAgent: platform.userAgent,
      referer: platform.referer,
      cookie: cookie,
      appUserAgent: platform == ShortVideoPlatform.tiktok
          ? tiktokAppUserAgent
          : '',
    );
    if (result.ok) {
      _attempts.remove(video.key);
      _errors.remove(video.key);
      return result;
    }
    _bump(video.key);
    final reason = (result.error ?? 'unknown').trim();
    _errors[video.key] = reason.length > 160
        ? reason.substring(0, 160)
        : reason;
    return result;
  }

  static void _bump(String key) {
    _attempts.update(key, (value) => value + 1, ifAbsent: () => 1);
  }

  static void _scheduleRetry() {
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 90), schedule);
  }

  static Map<String, Object?> snapshot() => <String, Object?>{
    'running': _running,
    'pending': _pending,
    'failed': lastFailed,
    'doneAt': lastDoneAt,
    'retryEntries': _attempts.length,
    'attempts': Map<String, int>.of(_attempts),
    'errors': Map<String, String>.of(_errors),
  };
}
