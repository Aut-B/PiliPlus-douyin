import 'dart:io';

import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart'
    show AudioItem, VideoItem;
import 'package:PiliPlus/pages/douyin/cache.dart';
import 'package:PiliPlus/pages/douyin/device.dart';
import 'package:PiliPlus/pages/douyin/diag_probe.dart';
import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/perf.dart';
import 'package:PiliPlus/pages/douyin/repo.dart';
import 'package:PiliPlus/pages/douyin/tiktok_dart_resolver.dart';
import 'package:PiliPlus/pages/douyin/web.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';

/// 播放队列里的一条。
///
/// 抖音 / TikTok 是网页里抄到的一条 mp4 直链，B 站是 DASH（画面和声音分开），
/// 两种在这里统一成同一个条目，播放器只管「上一条 / 下一条」。
class QueueEntry {
  const QueueEntry({
    required this.key,
    required this.title,
    required this.author,
    required this.cover,
    required this.durationMs,
    this.short,
    this.bvid,
    this.cid,
  });

  factory QueueEntry.fromShortVideo(ShortVideo video) => QueueEntry(
    key: 'short:${video.key}',
    title: video.title,
    author: video.author,
    cover: video.cover,
    durationMs: video.durationMs,
    short: video,
  );

  factory QueueEntry.fromBili({
    required String bvid,
    required String title,
    required String author,
    required String cover,
    required int durationMs,
    int? cid,
  }) => QueueEntry(
    key: 'bili:$bvid',
    title: title,
    author: author,
    cover: cover,
    durationMs: durationMs,
    bvid: bvid,
    cid: cid,
  );

  final String key;
  final String title;
  final String author;
  final String cover;
  final int durationMs;

  /// 抖音 / TikTok 的原始条目。
  final ShortVideo? short;

  /// B 站视频的 bvid。
  final String? bvid;

  /// B 站视频的 cid。收藏接口已经带回来时直接用，省掉一次 videoIntro；
  /// 为空（老播放列表 / 其它入口）时 [_resolveBili] 会自己回查。
  final int? cid;

  bool get isBili => bvid != null;

  String get durationText {
    if (durationMs <= 0) return '--:--';
    final total = durationMs ~/ 1000;
    return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
  }
}

/// 解析出来、可以直接交给播放器的东西。
class QueueMedia {
  const QueueMedia({
    required this.url,
    required this.userAgent,
    required this.referer,
    this.isLocal = false,
    this.cookie = '',
  });

  /// 可能是普通 http 地址、本地文件路径，也可能是 media_kit 的 `edl://`
  /// （B 站双流）。
  final String url;
  final String userAgent;
  final String referer;

  /// 本地缓存文件：播放器直接开文件，不再走网络。
  final bool isLocal;

  /// 网页那套 cookie（CDN 会按会话校验，TikTok 不带就是 403）。
  final String cookie;
}

/// 播放来源计数：给自动体检判断「TikTok 是不是真的先走本地」。
abstract final class ShortVideoPlayStats {
  static int localHits = 0;
  static int networkFallbacks = 0;
  static int tiktokLocalHits = 0;
  static int tiktokNetworkFallbacks = 0;
  static final Set<String> localKeys = <String>{};
  static final Set<String> networkKeys = <String>{};

  static void noteLocal(String key, {required bool tiktok}) {
    localHits++;
    localKeys.add(key);
    if (tiktok) tiktokLocalHits++;
  }

  static void noteNetwork(String key, {required bool tiktok}) {
    networkFallbacks++;
    networkKeys.add(key);
    if (tiktok) tiktokNetworkFallbacks++;
  }

  static Map<String, Object?> snapshot() => <String, Object?>{
    'localHits': localHits,
    'networkFallbacks': networkFallbacks,
    'tiktokLocalHits': tiktokLocalHits,
    'tiktokNetworkFallbacks': tiktokNetworkFallbacks,
    'localKeys': localKeys.toList(growable: false),
    'networkKeys': networkKeys.toList(growable: false),
  };
}

/// 「下一首播放」的临时插队队列。
///
/// 播放页里排的是它自己那份队列（B 站收藏、抖音收藏各一份），两边互不相识。
/// 用户要的是「播着 B 站收藏，把抖音里那几条插到下一首」——所以插队条目放在
/// 这里，任何播放页在「上一条播完」时都先来这里取一条。
abstract final class QueueBus {
  static final List<QueueEntry> _next = [];

  /// 已排队的条数（界面上给个反馈）。
  static int get pending => _next.length;

  static List<QueueEntry> get pendingEntries => List.unmodifiable(_next);

  /// 插到队尾；重复的（同一条视频已经在队里）不重复加。
  static int addNext(Iterable<QueueEntry> entries) {
    var added = 0;
    for (final entry in entries) {
      if (_next.any((e) => e.key == entry.key)) continue;
      _next.add(entry);
      added++;
    }
    return added;
  }

