import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/pages/douyin/device.dart';
import 'package:PiliPlus/pages/douyin/diag_probe.dart';
import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/perf.dart';
import 'package:PiliPlus/pages/douyin/tiktok_dart_resolver.dart';
import 'package:PiliPlus/pages/douyin/web.dart';
import 'package:PiliPlus/utils/path_utils.dart';

/// 一次缓存下载的结果。[path] 有值表示成功，否则 [error] 说明卡在哪一步。
class ShortVideoDownload {
  const ShortVideoDownload({this.path, this.error});

  final String? path;
  final String? error;

  bool get ok => path != null;
}

/// 短视频的本地媒体缓存。
///
/// 抖音 / TikTok 网页里抄到的直链是签名地址，一是会过期，二是 CDN 会按网页
/// 会话校验（TikTok 尤其严）。Kumone 那边用 URLSession 下载，天然和 WKWebView
/// 共用 cookie，所以下得动；Dart 的 HttpClient 是独立 cookie 罐，一个都不带，
/// 结果就是「缓存中 0% → 直链和缓存都失败了」。
///
/// 所以这里必须显式带上网页的 cookie：iOS 走 ShortVideoWeb.cookieHeader，
/// 安卓走 TikTokDartResolver 从视频页抓到的 tt_chain_token。
abstract final class ShortVideoMediaCache {
  static Directory? _dir;

  static Future<void> _migration = Future<void>.value();

  /// 正在下载的条目，避免同一条被并发拉两遍。
  static final Set<String> _inFlight = {};

  /// 播放列表 / 最近起播的 key。先淘汰不在这个集合里的文件，再淘汰这里的。
  static Set<String> _protectedKeys = const <String>{};

  /// 保底不能让容量上限删掉的 key（正在播 + 最近一条）。
  static Set<String> _keepKeys = const <String>{};

  /// 手动缓存批次临时纳入的 key。
  ///
  /// 用户选中的条目多数不在播放列表里；批次期间把它们也算作受保护，
  /// 下载触发的 prune 才不会把刚存下的文件当普通缓存删掉。
  static Set<String> _manualKeys = const <String>{};

  /// 最近被播放路径访问的 key（新 → 旧）。
  ///
  /// `ShortVideoPlayStats` 里的两个 Set 重复 add 不会重排，从尾部推断不出
  /// 真正的「正在播」。播放解析一定会先经过 [localPath]，这里用
  /// move-to-front 记录真实访问顺序；批量扫描传 `track: false`，不会污染。
  static final List<String> _playbackKeys = <String>[];
  static const int _playbackHistory = 6;

  /// 最近起播的 key，新的在前（默认「正在播 + 上一条」）。
  static List<String> recentPlaybackKeys([int limit = 2]) {
    if (limit <= 0 || _playbackKeys.isEmpty) return const <String>[];
    final count = limit > _playbackKeys.length ? _playbackKeys.length : limit;
    return _playbackKeys.take(count).toList(growable: false);
  }

  static void _notePlayback(String key) {
    if (key.isEmpty) return;
    _playbackKeys.remove(key);
    _playbackKeys.insert(0, key);
    if (_playbackKeys.length > _playbackHistory) {
      _playbackKeys.removeRange(_playbackHistory, _playbackKeys.length);
    }
  }

  /// 当前硬保底的 key：正在播的那条和最近一条。
  ///
  /// 每次 prune 都从 [_playbackKeys] 现取，而不是用 [protect] 时的快照；
  /// 否则扫盘期间用户换了正在播的视频，旧快照会漏掉新条目，误把它删掉。
  static Set<String> _activeKeepKeys() {
    final recent = recentPlaybackKeys(2).where((key) => key.isNotEmpty);
    if (recent.isNotEmpty) return recent.toSet();
    // 还没记录到播放路径时沿用 protect 传入的保底（通常是空集）。
    return _keepKeys;
  }

  /// 目录只解析一次。
  ///
  /// 原实现每次调用都 `await cached.exists()`，并且无条件把迁移挂到
  /// `_migration` 链上再 await 它。缓存里有几百 MB 时，这条链上的
  /// `_migrateLegacyCache` 会遍历整个临时目录、逐个 `copy`，而它排在
  /// **开播前的关键路径**上（localPath → _fileFor → _ensureDir）。
  /// 这就是「右下角都显示缓存 281MB 了，起播还要很久」的直接原因：
  /// 不是读不到缓存，是读之前先等了一次全量目录迁移。
  ///
  /// 现在改成：初始化一次，之后立即返回；迁移只在第一次真正执行。
  static Future<Directory> _ensureDir() {
    final ready = _dirReady;
    if (ready != null) return ready;
    return _dirReady = _initDir();
  }

  static Future<Directory>? _dirReady;