  static QueueEntry? takeNext() => _next.isEmpty ? null : _next.removeAt(0);

  /// 把排队的条目整批取走（B 站播放器播完一条时用：接下来交给小视频播放页）。
  static List<QueueEntry> drainAll() {
    final drained = List<QueueEntry>.of(_next);
    _next.clear();
    return drained;
  }

  static void clear() => _next.clear();
}

/// 不需要任何网络就能立刻开播的路径。没有就返回 null，调用方再走完整解析。
///
/// 「缓存了 281MB 还是要等很久」的成因：开播前一律先等 WKWebView 那罐 cookie
/// （原生通道，网页没开过时是慢路径），再查本地文件。本地文件明明在盘上，
/// 却要排在 cookie 后面。这里把「纯本地」的判断提前，让播放页可以先开播。
Future<QueueMedia?> fastOfflineMedia(QueueEntry entry) async {
  final video = entry.short;
  if (video == null) return null;
  // TikTok 且时长未知（早期条目）：本地文件也可能是「别人的片子」缓存下来的。
  // 在按条目 id 重解析拿到校验过的地址之前，不让本地文件直接播。
  if (video.platform == 'tiktok' && video.durationMs <= 1000) return null;
  final local = await ShortVideoMediaCache.localPath(video, track: true);
  if (local == null) return null;
  ShortVideoPlayStats.noteLocal(video.key, tiktok: video.platform == 'tiktok');
  return QueueMedia(url: local, userAgent: '', referer: '', isLocal: true);
}

const _biliUserAgent =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15';

/// TikTok 的 `aweme/v1/play/` 只认 App 的 UA，桌面 Safari 的 UA 会被直接拒掉，
/// 探出来全是 403——同步过来的 TikTok 一条都播不了就是这个原因。

/// 播放某条短视频时该用哪套 header。
///
/// 之前只在「长期地址」上用 App UA，签名直链仍用桌面 UA。用户实测 185 装上后
/// 依然播不了，这条假设必须验证：TikTok 的 CDN 直链（`/video/tos/`）对
/// UA 也敏感——桌面 UA 常常拿到 403 或只给音频轨。
///
/// 现在的策略：**TikTok 一律用 App UA**（长期地址和签名直链都是 TikTok 自己的
/// 播放地址，没有理由区别对待）；抖音保持桌面 UA（它的 CDN 认网页 UA）。
/// 这条同时被 `media-header` 埋点记录，导出的 diag zip 能直接看出用的是哪套。
String playbackUserAgentFor(ShortVideoPlatform platform, {bool stable = false}) {
  if (platform == ShortVideoPlatform.tiktok) return tiktokAppUserAgent;
  return platform.userAgent;
}

/// 把一个条目解析成可播放地址。失败返回 null（播放器会跳到下一条）。
Future<QueueMedia?> resolveQueueEntry(
  QueueEntry entry, {
  String cookie = '',
}) async {
  if (entry.short case final video?) {
    return _resolveShortVideo(video, cookie);
  }
  if (entry.bvid case final bvid?) {
    return _resolveBili(bvid, cid: entry.cid);
  }
  return null;
}