  static Future<Directory> _initDir() async {
    final dir = Directory(
      '$appSupportDirPath${Platform.pathSeparator}short_video',
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _dir = dir;
    // 迁移放后台，不挡开播。失败也无所谓，只是旧缓存少一份。
    _migration = _migration.then((_) => _migrateLegacyCache(dir));
    return dir;
  }

  static Future<void> _migrateLegacyCache(Directory target) async {
    final legacy = Directory(
      '$tmpDirPath${Platform.pathSeparator}short_video',
    );
    if (!await legacy.exists()) return;
    // 只搬一次：搬完就把旧目录删掉。
    //
    // 以前搬完不删，而 clear() 只清 appSupport 目录。用户在 16G 的 6S 上点
    // 「清缓存」，目录当场空了，下次启动 _migrateLegacyCache 又把 tmp 里那批
    // 老文件原样复制回来——表现就是「缓存删了又自己回来」。旧目录只是历史
    // 残留（真正的缓存目录早就迁到 appSupport），删掉不会有任何损失。
    await for (final entity in legacy.list()) {
      if (entity is! File) continue;
      if (entity.path.endsWith('.part')) continue;
      final destination = File(
        '${target.path}${Platform.pathSeparator}'
        '${entity.uri.pathSegments.last}',
      );
      if (await destination.exists()) continue;
      try {
        await entity.copy(destination.path);
      } catch (_) {}
    }
    try {
      await legacy.delete(recursive: true);
    } catch (_) {}
  }

  /// 刷新受保护 key。
  ///
  /// [keys] 只是「优先保留」：超过容量上限时它们也会被淘汰；[keep] 是调用时的
  /// 硬保底，prune 时仍会以当时的 [recentPlaybackKeys] 为准。
  static void protect(
    Iterable<String> keys, {
    Iterable<String> keep = const <String>[],
  }) {
    _protectedKeys = keys.toSet();
    _keepKeys = keep.toSet();
  }

  /// 手动缓存一批条目时调用；批次结束务必 [endManualCache]。
  static void beginManualCache(Iterable<String> keys) {
    _manualKeys = keys.toSet();
  }

  static void endManualCache() {
    _manualKeys = const <String>{};
  }

  static Set<String> _protectNow() => _manualKeys.isEmpty
      ? _protectedKeys
      : <String>{..._protectedKeys, ..._manualKeys};

  /// 当前机型的缓存硬上限（字节），两平台合计。
  static int get limitBytes => ShortVideoPerf.cacheLimitBytes;

  /// 单平台缓存上限（字节）。
  ///
  /// 为什么要分平台：抖音和 TikTok 的直链寿命完全不同——抖音的
  /// `iesdouyin/aweme/v1/play` 长期可用，TikTok 的 `play_addr` 是限时签名，
  /// 几小时就 403。混在一个池子里时，TikTok 那批过期条目会不断被重新下载，
  /// 把抖音已经能正常播的缓存挤掉，反过来也成立。分开之后各清各的，
  /// 一边的问题不会污染另一边。
  ///
  /// 数值按机型内存给，不是拍脑袋：
  /// - 6S（2GB / 16G 存储，实际只剩几百 MB）：两平台各 128MB，合计 256MB，
  ///   比原来单池 350MB 更小——用户的核心痛点是「存不下」，宁可少缓存。
  ///   单条抖音视频 720p 约 5~10MB，128MB 约 12~25 条，够连着看一轮。
  /// - 其它机型：各 1.5GB，合计 3GB，与原来单池 3GB 总占用持平。
  static int platformLimitBytes(String platform) {
    return ShortVideoPerf.lowMemory
        ? 128 * 1024 * 1024
        : 1536 * 1024 * 1024;
  }

  /// 文件名 → 平台。缓存文件名固定是 `<platform>_<id>.mp4`。
  static String platformOfFile(String fileName) {
    final separator = fileName.indexOf('_');
    if (separator <= 0) return '';
    return fileName.substring(0, separator);
  }

  static String _fileKeyOf(String fileName) {
    if (!fileName.endsWith('.mp4')) return '';
    final name = fileName.substring(0, fileName.length - 4);
    final separator = name.indexOf('_');
    if (separator <= 0) return '';
    return '${name.substring(0, separator)}:${name.substring(separator + 1)}';
  }

  static Future<File> _fileFor(ShortVideo video) async {
    final dir = await _ensureDir();
    final safeId = video.id.replaceAll(RegExp(r'[^0-9A-Za-z_-]'), '_');
    return File(
      '${dir.path}${Platform.pathSeparator}${video.platform}_$safeId.mp4',
    );
  }

  /// 已经有完整文件就返回路径，否则 null。
  ///
  /// 只有真正的播放解析入口才传 `track: true`（move-to-front）；批量扫描、
  /// 缓存写入后的复核一律用默认的 `false`，否则整个收藏列表都会被当成
  /// 正在播，把真实播放条目挤出保底集合。
  static Future<String?> localPath(
    ShortVideo video, {
    bool track = false,
  }) async {
    if (track) _notePlayback(video.key);
    return _existingPath(video);
  }

  /// 缓存文件旁边的 sidecar：记这条文件是「哪一条视频、是否 id 校验过」。
  ///
  /// 2026-12-14 用户实测「缓存的也是错的」：老版本可能把别人的片子缓存到了
  /// 这个 key 上，光看文件存在无法分辨。落 sidecar 之后，命中缓存前先核对
  /// videoId，不一致就删掉重下——不再让错片永久播放。
  static File _sidecarFor(File file) => File('${file.path}.json');

  static Future<void> _writeSidecar(File file, ShortVideo video) async {
    try {
      await _sidecarFor(file).writeAsString(
        '{"videoId":"${video.resolveId}","key":"${video.key}",'
        '"verified":true,"at":${DateTime.now().millisecondsSinceEpoch}}',
      );
    } catch (_) {}
  }

  static Future<bool> _sidecarMatches(File file, ShortVideo video) async {
    try {
      final side = _sidecarFor(file);
      if (!await side.exists()) return false;
      final raw = await side.readAsString();
      if (raw.contains('"videoId":"${video.resolveId}"')) return true;
      // 同一条目 key 也算匹配：同步合并后 resolveId 的取值来源可能变
      // （id ↔ videoId），但缓存文件按条目 id 命名、sidecar 也记了 key，
      // key 相同就是同一条，不能因为元数据变了就把已缓存文件删掉。
      return raw.contains('"key":"${video.key}"');
    } catch (_) {
      return false;
    }
  }

  static Future<String?> _existingPath(ShortVideo video) async {
    try {
      final file = await _fileFor(video);
      if (!await file.exists()) return null;
      if (await file.length() <= 0) {
        await file.delete();
        try {
          await _sidecarFor(file).delete();
        } catch (_) {}
        return null;
      }
      // TikTok 的缓存必须能证明「属于这一条」：sidecar 缺失或 id 不符，
      // 一律删掉重解析（宁可多下一次，不播别人的片子）。
      if (video.platform == 'tiktok') {
        final ok = await _sidecarMatches(file, video);
        if (!ok) {
          DiagProbe.event('cache-sidecar-miss', <String, Object?>{
            'key': video.key,
            'videoId': video.resolveId,
          });
          try {
            await file.delete();
          } catch (_) {}
          try {
            await _sidecarFor(file).delete();
          } catch (_) {}
          return null;
        }
      }
      return file.path;
    } catch (_) {
      return null;
    }
  }

  /// 下载到本地。[urls] 按顺序试，前一个失败换下一个。
  static Future<ShortVideoDownload> download(
    ShortVideo video, {
    required List<String> urls,
    required String userAgent,
    required String referer,
    String cookie = '',
    String appUserAgent = '',
    void Function(double progress)? onProgress,
  }) async {
    await _ensureDir();
    // 串行下载：低内存机型上并发下载会把进程顶掉，CDN 也会限速。
    return _serialized(
      () => _download(
        video,
        urls: urls,
        userAgent: userAgent,
        referer: referer,
        cookie: cookie,
        appUserAgent: appUserAgent,
        onProgress: onProgress,
      ),
    );
  }

  static Future<ShortVideoDownload> _download(
    ShortVideo video, {
    required List<String> urls,
    required String userAgent,
    required String referer,
    String cookie = '',
    String appUserAgent = '',
    void Function(double progress)? onProgress,
  }) async {
    await ShortVideoPerf.ensureProbed();
    final key = '${video.platform}:${video.id}';
    if (_inFlight.contains(key)) {
      final existing = await _existingPath(video);
      return ShortVideoDownload(
        path: existing,
        error: existing == null ? '这条正在下载' : null,
      );
    }
    _inFlight.add(key);
    // 缓存下载全链路埋点：用户 187 报「明明能播但有的缓存报错、有的又能」，
    // 而 diag 里连一次缓存尝试都看不到——失败只弹了 toast。这里把
    // start / ok / fail 全部落盘，失败带每个候选地址的具体错误。
    final sw = Stopwatch()..start();
    DiagProbe.cacheEvent('cache-start', <String, Object?>{
      'key': key,
      'platform': video.platform,
      'urlCount': urls.length,
      'firstHost': urls.isEmpty ? '' : _hostOf(urls.first),
    });
    try {
      final existing = await _existingPath(video);
      if (existing != null) {
        DiagProbe.cacheEvent('cache-skip', <String, Object?>{'key': key});
        return ShortVideoDownload(path: existing);
      }
      final target = await _fileFor(video);
      final errors = <String>[];

      // 别的设备解析出来的直链是按那台设备的会话签发的（TikTok 实测换会话
      // 就 403），拿来下载只会白等一次失败；先剔掉，让下面走本机重解析。
      final usableUrls = video.urlUsableHere(ShortVideoDevice.id)
          ? urls
          : urls.where((u) => u != video.playUrl).toList(growable: false);

      final isTiktok = video.platform == 'tiktok';
      // 安卓没有 shortvideo_web 原生通道：TikTok 直接走 Dart 下载，
      // 不再先等一次注定 MissingPluginException 的原生调用。
      final dartOnly = isTiktok && Platform.isAndroid;
      var effectiveCookie = cookie;
      if (isTiktok && !dartOnly && video.resolveId.isNotEmpty) {
        effectiveCookie = await TikTokDartResolver.ensureCookie(
          video.resolveId,
          existing: cookie,
          allowFetch: false,
        );
      }
      if (dartOnly) {
        return _downloadTiktokDart(
          video,
          key: key,
          target: target,
          urls: usableUrls,
          userAgent: userAgent,
          referer: referer,
          cookie: cookie,
          appUserAgent: appUserAgent,
          sw: sw,
          errors: errors,
          onProgress: onProgress,
        );
      }

      // 一、原生 URLSession（iOS）。TikTok 的 CDN 认网页会话 cookie，原生
      // URLSession 与 WKWebView 共用 cookie 罐，所以这条路最稳（Kumone 同源）。
      final cookieDomain = video.platform == 'tiktok'
          ? 'tiktok.com'
          : 'douyin.com';
      // UA 必须和播放器用同一套。播放器对 TikTok 是全程 App UA（187 起），
      // 下载器以前固定拿网页 UA，于是同一条直链「能播不能下」——用户实测
      // v16-webapp-prime.us.tiktok.com 播放成功、下载 403 就是这个。
      final nativeUa = _uaFor(
        usableUrls.isEmpty ? '' : usableUrls.first,
        userAgent,
        appUserAgent,
        platform: video.platform,
      );
      final nativePath = await ShortVideoWeb.nativeDownload(
        urls: usableUrls,
        destPath: target.path,
        userAgent: nativeUa,
        referer: referer,
        cookieDomain: cookieDomain,
        onProgress: onProgress,
      );
      if (nativePath != null) {
        final settled = await _settle(video);
        _diagCacheDone(
          key: key,
          platform: video.platform,
          ok: settled.path != null,
          via: 'native',
          ua: nativeUa,
          sw: sw,
          error: settled.error,
          bytes: await _sizeOf(settled.path),
        );
        return settled;
      }
      if (ShortVideoWeb.lastDownloadError.isNotEmpty) {
        errors.add('native: ${ShortVideoWeb.lastDownloadError}');
      }
      // Android 上原生通道缺失是常态，不要把它当致命错误再重试一遍原生；
      // 直接落到下面的 Dart 下载。
      final noNative = ShortVideoWeb.lastDownloadError.contains(
        'MissingPluginException',
      );

      // 二、收藏里存的是签名直链，过一阵必然 403。用 videoId 回视频页重新
      // 解析一条新地址再下一次。
      final skipNativeRelink = isTiktok && noNative;
      if (video.resolveId.isNotEmpty && !skipNativeRelink) {
        final fresh = await ShortVideoWeb.resolvePlayUrl(
          platformId: video.platform,
          videoId: video.resolveId,
          userAgent: userAgent,
        );
        if (fresh != null) {
          final retried = await ShortVideoWeb.nativeDownload(
            urls: [fresh.url],
            destPath: target.path,
            // 重解析拿到的是新签名直链，同样要按平台的播放 UA 下发。
            userAgent: _uaFor(
              fresh.url,
              userAgent,
              appUserAgent,
              platform: video.platform,
            ),
            referer: referer,
            cookieDomain: cookieDomain,
            onProgress: onProgress,
          );
          if (retried != null) {
            final settled = await _settle(video);
            _diagCacheDone(
              key: key,
              platform: video.platform,
              ok: settled.path != null,
              via: 'relink',
              ua: _uaFor(
                fresh.url,
                userAgent,
                appUserAgent,
                platform: video.platform,
              ),
              sw: sw,
              error: settled.error,
              bytes: await _sizeOf(settled.path),
            );
            return settled;
          }
          errors.add('fresh: ${ShortVideoWeb.lastDownloadError}');
        } else {
          errors.add('fresh: 没解析出新地址');
        }
      }

      // 三、Dart 兜底（抖音一直走这条也能成）。
      for (final url in usableUrls) {
        if (url.isEmpty) continue;
        final dartUa = _uaFor(
          url,
          userAgent,
          appUserAgent,
          platform: video.platform,
        );
        final error = await _fetch(
          url,
          target,
          userAgent: dartUa,
          referer: referer,
          cookie: effectiveCookie,
          onProgress: onProgress,
        );
        if (error == null) {
          final settled = await _settle(video);
          _diagCacheDone(
            key: key,
            platform: video.platform,
            ok: settled.path != null,
            via: 'dart',
            ua: dartUa,
            sw: sw,
            error: settled.error,
            bytes: await _sizeOf(settled.path),
          );
          return settled;
        }
        errors.add('${_hostOf(url)}: $error');
      }
      final message = errors.isEmpty ? '没有可用的地址' : errors.join(' / ');
      // 失败必须落盘：以前只弹 toast，用户发来的 diag 里连一次缓存尝试都
      // 看不到，只能靠截图里的 toast 文本反推。
      _diagCacheDone(
        key: key,
        platform: video.platform,
        ok: false,
        via: 'none',
        ua: nativeUa,
        sw: sw,
        error: message,
      );
      return ShortVideoDownload(error: message);
    } finally {
      sw.stop();
      _inFlight.remove(key);
    }
  }

  /// 安卓 TikTok 的纯 Dart 下载：先解析一条新鲜直链，再带上页面 cookie。
  static Future<ShortVideoDownload> _downloadTiktokDart(
    ShortVideo video, {
    required String key,
    required File target,
    required List<String> urls,
    required String userAgent,
    required String referer,
    required String cookie,
    required String appUserAgent,
    required Stopwatch sw,
    required List<String> errors,
    void Function(double progress)? onProgress,
  }) async {
    // 缓存要的是「此刻还能下的地址」，直接强制抓一次视频页，别复用播放
    // 侧那 20 分钟缓存里可能已经过期的签名直链。
    //
    // 取页要带会话 cookie：空罐时 TikTok 回的是只有播放器壳的页面
    // （208 iPad `bytes=163003 pick=none`），抓了也拿不到 playAddr。
    // 安卓没有原生通道，cookieHeader 会抛 MissingPluginException，忽略即可，
    // 仍然靠页面自己下发 tt_chain_token。
    var pageCookie = cookie;
    if (video.resolveId.isNotEmpty) {
      try {
        pageCookie = await ShortVideoWeb.cookieHeader('tiktok.com');
      } catch (_) {}
    }
    final page = video.resolveId.isEmpty
        ? null
        : await TikTokDartResolver.resolve(
            video.resolveId,
            force: true,
            cookie: pageCookie,
          );
    // 页面已经抓过一次，这里只合并缓存里的 cookie，不再发请求。
    final effectiveCookie = video.resolveId.isEmpty
        ? cookie
        : await TikTokDartResolver.ensureCookie(
            video.resolveId,
            existing: cookie,
            allowFetch: false,
          );
    final fresh = page?.resolved;
    final candidates = <String>[
      if (fresh != null && fresh.url.isNotEmpty) fresh.url,
      ...urls,
    ];
    final seen = <String>{};
    var lastUa = '';
    for (final url in candidates) {
      if (url.isEmpty || !seen.add(url)) continue;
      final dartUa = _uaFor(
        url,
        userAgent,
        appUserAgent,
        platform: video.platform,
      );
      lastUa = dartUa;
      final error = await _fetch(
        url,
        target,
        userAgent: dartUa,
        referer: referer,
        cookie: effectiveCookie,
        onProgress: onProgress,
      );
      if (error == null) {
        final settled = await _settle(video);
        _diagCacheDone(
          key: key,
          platform: video.platform,
          ok: settled.path != null,
          via: 'dart',
          ua: dartUa,
          sw: sw,
          error: settled.error,
          bytes: await _sizeOf(settled.path),
        );
        return settled;
      }
      errors.add('${_hostOf(url)}: $error');
    }
    final message = errors.isEmpty ? '没有可用的地址' : errors.join(' / ');
    _diagCacheDone(
      key: key,
      platform: video.platform,
      ok: false,
      via: 'dart',
      ua: lastUa,
      sw: sw,
      error: message,
    );
    return ShortVideoDownload(error: message);
  }

  /// 下载成功后先等一次容量淘汰落定，再以磁盘为准返回结果。
  ///
  /// 以前 `unawaited(_prune())` 就直接返回 path，prune 可能紧接着把刚写下的
  /// 文件淘汰掉，调用方却把这条记成「已缓存」。这里串行等 prune 完成并复核
  /// [localPath]，文件不在了就明确返回失败。
  static Future<ShortVideoDownload> _settle(ShortVideo video) async {
    // 先写 sidecar 再核对：TikTok 的 _existingPath 缺 sidecar 会判「不是这一条」
    // 并删文件，顺序反了会把刚下好的缓存删掉。
    try {
      final file = await _fileFor(video);
      if (await file.exists()) await _writeSidecar(file, video);
    } catch (_) {}
    await _prune();
    final path = await _existingPath(video);
    if (path == null) {
      return const ShortVideoDownload(error: '本地缓存已满，这条未能保留');
    }
    return ShortVideoDownload(path: path);
  }

  /// TikTok 的播放/下载地址该用哪套 UA。
  ///
  /// 以前只把 `tiktokv.com` / `snssdk.com` 当「App UA 域」，其余全用网页 UA。
  /// 但 TikTok 的签名直链（`v16-webapp-prime.us.tiktok.com`、`*.tiktok.com/video/tos/`
  /// 这些）同样认 App UA —— 用户 187 实测就是这个断层：
  ///
  ///   播放器（已改成全程 App UA）→ 同一条直链直接播成功
  ///   下载器（还是网页 UA）      → v16-webapp-prime.us.tiktok.com: HTTP 403
  ///
  /// 表现就是「明明能播，但缓存报错；有的又能缓存」——能缓存的那几条恰好
  /// 命中了 tiktokv 长期接口，其余走网页 UA 全被拒。
  ///
  /// 现在：TikTok 的任何地址都用 App UA，与播放器完全一致；抖音仍用网页 UA。
  static String _uaFor(String url, String webUa, String appUa, {String platform = ''}) {
    if (appUa.isEmpty) return webUa;
    if (platform == 'tiktok') return appUa;
    final host = _hostOf(url).toLowerCase();
    if (host.contains('tiktokv.com') || host.contains('snssdk.com')) {
      return appUa;
    }
    return webUa;
  }

  /// 缓存下载收尾埋点：一条事件说清「成没成、走哪条路、用什么 UA、多久」。
  ///
  /// 用户报「有的能缓存有的不能」，差异只能落在「走哪条路 + 用什么 UA」上，
  /// 所以这两项必须进日志；失败时连错误文本一起记，导出的 zip 里能直接看到
  /// 是 403（CDN 拒）还是超时（网络），不用再靠 toast 猜。
  static void _diagCacheDone({
    required String key,
    required String platform,
    required bool ok,
    required String via,
    required String ua,
    required Stopwatch sw,
    String? error,
    int bytes = 0,
  }) {
    DiagProbe.cacheEvent('cache-done', <String, Object?>{
      'key': key,
      'platform': platform,
      'ok': ok,
      'via': via,
      'uaKind': ua.contains('musically') ? 'app' : 'web',
      'ms': sw.elapsedMilliseconds,
      'bytes': bytes,
      if (error != null && error.isNotEmpty) 'error': error,
    });
  }

  /// 落盘文件大小，读失败返回 0（只为诊断，绝不影响主流程）。
  static Future<int> _sizeOf(String? path) async {
    if (path == null || path.isEmpty) return 0;
    try {
      return await File(path).length();
    } catch (_) {
      return 0;
    }
  }

  static String _hostOf(String url) {
    try {
      return Uri.parse(url).host;
    } catch (_) {
      return url;
    }
  }

  /// 成功返回 null，失败返回原因。
  static Future<String?> _fetch(
    String url,
    File target, {
    required String userAgent,
    required String referer,
    required String cookie,
    void Function(double progress)? onProgress,
  }) async {
    final part = File('${target.path}.part');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..maxConnectionsPerHost = 4;
    IOSink? sink;
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
      request.headers.set(HttpHeaders.refererHeader, referer);
      // TikTok 的 CDN（v16-webapp-prime 等）在没有 Range / Accept 时经常直接
      // 回 403 或者一整页 HTML；抖音这边带上也无害。
      request.headers.set(HttpHeaders.acceptHeader, '*/*');
      request.headers.set(
        HttpHeaders.acceptLanguageHeader,
        'en-US,en;q=0.9,zh-CN;q=0.8',
      );
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      if (cookie.isNotEmpty) {
        request.headers.set(HttpHeaders.cookieHeader, cookie);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      if (response.statusCode != 200 && response.statusCode != 206) {
        await response.drain<void>();
        return 'HTTP ${response.statusCode}';
      }
      final mime = response.headers.contentType?.mimeType ?? '';
      if (mime.contains('html')) {
        await response.drain<void>();
        return '返回的是网页不是视频';
      }
      final total = response.contentLength;
      var received = 0;
      if (await part.exists()) await part.delete();
      sink = part.openWrite();
      await for (final chunk in response.timeout(const Duration(seconds: 20))) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) onProgress?.call((received / total).clamp(0.0, 1.0));
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (received <= 0) {
        if (await part.exists()) await part.delete();
        return '下载到 0 字节';
      }
      if (await target.exists()) await target.delete();
      await part.rename(target.path);
      onProgress?.call(1);
      return null;
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      if (await part.exists()) {
        try {
          await part.delete();
        } catch (_) {}
      }
      return '$e';
    } finally {
      client.close(force: true);
    }
  }

  /// 全局串行闸门：一次只跑一条下载。
  static Future<void> _gate = Future<void>.value();

  static Future<T> _serialized<T>(Future<T> Function() action) async {
    final previous = _gate;
    final done = Completer<void>();
    _gate = done.future;
    try {
      await previous;
      return await action();
    } finally {
      done.complete();
    }
  }

  /// 立即按当前容量上限压一次目录（后台下载前后都能调）。
  static Future<void> enforceLimit() => _prune();

  static Future<void>? _pruneTask;
  static bool _pruneQueued = false;

  /// 串行执行 prune：下载成功后会连发多次，并发删同一批文件会重复计数。
  static Future<void> _prune() {
    final running = _pruneTask;
    if (running != null) {
      _pruneQueued = true;
      return running;
    }
    final task = _pruneLoop();
    _pruneTask = task;
    return task;
  }

  static Future<void> _pruneLoop() async {
    try {
      do {
        _pruneQueued = false;
        try {
          await _pruneOnce();
        } catch (_) {}
      } while (_pruneQueued);
    } finally {
      _pruneTask = null;
    }
  }

  /// 超过上限就把最旧的删掉（低内存机型上限更小）。
  ///
  /// 受保护文件也计入 total，超限时同样按最旧淘汰；只是排在普通文件之后，
  /// 尽量晚删。硬保底是删除时现取的「正在播 + 最近一条」。
  static Future<void> _pruneOnce() async {
    // 上限取决于机型内存，先探测一次；否则 6S 在首次下载前会误用 3GB。
    await ShortVideoPerf.ensureProbed();
    final dir = await _ensureDir();
    if (!await dir.exists()) return;
    final entries = <({
      File file,
      DateTime at,
      int size,
      String key,
      String platform,
    })>[];
    // 崩溃留下的 .part 既占盘又永远不会被淘汰；一小时以上的视为陈旧，
    // 计入总量并参与淘汰。进行中的下载会持续刷新 mtime，不会被误删。
    final stalePartBefore = DateTime.now().subtract(const Duration(hours: 1));
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final isPart = entity.path.endsWith('.part');
      final name = entity.uri.pathSegments.last;
      try {
        final at = await entity.lastModified();
        if (isPart && at.isAfter(stalePartBefore)) continue;
        final size = await entity.length();
        entries.add((
          file: entity,
          at: at,
          size: size,
          key: isPart ? '' : _fileKeyOf(name),
          platform: platformOfFile(name),
        ));
      } catch (_) {}
    }
    if (entries.isEmpty) return;