/// 抖音 / TikTok：30 分钟内的签名直链直接用，过期的先探长期地址。
///
/// TikTok 的长期地址只认 App UA（见 [tiktokAppUserAgent]），所以探成功之后
/// 播放也必须带同一个 UA，否则「探通了、播不了」。
Future<QueueMedia?> _resolveShortVideo(ShortVideo video, String cookie) async {
  final local = await ShortVideoMediaCache.localPath(video, track: true);
  if (local != null) {
    ShortVideoPlayStats.noteLocal(
      video.key,
      tiktok: video.platform == 'tiktok',
    );
    return QueueMedia(
      url: local,
      userAgent: '',
      referer: '',
      isLocal: true,
    );
  }
  final platform =
      ShortVideoPlatform.fromId(video.platform) ?? ShortVideoPlatform.douyin;
  // 安卓上 `ShortVideoWeb.cookieHeader` 走原生通道会抛 MissingPluginException，
  // 调用方拿到空串；而 TikTok 的 CDN 只认页面下发的 `tt_chain_token`。
  // 这里用纯 Dart 解析器缓存把 cookie 补齐（iOS 原生 cookie 正常时不做额外请求）。
  if (platform == ShortVideoPlatform.tiktok &&
      video.resolveId.isNotEmpty) {
    cookie = await TikTokDartResolver.ensureCookie(
      video.resolveId,
      existing: cookie,
      allowFetch: Platform.isAndroid,
    );
  }
  // 「这条直链还能不能直接用」不能再靠 `updatedAt` 猜。
  //
  // `updatedAt` 是「这条记录最后一次被写入的时间」：15PM 解析完同步到 6S 时，
  // 它等于同步那一刻，而签名直链早在几小时前就过期了。用它判新鲜，等于把
  // 一个 403 地址当成刚签发的交给播放器——用户看到的就是「同步过来的看不了」。
  //
  // 现在看两件事：
  // 1. 条目自己记着真实过期时间（`playExpiresAt`）就用它，最准；
  // 2. 没记过（老数据 / 从网页抓来的）才退回 `updatedAt` 30 分钟窗口，
  //    而且这时要求地址确实是本次写入之后才可能签发的——仍然是猜测，
  //    所以只当「可以一试」，失败由播放侧回退重解析兜住。
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final bool fresh;
  if (video.playExpiresAt > 0) {
    // 留 5 分钟余量：解析完到真正起播还要走 setDataSource。
    fresh = video.playExpiresAt - nowMs > 5 * 60 * 1000;
  } else {
    final age = nowMs / 1000 - video.updatedAt;
    fresh = video.updatedAt > 0 && age >= 0 && age < 30 * 60;
  }
  // 地址没过期也不等于「这台设备能用」：TikTok 的直链和解析它的那台设备的
  // 会话 cookie 绑死（实测换会话就是 403）。别的设备同步过来的地址如果
  // 直接走 fresh-direct，就是黑屏 → 等首帧看门狗 4~8 秒才重解析。
  // 这里先判归属：不是本机解析的就不算 fresh，直接走本机重解析。
  final bool urlUsableHere = video.urlUsableHere(ShortVideoDevice.id);
  if (video.playUrl.isNotEmpty && !urlUsableHere) {
    // 同步过来的条目：地址是别的设备解析的（或旧数据没记归属）。
    // 不直接播，交给下面的本机重解析；这条诊断就是真机复验时的证据。
    DiagProbe.event('url-foreign-device', <String, Object?>{
      'key': video.key,
      'urlDevice': video.playUrlDevice,
      'mine': ShortVideoDevice.id,
    });
  }
  // 新鲜的签名直链直接播，不要先绕一次网络解析。
  //
  // 例外：TikTok 条目如果连时长都没有（早期导入的 0 / 几百毫秒），这条地址
  // 是谁的就无从校验——2026-12-12 用户报的「默认就播错、还不给重试按钮」正是
  // 这种条目。这类强制走一次重解析：既按条目 id 取地址，也把真实时长学回来。
  // 播放用的 UA：TikTok 一律 App UA（长期地址和 CDN 直链都认它），
  // 抖音用网页 UA。解析（resolvePlayUrl）仍用网页 UA，那是开网页抓地址，
  // 两者不能混。
  final playUa = playbackUserAgentFor(platform);
  final bool legacyUnverifiable = platform == ShortVideoPlatform.tiktok &&
      video.durationMs <= 1000;
  if (fresh &&
      urlUsableHere &&
      video.playUrl.isNotEmpty &&
      !legacyUnverifiable) {
    ShortVideoPlayStats.noteNetwork(
      video.key,
      tiktok: platform == ShortVideoPlatform.tiktok,
    );
    diagStreamChoice(
      video: video,
      kind: 'fresh-direct',
      url: video.playUrl,
      userAgent: playUa,
      referer: platform.referer,
      cookie: cookie,
      expiresAt: video.playExpiresAt,
    );
    return QueueMedia(
      url: video.playUrl,
      userAgent: playUa,
      referer: platform.referer,
      cookie: cookie,
    );
  }
  // TikTok 的 tiktokv.com「长期地址」实测全返回 HTTP 400，签到直链又必然
  // 过期。唯一可靠的路子是回视频页重新解析一条，20 分钟内复用。
  if (platform == ShortVideoPlatform.tiktok &&
      video.resolveId.isNotEmpty) {
    // 作者主页路线要 handle：把条目的 author 作为提示交给 Dart 解析器
    // （只有像 handle 的才生效，昵称带空格会自动忽略）。
    TikTokDartResolver.setAuthorHint(video.author);
    final resolved = await ShortVideoWeb.resolvePlayUrl(
      platformId: platform.id,
      videoId: video.resolveId,
      userAgent: platform.userAgent,
    );
    if (resolved != null) {
      if (_resolvedIsOtherVideo(video, resolved)) {
        ShortVideoWeb.lastPlayUrlError = 'mismatch';
        DiagProbe.event('resolve-duration-mismatch', <String, Object?>{
          'key': video.key,
          'declaredMs': video.durationMs,
          'resolvedMs': resolved.durationMs,
          'kind': 'tiktok-relink',
        });
        return null;
      }
      // 交给播放器之前先确认这台设备真能从这条地址取到字节（iPad 黑屏的
      // 典型是 0 字节；顺便挑出能出流的那套 UA）。
      final egressUa = await _egressUa(resolved.url, platform, cookie);
      if (egressUa == null) {
        ShortVideoWeb.lastPlayUrlError = 'egress';
        DiagProbe.event('egress-blocked', <String, Object?>{
          'key': video.key,
          'host': Uri.tryParse(resolved.url)?.host ?? '',
        });
        return null;
      }
      ShortVideoPlayStats.noteNetwork(video.key, tiktok: true);
      _rememberResolved(video, resolved);
      diagStreamChoice(
        video: video,
        kind: 'tiktok-relink',
        url: resolved.url,
        userAgent: egressUa,
        referer: platform.referer,
        cookie: cookie,
        expiresAt: resolved.expiresAt,
      );
      return QueueMedia(
        url: resolved.url,
        userAgent: egressUa,
        referer: platform.referer,
        cookie: cookie,
      );
    }
  }
  if (!fresh) {
    final stable = await _probeStable(video, platform, cookie);
    if (stable != null) {
      ShortVideoPlayStats.noteNetwork(
        video.key,
        tiktok: platform == ShortVideoPlatform.tiktok,
      );
      diagStreamChoice(
        video: video,
        kind: 'stable-probe',
        url: stable,
        userAgent: playUa,
        referer: platform.referer,
        cookie: cookie,
      );
      return QueueMedia(
        url: stable,
        userAgent: playUa,
        referer: platform.referer,
        cookie: cookie,
      );
    }
  }
  // 只有本机解析的地址才走 stale-direct；别的设备的地址（TikTok 实测换会话
  // 就 403）排到最后，先让本机重解析一次，实在不行才拿它兜底。
  if (video.playUrl.isNotEmpty && urlUsableHere) {
    ShortVideoPlayStats.noteNetwork(
      video.key,
      tiktok: platform == ShortVideoPlatform.tiktok,
    );
    diagStreamChoice(
      video: video,
      kind: 'stale-direct',
      url: video.playUrl,
      userAgent: playUa,
      referer: platform.referer,
      cookie: cookie,
      expiresAt: video.playExpiresAt,
    );
    return QueueMedia(
      url: video.playUrl,
      userAgent: playUa,
      referer: platform.referer,
      cookie: cookie,
    );
  }
  final stable = await _probeStable(video, platform, cookie);
  if (stable != null) {
    ShortVideoPlayStats.noteNetwork(
      video.key,
      tiktok: platform == ShortVideoPlatform.tiktok,
    );
    diagStreamChoice(
      video: video,
      kind: 'stable-last',
      url: stable,
      userAgent: playUa,
      referer: platform.referer,
      cookie: cookie,
    );
    return QueueMedia(
      url: stable,
      userAgent: playUa,
      referer: platform.referer,
      cookie: cookie,
    );
  }
  // 最后一道：抖音条目在 15PM 解析完同步到 6S，签名直链早就过期，
  // `iesdouyin` 那条老接口也不一定还给。这时候回视频页重新解析一条
  // —— 以前只给 TikTok 做这一步，抖音同步过来的条目就只剩「必须先缓存」
  // 一条路。解析出来直接流式播，不落盘；真解析不出来才需要缓存。
  if (video.resolveId.isNotEmpty) {
    // 作者主页路线要 handle：把条目的 author 作为提示交给 Dart 解析器
    // （只有像 handle 的才生效，昵称带空格会自动忽略）。
    TikTokDartResolver.setAuthorHint(video.author);
    final resolved = await ShortVideoWeb.resolvePlayUrl(
      platformId: platform.id,
      videoId: video.resolveId,
      userAgent: platform.userAgent,
    );
    if (resolved != null && resolved.url.isNotEmpty) {
      if (platform == ShortVideoPlatform.tiktok &&
          _resolvedIsOtherVideo(video, resolved)) {
        ShortVideoWeb.lastPlayUrlError = 'mismatch';
        DiagProbe.event('resolve-duration-mismatch', <String, Object?>{
          'key': video.key,
          'declaredMs': video.durationMs,
          'resolvedMs': resolved.durationMs,
          'kind': 'relink-last',
        });
        return null;
      }
      // TikTok 这条兜底同样要看出流：手机能播、iPad 黑屏的差别就在这里。
      var finalUa = playUa;
      if (platform == ShortVideoPlatform.tiktok) {
        final egressUa = await _egressUa(resolved.url, platform, cookie);
        if (egressUa == null) {
          ShortVideoWeb.lastPlayUrlError = 'egress';
          DiagProbe.event('egress-blocked', <String, Object?>{
            'key': video.key,
            'host': Uri.tryParse(resolved.url)?.host ?? '',
            'kind': 'relink-last',
          });
          return null;
        }
        finalUa = egressUa;
      }
      ShortVideoPlayStats.noteNetwork(
        video.key,
        tiktok: platform == ShortVideoPlatform.tiktok,
      );
      _rememberResolved(video, resolved);
      diagStreamChoice(
        video: video,
        kind: 'relink-last',
        url: resolved.url,
        userAgent: finalUa,
        referer: platform.referer,
        cookie: cookie,
        expiresAt: resolved.expiresAt,
      );
      return QueueMedia(
        url: resolved.url,
        userAgent: finalUa,
        referer: platform.referer,
        cookie: cookie,
      );
    }
  }
  // 最后的最后：只剩别的设备解析的地址（本机 cookie 不匹配，大概率 403），
  // 本机重解析也没成，才拿它试一次，总比直接报错强。
  if (video.playUrl.isNotEmpty) {
    ShortVideoPlayStats.noteNetwork(
      video.key,
      tiktok: platform == ShortVideoPlatform.tiktok,
    );
    diagStreamChoice(
      video: video,
      kind: 'foreign-direct',
      url: video.playUrl,
      userAgent: playUa,
      referer: platform.referer,
      cookie: cookie,
      expiresAt: video.playExpiresAt,
    );
    return QueueMedia(
      url: video.playUrl,
      userAgent: playUa,
      referer: platform.referer,
      cookie: cookie,
    );
  }
  return null;
}