    // 按平台分别压：抖音超了只删抖音，TikTok 超了只删 TikTok。
    // 旧版单池逻辑会把两个平台混在一起按时间淘汰，抖音能播的条目会被
    // TikTok 那批反复过期的条目挤掉——这正是「清了又满、满了又把好的删了」。
    for (final platform in _cachePlatforms(entries)) {
      final scoped = entries
          .where((entry) => entry.platform == platform)
          .toList(growable: false);
      if (scoped.isEmpty) continue;
      var total = 0;
      for (final entry in scoped) {
        total += entry.size;
      }
      final limit = platform.isEmpty
          ? ShortVideoPerf.cacheLimitBytes
          : platformLimitBytes(platform);
      if (total <= limit) continue;
      await _prunePlatform(scoped, limit);
    }
  }

  /// 需要单独压的平台集合；识别不出平台的残留（旧文件名）归到空串，
  /// 仍然按机型总上限处理，不会因为它们永远占着空间。
  static Set<String> _cachePlatforms(
    List<({File file, DateTime at, int size, String key, String platform})>
    entries,
  ) {
    final platforms = <String>{};
    for (final entry in entries) {
      platforms.add(entry.platform);
    }
    return platforms;
  }

  /// 按平台淘汰：普通文件优先删最旧，受保护/正在播的最后才动。
  static Future<void> _prunePlatform(
    List<({File file, DateTime at, int size, String key, String platform})>
    scoped,
    int limit,
  ) async {
    var total = 0;
    for (final entry in scoped) {
      total += entry.size;
    }
    final entryKeys = scoped
        .map((entry) => entry.key)
        .where((key) => key.isNotEmpty)
        .toSet();
    final remaining = [...scoped];
    while (total > limit && remaining.isNotEmpty) {
      // 每一步都重读当前播放顺序，prune 期间刚起播的条目不按旧快照删。
      final keepNow = _activeKeepKeys();
      final protectNow = _protectNow();
      final diskKeep = keepNow.any(
        (key) => key.isNotEmpty && entryKeys.contains(key),
      );
      // keep 里的条目可能还没落盘（比如正在播的这条只有网络直链）；
      // 这种情况下仍然保底留一条最新的视频，别把缓存目录清空。
      final fallbackKey = diskKeep ? '' : _fallbackKeyOf(remaining, protectNow);

      bool protectedKeep(
        ({File file, DateTime at, int size, String key, String platform}) entry,
      ) => entry.key.isNotEmpty && keepNow.contains(entry.key);
      final ordinary =
          remaining
              .where(
                (entry) =>
                    !protectNow.contains(entry.key) &&
                    !protectedKeep(entry) &&
                    !(fallbackKey.isNotEmpty && entry.key == fallbackKey),
              )
              .toList()
            ..sort((a, b) => a.at.compareTo(b.at));
      final protected =
          remaining
              .where(
                (entry) =>
                    protectNow.contains(entry.key) &&
                    !protectedKeep(entry) &&
                    !(fallbackKey.isNotEmpty && entry.key == fallbackKey),
              )
              .toList()
            ..sort((a, b) => a.at.compareTo(b.at));
      final candidate = ordinary.isNotEmpty
          ? ordinary.first
          : (protected.isNotEmpty ? protected.first : null);
      // 剩下的全是 keep / 兜底条目：硬保底，不能再删。
      if (candidate == null) break;

      // 删除前再同步确认一次，绝不删当时正在播的那条。
      final guardKeep = _activeKeepKeys();
      if (candidate.key.isNotEmpty && guardKeep.contains(candidate.key)) {
        continue;
      }
      remaining.remove(candidate);
      try {
        await candidate.file.delete();
        total -= candidate.size;
        entryKeys.remove(candidate.key);
      } catch (_) {}
    }
  }

  /// 没有硬保底条目落盘时，至少再留一条最新的视频（优先受保护条目）。
  ///
  /// key 为空的非视频残留不享受保底，否则它们会一直占着上限。
  static String _fallbackKeyOf(
    List<({File file, DateTime at, int size, String key, String platform})>
    entries,
    Set<String> protectKeys,
  ) {
    final protectedEntries = entries
        .where((entry) => protectKeys.contains(entry.key))
        .toList(growable: false);
    final pool = protectedEntries.isEmpty ? entries : protectedEntries;
    final videoEntries = pool
        .where((entry) => entry.key.isNotEmpty)
        .toList(growable: false);
    final candidates = videoEntries.isEmpty ? pool : videoEntries;
    if (candidates.isEmpty) return '';
    var newest = candidates.first;
    for (final entry in candidates) {
      if (entry.at.isAfter(newest.at)) newest = entry;
    }
    return newest.key;
  }

  /// 删掉这一条的缓存（收藏里删条目时一并调）。
  static Future<void> remove(ShortVideo video) async {
    try {
      final file = await _fileFor(video);
      if (await file.exists()) await file.delete();
      final part = File('${file.path}.part');
      if (await part.exists()) await part.delete();
    } catch (_) {}
  }

  /// 只清某个平台的缓存，另一个平台一条不动。
  ///
  /// 返回实际删掉的字节数。清完把这个平台的播放历史与保护名单一起摘掉，
  /// 否则下一次 prune 还按旧名单认为「这些应该留着」。
  static Future<int> clearPlatform(String platform) async {
    if (platform.isEmpty) return 0;
    var freed = 0;
    Future<void> wipe(Directory dir) async {
      try {
        if (!await dir.exists()) return;
        await for (final entity in dir.list()) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.last;
          if (platformOfFile(name) != platform) continue;
          try {
            try {
              freed += await entity.length();
            } catch (_) {}
            await entity.delete();
          } catch (_) {}
        }
      } catch (_) {}
    }

    try {
      await wipe(await _ensureDir());
    } catch (_) {}
    try {
      await wipe(
        Directory('$tmpDirPath${Platform.pathSeparator}short_video'),
      );
    } catch (_) {}
    _playbackKeys.removeWhere((key) => key.startsWith('$platform:'));
    _protectedKeys = _protectedKeys
        .where((key) => !key.startsWith('$platform:'))
        .toSet();
    _keepKeys = _keepKeys.where((key) => !key.startsWith('$platform:')).toSet();
    _manualKeys = _manualKeys
        .where((key) => !key.startsWith('$platform:'))
        .toSet();
    return freed;
  }

  /// 按平台统计占用（字节）。只读，不删任何东西。
  ///
  /// 存储页要分平台显示时用它；扫盘一次把两个平台一起算完，避免
  /// 两次目录遍历（6S 上目录里可能有一两百个文件）。
  static Future<Map<String, int>> sizeByPlatform() async {
    final result = <String, int>{};
    try {
      final dir = await _ensureDir();
      if (!await dir.exists()) return result;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final platform = platformOfFile(entity.uri.pathSegments.last);
        if (platform.isEmpty) continue;
        try {
          result[platform] = (result[platform] ?? 0) + await entity.length();
        } catch (_) {}
      }
    } catch (_) {}
    return result;
  }

  /// 清空整个短视频缓存目录。
  ///
  /// 连旧临时目录一起清：以前只清 appSupport，tmp 里那批历史文件会在下次
  /// 启动时被迁移逻辑搬回来，用户看到的就是「清了又自己回来」。
  /// 返回实际删掉的字节数，界面直接用它显示结果，不用再猜。
  static Future<int> clear() async {
    var freed = 0;
    Future<int> wipe(Directory dir) async {
      var bytes = 0;
      try {
        if (!await dir.exists()) return 0;
        await for (final entity in dir.list()) {
          try {
            if (entity is File) {
              try {
                bytes += await entity.length();
              } catch (_) {}
            }
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      } catch (_) {}
      return bytes;
    }

    try {
      freed += await wipe(await _ensureDir());
    } catch (_) {}
    try {
      freed += await wipe(
        Directory('$tmpDirPath${Platform.pathSeparator}short_video'),
      );
    } catch (_) {}
    // 内存里的保护名单和播放历史一起清掉，否则下一次 prune 还按旧名单
    // 认为「这些应该留着」，行为上会显得清不干净。
    _protectedKeys = const <String>{};
    _keepKeys = const <String>{};
    _manualKeys = const <String>{};
    _playbackKeys.clear();
    return freed;
  }

  /// 缓存目录占用（字节），界面上给个数字。
  static Future<int> size() async {
    try {
      final dir = await _ensureDir();
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }
}