/// 解析回来的这条流，时长跟条目声明的差太多 → 它不是这条视频。
///
/// 2026-12-12 用户复测：有的条目「默认就错、连重试按钮都不给」——因为它被
/// 当成解析成功直接播了。这里在**交给播放器之前**用时长先卡一道：差
/// > max(3s, 20%) 就当作没解析出来（判未解析），绝不播别人的。
bool _resolvedIsOtherVideo(ShortVideo video, ShortVideoResolved resolved) {
  final declared = video.durationMs;
  final actual = resolved.durationMs;
  if (declared <= 0 || actual <= 0) return false;
  final diff = (actual - declared).abs();
  final tol = declared * 20 ~/ 100 > 3000 ? declared * 20 ~/ 100 : 3000;
  return diff > tol;
}

/// 把刚解析出来的直链和它的有效期写回收藏条目。
///
/// 不写回的话，每次播放都要重新开一次离屏网页解析（6S 上一条要几秒），
/// 而且刚解析完的地址在内存缓存里活不过 20 分钟。写回之后下一次直接用
/// `playExpiresAt` 判断，新鲜就跳过解析。
///
/// 只改这两个字段，不动 `updatedAt`——它是同步/去重的依据，被播放改写会
/// 让「远端谁更新」判错。
void _rememberResolved(ShortVideo video, ShortVideoResolved resolved) {
  if (resolved.url.isEmpty) return;
  // 只有「按条目 id 校验通过」的地址才允许落库。
  //
  // 2026-12-12 用户点出的病根：第一版把整页推荐流第一个 playAddr 的错地址存进了
  // 收藏，之后直接播库存、不再重解析 → **永远错**。从现在起，未校验的地址只能
  // 临时播这一次，绝不写回库存。
  if (!resolved.verified) {
    DiagProbe.event('url-not-persisted', <String, Object?>{
      'key': video.key,
      'host': Uri.tryParse(resolved.url)?.host ?? '',
    });
    return;
  }
  if (video.playUrl == resolved.url &&
      video.playExpiresAt == resolved.expiresAt &&
      video.playUrlDevice == ShortVideoDevice.id) {
    return;
  }
  final platform = ShortVideoPlatform.fromId(video.platform);
  if (platform == null) return;
  final list = ShortVideoRepo.load(platform);
  var changed = false;
  for (var i = 0; i < list.length; i++) {
    if (list[i].key != video.key) continue;
    list[i] = list[i].copyWith(
      playUrl: resolved.url,
      playExpiresAt: resolved.expiresAt,
      // 记下这条地址是哪台设备解析的：别的设备同步过去后靠它判断
      // 「地址不属于我，得用本机会话重解析」（见 ShortVideo.urlUsableHere）。
      playUrlDevice: ShortVideoDevice.id,
      // 条目自己没有时长（早期导入的 0 / 几百毫秒）时，把解析回来的真实时长
      // 学回去：下一次起播的「时长归属校验」就有依据，能挡住串台。
      durationMs: (list[i].durationMs <= 1000 && resolved.durationMs > 1000)
          ? resolved.durationMs
          : null,
      // 空壳条目（DOM 兜底/同步过来的）缺封面/标题/作者：解析回来的元数据
      // 顺手补上，下次同步就能把封面带到别的设备（不覆盖已有的非空值）。
      cover: (list[i].cover.trim().isEmpty && resolved.cover.trim().isNotEmpty)
          ? ShortVideo.thumbnailCover(resolved.cover)
          : null,
      desc: (list[i].desc.trim().isEmpty && resolved.title.trim().isNotEmpty)
          ? resolved.title.trim()
          : null,
      author: (list[i].author.trim().isEmpty && resolved.author.trim().isNotEmpty)
          ? resolved.author.trim()
          : null,
    );
    changed = true;
    break;
  }
  if (changed) ShortVideoRepo.save(platform, list);
}

/// 把「这条到底用了哪种地址、带了哪些 header」写进诊断包。
///
/// 用户实测 185 装上后 TikTok 仍然「不缓存就播不了」，光看代码推不出是哪一环
/// 断了：可能是解析没拿到地址、可能是拿到了但 CDN 拒、也可能是 header 没落到
/// 播放器。这个埋点把三件事一次记全，下次导出 diag zip 就能直接定位：
/// - `kind`：这条走的是本地缓存 / 签名直链 / 长期地址 / 重解析
/// - `headers`：实际下发给播放器的 header 名（不记值，避免把 cookie 写进日志）
/// - `cdn`：起播后 mpv 报的第一个错误（有的话）
void diagStreamChoice({
  required ShortVideo video,
  required String kind,
  required String url,
  required String userAgent,
  required String referer,
  required String cookie,
  int expiresAt = 0,
}) {
  final host = Uri.tryParse(url)?.host ?? '';
  DiagProbe.event('stream-choice', <String, Object?>{
    'key': video.key,
    'platform': video.platform,
    'kind': kind,
    'host': host,
    'isLocal': kind == 'local',
    // 只记「带没带」，绝不把 cookie 值写进日志。
    'hasCookie': cookie.isNotEmpty,
    'cookieLen': cookie.length,
    'uaKind': userAgent.isEmpty
        ? 'none'
        : (userAgent.contains('musically') ? 'app' : 'web'),
    'refererHost': Uri.tryParse(referer)?.host ?? '',
    'expiresIn': expiresAt <= 0
        ? -1
        : ((expiresAt - DateTime.now().millisecondsSinceEpoch) ~/ 1000),
  });
}

/// 这条设备该向 CDN 要什么清晰度。
///
/// 以前所有设备都写死 720p，15PM 用户报「画中画有时明显很糊」就是它——
/// 不是 6S 的性能策略波及高配机，是兜底地址把画质定死了。
/// 现在按内存分流：低内存（6S 这类）继续 720p，省流量也省解码；
/// 其它机型给 1080p。
String stableQualityForCurrentDevice() =>
    ShortVideoPerf.lowMemory ? '720p' : '1080p';

/// 老播放接口，多个域名各试一次（TikTok 单域名经常整片 403）。
List<String> stableUrls(ShortVideo video, {String? quality}) {
  if (video.videoId.isEmpty) return const [];
  // TikTok 一律不走这条长期接口。
  //
  // 两个原因叠在一起，而且都指向「会播成别的视频」：
  // 1. 它拼的 `?video_id=` 用的是 `videoId`——TikTok 上这个字段历史上存的是
  //    `video.id`（视频文件 id），不是条目 id；存量条目里还有被旧 bug 写串的。
  // 2. 这个接口对「有效但属于别人」的 id 也回真流，[_probe] 探活能过，
  //    于是被判成「可播」交给播放器——用户看到的就是点 A 播 B。
  //
  // 实测 tiktokv 这批域名长期回 400，本来就是死路；停用它不会更糟，
  // TikTok 只剩「详情页按条目 id 重解析 + 本地缓存文件」两条干净的路。
  if (video.platform == 'tiktok') return const [];
  final encoded = Uri.encodeComponent(video.videoId);
  final hosts = const [
    'https://www.iesdouyin.com/aweme/v1/play/',
    'https://aweme.snssdk.com/aweme/v1/play/',
  ];
  final q = (quality == null || quality.isEmpty)
      ? ''
      : '&ratio=$quality';
  return [
    for (final host in hosts) '$host?video_id=$encoded$q&line=0',
  ];
}

Future<String?> _probeStable(
  ShortVideo video,
  ShortVideoPlatform platform,
  String cookie,
) async {
  final userAgent = platform == ShortVideoPlatform.tiktok
      ? tiktokAppUserAgent
      : platform.userAgent;
  for (final url in stableUrls(video, quality: stableQualityForCurrentDevice())) {
    if (await _probe(url, userAgent, platform.referer, cookie)) return url;
  }
  return null;
}

/// 只取两个字节确认能播，别把整段视频拉下来。
Future<bool> _probe(
  String url,
  String userAgent,
  String referer,
  String cookie,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  var status = -1;
  var mime = '';
  try {
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    request.headers.set(HttpHeaders.refererHeader, referer);
    if (cookie.isNotEmpty) {
      request.headers.set(HttpHeaders.cookieHeader, cookie);
    }
    final response = await request.close().timeout(const Duration(seconds: 6));
    status = response.statusCode;
    mime = response.headers.contentType?.mimeType ?? '';
    final ok = (status == 200 || status == 206) && !mime.contains('html');
    await response.drain<void>();
    // 证据：探测到底成没成。用户实测 185 装了还是播不了，必须能证明
    // 「是探测全灭」还是「探测过了但播放被拒」——这条只在失败或非 200 时记，
    // 避免正常播放把日志刷满。
    if (!ok) {
      DiagProbe.event('probe-miss', <String, Object?>{
        'host': Uri.tryParse(url)?.host ?? '',
        'status': status,
        'mime': mime,
        'uaKind': userAgent.contains('musically') ? 'app' : 'web',
        'hasCookie': cookie.isNotEmpty,
      });
    }
    return ok;
  } catch (e) {
    DiagProbe.event('probe-error', <String, Object?>{
      'host': Uri.tryParse(url)?.host ?? '',
      'error': '$e',
      'uaKind': userAgent.contains('musically') ? 'app' : 'web',
    });
    return false;
  } finally {
    client.close(force: true);
  }
}

/// 每条 URL 上一次「能出流的 UA」缓存（10 分钟），避免每次起播都多打两次探测。
final Map<String, String> _egressUaCache = <String, String>{};
final Map<String, int> _egressUaAt = <String, int>{};

/// iPad 出流探测：用**即将下发给播放器的 header** 真打一次 Range 0-1。
///
/// 2026-12-11 用户 iPad 实测：TikTok 解析出的地址 iPhone 能播、iPad 黑屏。
/// mpv 拿到 0 字节就是黑屏 + positionMs 恒 0，UI 上看不出是"地址不对"还是
/// "这台机器拉不到"。这里在交给播放器之前先替它打一枪：读到 ≥1 字节才算
/// 真能出流，并把 status/contentLength/mime/bytes 全落进诊断。
///
/// 返回能出流的 UA：先试播放 UA，再试页面移动 UA（某些 CDN 对 UA 敏感）。
/// 两套都读不到字节 → 返回 null，调用方按「未解析」处理，不再黑屏干等。
Future<String?> _egressUa(
  String url,
  ShortVideoPlatform platform,
  String cookie,
) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final cachedUa = _egressUaCache[url];
  final at = _egressUaAt[url] ?? 0;
  if (cachedUa != null && nowMs - at < 10 * 60 * 1000) return cachedUa;
  final candidates = <String>{
    playbackUserAgentFor(platform),
    platform.mobileUserAgent,
  };
  for (final ua in candidates) {
    final r = await _probeEgress(url, ua, platform.referer, cookie);
    DiagProbe.event('egress-probe', <String, Object?>{
      'host': Uri.tryParse(url)?.host ?? '',
      'uaKind': ua.contains('musically') ? 'app' : 'web',
      'status': r.status,
      'contentLength': r.contentLength,
      'bytes': r.bytes,
      'mime': r.mime,
      'hasCookie': cookie.isNotEmpty,
    });
    if (r.bytes > 0) {
      _egressUaCache[url] = ua;
      _egressUaAt[url] = nowMs;
      return ua;
    }
  }
  return null;
}

/// 真读一次字节：Range 0-1 + 与播放器一致的 UA/referer/cookie。
Future<({int status, int contentLength, int bytes, String mime})> _probeEgress(
  String url,
  String userAgent,
  String referer,
  String cookie,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  var status = -1;
  var contentLength = -1;
  var bytes = 0;
  var mime = '';
  try {
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    if (referer.isNotEmpty) {
      request.headers.set(HttpHeaders.refererHeader, referer);
    }
    if (cookie.isNotEmpty) {
      request.headers.set(HttpHeaders.cookieHeader, cookie);
    }
    final response = await request.close().timeout(const Duration(seconds: 8));
    status = response.statusCode;
    contentLength = response.contentLength;
    mime = response.headers.contentType?.mimeType ?? '';
    try {
      await for (final chunk in response) {
        bytes += chunk.length;
        if (bytes > 0) break;
      }
    } catch (_) {}
  } catch (e) {
    DiagProbe.event('egress-error', <String, Object?>{
      'host': Uri.tryParse(url)?.host ?? '',
      'error': '$e',
    });
  } finally {
    client.close(force: true);
  }
  return (status: status, contentLength: contentLength, bytes: bytes, mime: mime);
}

/// B 站：先要 cid，再要 playurl，最后把画面和声音拼成 `edl://`。
///
/// media_kit 的 B 站播放就是这么做的（DASH 是两条流），这里照着来，
/// 这样「全选 → 下一首播放」的队列里可以混着 B 站和抖音/TikTok。
Future<QueueMedia?> _resolveBili(String bvid, {int? cid}) async {
  try {
    final resolvedCid =
        cid ?? (await VideoHttp.videoIntro(bvid: bvid)).dataOrNull?.cid;
    if (resolvedCid == null) return null;

    final play = await VideoHttp.videoUrl(
      bvid: bvid,
      cid: resolvedCid,
      qn: Pref.defaultVideoQa,
      tryLook: true,
      videoType: VideoType.ugc,
    );
    final response = play.dataOrNull;
    if (response == null) return null;
    final dash = response.dash;
    final videos = dash?.video;
    if (videos == null || videos.isEmpty) {
      // DASH 拿不到时退老接口的分片流（durl），与原生
      // `_buildNetworkSource` 的兜底一致：单条直接播，多条拼 edl 并带分段时长。
      final durl = response.durl;
      if (durl != null && durl.isNotEmpty) {
        if (durl.length == 1) {
          final only = VideoUtils.getCdnUrl(durl.single.playUrls);
          if (only.isEmpty) return null;
          DiagProbe.event('bili-resolve', <String, Object?>{
            'qn': Pref.defaultVideoQa,
            'path': 'durl-single',
            'candidates': 1,
          });
          return QueueMedia(
            url: only,
            userAgent: _biliUserAgent,
            referer: 'https://www.bilibili.com',
          );
        }
        final sb = StringBuffer('edl://!no_chapters;');
        for (final item in durl) {
          final length = item.length;
          if (length == null || length <= 0) return null;
          final url = VideoUtils.getCdnUrl(item.playUrls);
          if (url.isEmpty) return null;
          sb.write('%${url.length}%$url,length=${length / 1000};');
        }
        DiagProbe.event('bili-resolve', <String, Object?>{
          'qn': Pref.defaultVideoQa,
          'path': 'durl-multi',
          'candidates': durl.length,
        });
        return QueueMedia(
          url: sb.toString(),
          userAgent: _biliUserAgent,
          referer: 'https://www.bilibili.com',
        );
      }
      return null;
    }
    // supportFormats 是「按画质列可用编码」的表，接口偶发不给。
    // 它为空不代表没有流：dash.video 里本来就有可用地址，旧实现直接取
    // 第一条的 baseUrl 也能播。所以这里只把它当「优选依据」，
    // 缺失时退回按画质 id 挑，绝不能让整条 B 站视频被跳过。
    final supportFormats = response.supportFormats;
    final hasFormats = supportFormats != null && supportFormats.isNotEmpty;

    final VideoItem targetVideo;
    if (hasFormats) {
      final (_, _, _, VideoItem picked) = VideoUtils.findTargetVideo(
        videos,
        Pref.defaultVideoQa,
        response.acceptQuality,
        supportFormats,
        Pref.preferCodecs,
      );
      targetVideo = picked;
    } else {
      targetVideo = videos.firstWhere(
        (e) => e.id == Pref.defaultVideoQa,
        orElse: () => videos.first,
      );
    }

    final videoUrl = VideoUtils.getCdnUrl(targetVideo.playUrls);
    if (videoUrl.isEmpty) return null;

    // 音频是 DASH 的第二条流，没有它画面照样能播（只是没声音）。
    // getCdnUrl 在 playUrls 为空时会抛 StateError，外层 catch 会因此
    // 丢掉整条视频——所以先判空，取不到就降级成「无音频」。
    final audios = dash?.audio;
    var audioUrl = '';
    if (audios != null && audios.isNotEmpty) {
      try {
        final AudioItem targetAudio = VideoUtils.findTargetAudio(
          audios,
          Pref.defaultAudioQa,
        );
        if (targetAudio.playUrls.isNotEmpty) {
          audioUrl = VideoUtils.getCdnUrl(
            targetAudio.playUrls,
            isAudio: true,
          );
        }
      } catch (_) {
        audioUrl = '';
      }
    }

    DiagProbe.event('bili-resolve', <String, Object?>{
      'qn': Pref.defaultVideoQa,
      'quality': targetVideo.id,
      'usedFormats': hasFormats,
      'videoHost': Uri.tryParse(videoUrl)?.host ?? '',
      'audioHost': audioUrl.isEmpty
          ? ''
          : (Uri.tryParse(audioUrl)?.host ?? ''),
      'hasAudio': audioUrl.isNotEmpty,
      'candidates': videos.length,
    });

    final url = audioUrl.isEmpty
        ? videoUrl
        : 'edl://!no_chapters;%${videoUrl.length}%$videoUrl;'
              '!new_stream;!no_chapters;%${audioUrl.length}%$audioUrl';
    return QueueMedia(
      url: url,
      userAgent: _biliUserAgent,
      referer: 'https://www.bilibili.com',
    );
  } catch (_) {
    return null;
  }
}
