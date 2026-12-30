import 'dart:convert';

/// 抖音 / TikTok 共用的平台描述。
///
/// 两个站的网页版结构几乎一样：React 前端 + 需要签名的 JSON 接口。抓取、
/// 解析、播放共用一套代码，只在这里区分 URL、UA 和字段名。
enum ShortVideoPlatform {
  douyin(
    id: 'douyin',
    title: '抖音收藏',
    album: '抖音',
    homeUrl: 'https://www.douyin.com/',
    favoritesUrl: 'https://www.douyin.com/user/self?showTab=favorite_collection',
    referer: 'https://www.douyin.com/',
    userAgent:
        'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) '
        'Version/17.4 Safari/605.1.15',
    mobileUserAgent:
        'Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) '
        'Version/15.0 Mobile/15E148 Safari/604.1',
    loginUrl: 'https://sso.douyin.com/',
    cookieDomainNeedle: 'douyin.com',
    tabTitles: ['收藏', '收藏夹'],
    markers: ['aweme_list', 'aweme_detail'],
  ),
  tiktok(
    id: 'tiktok',
    title: 'TikTok 收藏',
    album: 'TikTok',
    homeUrl: 'https://www.tiktok.com/',
    favoritesUrl: 'https://www.tiktok.com/@me',
    referer: 'https://www.tiktok.com/',
    userAgent:
        'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) '
        'Version/17.4 Safari/605.1.15',
    mobileUserAgent:
        'Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) '
        'Version/15.0 Mobile/15E148 Safari/604.1',
    loginUrl: 'https://www.tiktok.com/login',
    cookieDomainNeedle: 'tiktok.com',
    tabTitles: ['收藏', 'Favorites', 'Favorite'],
    markers: ['itemList', 'itemStruct', 'item_list'],
  );

  const ShortVideoPlatform({
    required this.id,
    required this.title,
    required this.album,
    required this.homeUrl,
    required this.favoritesUrl,
    required this.referer,
    required this.userAgent,
    required this.mobileUserAgent,
    required this.loginUrl,
    required this.cookieDomainNeedle,
    required this.tabTitles,
    required this.markers,
  });

  final String id;
  final String title;
  final String album;
  final String homeUrl;

  /// 收藏页。登录在首页做，抓取在收藏页做——`/user/self` 未登录时是半残页，
  /// 直接当首页会连登录按钮都点不动。
  final String favoritesUrl;
  final String referer;
  final String userAgent;
  final String mobileUserAgent;

  /// 站点自己的登录页（抖音是 sso.douyin.com）。
  final String loginUrl;
  final String cookieDomainNeedle;
  final List<String> tabTitles;

  /// 响应体里出现这些键才值得回传。
  final List<String> markers;

  String get siteUrl => album == '抖音'
      ? 'https://www.douyin.com/'
      : 'https://www.tiktok.com/';

  /// 确定能渲染出登录表单的地址。
  ///
  /// 抖音的 `sso.douyin.com` 只是落地页，卸载重装后 data store 是空的，
  /// 6S 上经常是一张白纸；passport 授权地址不依赖首页前端，加载完就有
  /// 二维码/手机号表单。原生侧也用同一个地址，两边保持一致。
  String get loginFallbackUrl => id == 'douyin'
      ? 'https://sso.douyin.com/passport/web/login/?aid=6383'
            '&account_sdk_source=web&sdk_version=2.2.4'
            '&redirect_uri=https%3A%2F%2Fwww.douyin.com%2F'
      : 'https://www.tiktok.com/login';

  String shareUrl(String videoId) => id == 'douyin'
      ? 'https://www.douyin.com/video/$videoId'
      : 'https://www.tiktok.com/@i/video/$videoId';

  static ShortVideoPlatform? fromId(String? value) {
    for (final platform in values) {
      if (platform.id == value) return platform;
    }
    return null;
  }
}

/// 从抖音 / TikTok App 复制出来的一段分享文本里解析出的视频链接。
///
/// 完整链接直接带 videoId；`v.douyin.com` / `vm.tiktok.com` 这类短链本身
/// 不含 id，先让 [ShortVideoWeb.expandShortLink] 跟一次 HTTP 重定向，再回来
/// 重新解析。这样既不需要登录收藏夹，也不用在原生侧另开一个接口。
class ShortVideoShareLink {
  const ShortVideoShareLink({
    required this.platform,
    this.videoId = '',
    this.shortUrl,
  });

  final ShortVideoPlatform platform;
  final String videoId;

  /// 短链地址；只有 [videoId] 为空、需要展开时才不为 null。
  final String? shortUrl;

  bool get hasVideoId => videoId.isNotEmpty;

  /// 与本地收藏一致的唯一键。
  String get key => '${platform.id}:$videoId';

  /// 解析分享文本里的第一条可识别链接，找不到返回 null。
  static ShortVideoShareLink? parse(String input) {
    final text = input.trim();
    if (text.isEmpty) return null;
    for (final match in _urlPattern.allMatches(text)) {
      final link = _parseUrl(_trimUrl(match.group(0)!));
      if (link != null) return link;
    }
    return null;
  }

  static ShortVideoShareLink? _parseUrl(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasAuthority) return null;
    final host = uri.host.toLowerCase();
    final platform = _platformForHost(host);
    if (platform == null) return null;
    final videoId = _videoId(uri);
    if (videoId.isNotEmpty) {
      return ShortVideoShareLink(platform: platform, videoId: videoId);
    }
    if (_shortHosts.contains(host) || _isTiktokSharePath(uri)) {
      return ShortVideoShareLink(
        platform: platform,
        shortUrl: uri.toString(),
      );
    }
    return null;
  }

  static ShortVideoPlatform? _platformForHost(String host) {
    if (host == 'douyin.com' ||
        host.endsWith('.douyin.com') ||
        host == 'iesdouyin.com' ||
        host.endsWith('.iesdouyin.com')) {
      return ShortVideoPlatform.douyin;
    }
    if (host == 'tiktok.com' || host.endsWith('.tiktok.com')) {
      return ShortVideoPlatform.tiktok;
    }
    return null;
  }

  /// 抖音 `www.douyin.com/video/<id>`、`iesdouyin.com/share/video/<id>`，
  /// TikTok `www.tiktok.com/@user/video/<id>`，以及移动版的 `/v/<id>.html`。
  static String _videoId(Uri uri) {
    final segments = uri.pathSegments;
    for (var i = 0; i < segments.length - 1; i++) {
      final segment = segments[i].toLowerCase();
      if (segment != 'video' && segment != 'v') continue;
      final match = RegExp(r'^(\d+)').firstMatch(segments[i + 1]);
      if (match != null) return match.group(1)!;
    }
    for (final key in const ['modal_id', 'item_id', 'video_id']) {
      final value = uri.queryParameters[key];
      if (value != null && RegExp(r'^\d+$').hasMatch(value)) return value;
    }
    return '';
  }

  /// 分享文本经常把 URL 和中文标点粘在一起，先去掉尾部标点。
  static String _trimUrl(String value) {
    var end = value.length;
    while (end > 0) {
      final char = value[end - 1];
      if (const {
        '，',
        '。',
        '！',
        '？',
        '；',
        '：',
        '）',
        '】',
        '》',
        '」',
        '』',
        '”',
        '’',
        ',',
        '.',
        '!',
        '?',
        ';',
        ':',
        ')',
        ']',
        '}',
        '>',
      }.contains(char)) {
        end--;
        continue;
      }
      break;
    }
    return value.substring(0, end);
  }

  static const Set<String> _shortHosts = {
    'v.douyin.com',
    'vm.tiktok.com',
    'vt.tiktok.com',
  };

  /// TikTok App 分享常见 `https://www.tiktok.com/t/ZT…/` 这种短链，
  /// 和 vm/vt 一样要跟一次重定向才能拿到带 id 的地址。
  static bool _isTiktokSharePath(Uri uri) {
    final segments = uri.pathSegments;
    return segments.length >= 2 && segments.first.toLowerCase() == 't';
  }

  static final RegExp _urlPattern = RegExp(
    r'https?://[^\s<>"“”‘’]+',
    caseSensitive: false,
  );
}

/// 一条短视频。字段名与 WebDAV 同步用的 JSON 一一对应，Kumone 和 PiliPlus
/// 读写同一个远端文件。
class ShortVideo {
  const ShortVideo({
    required this.id,
    required this.platform,
    required this.desc,
    required this.author,
    required this.cover,
    required this.durationMs,
    required this.playUrl,
    this.videoId = '',
    this.updatedAt = 0,
    this.playExpiresAt = 0,
    this.playUrlDevice = '',
  });

  final String id;
  final String platform;
  final String desc;
  final String author;
  final String cover;
  final int durationMs;
  final String playUrl;

  /// 站点自己的视频 id（抖音是 `play_addr.uri`）。用它拼出来的地址不带过期
  /// 签名，同步到别的手机、或者放几个小时之后都还能播。
  final String videoId;
  final double updatedAt;

  /// `playUrl` 这条直链的真实过期时间（毫秒时间戳），0 表示未知。
  ///
  /// 与 [updatedAt] 是两件事：`updatedAt` 记的是「这条记录最后被写入」，
  /// 同步/去重/补封面都会改它；这里只记 CDN 签名什么时候失效。
  /// 播放路径用它判断能不能直接用这条地址，不再靠写入时间猜。
  final int playExpiresAt;

  /// 这条 `playUrl` 是哪台设备解析出来的（本机安装 id，空 = 旧版本写的未知）。
  ///
  /// 2026-12-30 实测：TikTok 的签名直链和页面下发的 `tt_chain_token` 会话
  /// cookie 是绑死的——同一视频，会话 1 的地址 + 会话 1 的 token 是 206，
  /// 换成会话 2 的 token 立刻 403。所以 A 机解析的地址同步到 B 机之后
  /// 不能直接播/缓存（B 的 cookie 罐里是另一套会话），必须在 B 机重新解析。
  /// 有了这个字段，B 机一看 `playUrlDevice != 本机` 就知道这条地址不属于
  /// 自己，不用先拿它去撞一次 403 再等看门狗救场。
  final String playUrlDevice;

  /// 不带过期签名的播放地址；没有 `videoId` 时返回 null。
  ///
  /// [quality] 是给 CDN 的清晰度提示。以前这里写死 `ratio=720p`，于是任何
  /// 设备只要回退到这条长期地址就被压成 720p——15PM 用户报「画中画有时明显
  /// 很糊」就是这个：不是性能策略波及高配机，是兜底地址把画质写死了。
  ///
  /// 现在由调用方按设备能力给：6S 这类低内存机继续 720p（省流量、解码压力小），
  /// 其它机型给 1080p。不传则不带 ratio，让服务端按原始清晰度返回。
  String? stableUrl({String? quality}) {
    // TikTok 不给长期地址：见 queue.dart `stableUrls` 的注释——
    // 这条接口对「属于别人的有效 id」也回真流，探活能过，会播成别的视频。
    if (platform == 'tiktok') return null;
    if (videoId.isEmpty) return null;
    final encoded = Uri.encodeComponent(videoId);
    final ratio = (quality == null || quality.isEmpty)
        ? ''
        : '&ratio=$quality';
    return 'https://www.iesdouyin.com/aweme/v1/play/'
        '?video_id=$encoded$ratio&line=0';
  }

  /// 跨 App 的唯一键（不同平台的数字 id 会撞）。
  String get key => '$platform:$id';

  /// 解析播放地址时该用的 id。
  ///
  /// TikTok 必须用条目 id（`aweme_id` / item id，存在 [id] 里）：详情页
  /// `/@i/video/<id>`、长期接口 `aweme/v1/play/?video_id=`、以及
  /// `ShortVideoWeb._playUrlCache` 的键都认它。
  ///
  /// [videoId] 在 TikTok 上曾经取的是 `video.id`（视频文件 id），与条目 id
  /// 不是一回事，于是缓存键全部错位、互相串台。2026-12-09 用户实测
  /// （iPad build 212）：收藏里大部分 TikTok 条目播出来是别的视频，
  /// 诊断里条目声明 durationMs=44000 而 mpv 实际打开 36870ms。
  ///
  /// 历史数据里那些错的 `videoId` 已经落库，不能指望它自己变对——所以这里
  /// 以 [id] 为准，老条目也能被正确解析。
  ///
  /// 抖音保持原样：[videoId] 存的是 `play_addr.uri`，长期接口认它。
  String get resolveId {
    if (platform == 'tiktok') return id.isNotEmpty ? id : videoId;
    return videoId.isNotEmpty ? videoId : id;
  }

  /// 这条 `playUrl` 能不能在本机直接拿来播 / 下载。
  ///
  /// * 地址为空 → 不能；
  /// * 本机 id 取不到（存储还没就绪）→ 不拦，维持旧行为；
  /// * `playUrlDevice` 是本机 → 能；
  /// * 没记设备（旧版本写的）→ TikTok 一律当作别的设备（它的地址和会话
  ///   cookie 绑死，实测换会话就是 403），抖音仍按旧行为放行；
  /// * 记的是别的设备 → 不能。
  bool urlUsableHere(String deviceId) {
    if (playUrl.trim().isEmpty) return false;
    if (deviceId.isEmpty) return true;
    if (playUrlDevice.isNotEmpty) return playUrlDevice == deviceId;
    return platform != 'tiktok';
  }

  /// 这条是否还「没解析完整」，列表据此标「未解析」。
  ///
  /// 以前只有点进去、等播放页报错才知道这条是坏的：列表上除了一行
  /// 「未知作者 / 0:00 / 空封面」和正常条目长得一样（2026-12-09 截图）。
  /// 判据取三条里任一成立：
  /// - 标题空或还是占位文案；
  /// - 作者空（早期解析器只带回了标题）；
  /// - 地址空，或者离过期不到 5 分钟（解析完到真正起播还要走 setDataSource）。
  ///
  /// 只用于「标记 + 优先级」，不直接决定能不能播：真正的判定在播放链路。
  bool get metaMissing =>
      desc.trim().isEmpty ||
      desc.trim() == '分享链接添加的视频' ||
      author.trim().isEmpty ||
      playUrl.isEmpty ||
      (playExpiresAt > 0 &&
          playExpiresAt - DateTime.now().millisecondsSinceEpoch <
              5 * 60 * 1000);

  String get title => desc.trim().isEmpty ? '短视频' : desc.trim();

  /// 只保留能当缩略图用的封面地址。
  ///
  /// 平台的 `cover` 字段本身就是生成好的小图；`origin_cover` / `dynamic_cover`
  /// 是原图和动图，6S 空间有限，一律不落库。不是 http(s) 地址（例如 `data:`
  /// 内联大图）也直接丢掉——宁可显示占位图，也不把大图写进收藏缓存。
  ///
  /// 这里只做格式校验：URL 里看不出 `cover` 还是 `origin_cover`（同一 CDN、
  /// 同一种变换串），所以「不存原图」不能靠在这里猜标记，而是靠调用点只把
  /// 解析链路的 `video.cover` 传进来——原生 resolve 的 cover 有可能来自
  /// `origin_cover` / `dynamic_cover` 回退，一律不写库（见 view.dart 的
  /// `_backfillMetaRound`）。
  static String thumbnailCover(String raw) {
    var url = raw.trim();
    if (url.isEmpty) return '';
    // 有的接口给的是协议相对地址（//host/...）；补上 https 才能交给
    // Image.network 加载，也避免把能用的缩略图当成空值丢掉。
    if (url.startsWith('//')) url = 'https:$url';
    final lower = url.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return '';
    }
    return url;
  }

  String get durationText {
    if (durationMs <= 0) return '--:--';
    final total = durationMs ~/ 1000;
    return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
  }

  ShortVideo copyWith({
    String? desc,
    String? author,
    String? cover,
    int? durationMs,
    String? playUrl,
    String? videoId,
    double? updatedAt,
    int? playExpiresAt,
    String? playUrlDevice,
    /// 显式把地址清空（配合 [playExpiresAt] 归零）。
    ///
    /// `playUrl: null` 走的是「不改」，没法表达「清掉」，所以另开一个开关。
    /// 用于发现这条库存地址其实属于别的视频时把它清掉，逼下一次按条目 id 重解析。
    bool clearPlayUrl = false,
  }) => ShortVideo(
    id: id,
    platform: platform,
    desc: desc ?? this.desc,
    author: author ?? this.author,
    cover: cover ?? this.cover,
    durationMs: durationMs ?? this.durationMs,
    playUrl: clearPlayUrl ? '' : (playUrl ?? this.playUrl),
    videoId: videoId ?? this.videoId,
    updatedAt: updatedAt ?? this.updatedAt,
    playExpiresAt: clearPlayUrl ? 0 : (playExpiresAt ?? this.playExpiresAt),
    playUrlDevice: clearPlayUrl ? '' : (playUrlDevice ?? this.playUrlDevice),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'platform': platform,
    'desc': desc,
    'author': author,
    'cover': ShortVideo.thumbnailCover(cover),
    'durationMS': durationMs,
    'playURL': playUrl,
    'videoID': videoId,
    'updatedAt': updatedAt,
    'playExpiresAt': playExpiresAt,
    'playUrlDevice': playUrlDevice,
  };

  factory ShortVideo.fromJson(Map<String, dynamic> json) {
    final playUrl = '${json['playURL'] ?? json['playUrl'] ?? ''}';
    return ShortVideo(
      id: '${json['id'] ?? ''}',
      platform: _normalizePlatform('${json['platform'] ?? ''}', playUrl),
      desc: '${json['desc'] ?? ''}',
      author: '${json['author'] ?? ''}',
      cover: ShortVideo.thumbnailCover('${json['cover'] ?? ''}'),
      durationMs: json['durationMS'] is num
          ? (json['durationMS'] as num).toInt()
          : int.tryParse('${json['durationMS'] ?? ''}') ?? 0,
      playUrl: playUrl,
      videoId: '${json['videoID'] ?? json['videoId'] ?? ''}',
      updatedAt: (json['updatedAt'] as num?)?.toDouble() ?? 0,
      playExpiresAt: (json['playExpiresAt'] as num?)?.toInt() ?? 0,
      playUrlDevice: '${json['playUrlDevice'] ?? ''}',
    );
  }

  /// 远端文件可能是别的版本写的：平台名大小写不一、或者干脆没这个字段。
  /// 认不出来就看播放地址的域名——别把 TikTok 的条目塞进抖音列表。
  static String _normalizePlatform(String raw, String playUrl) {
    final value = raw.trim().toLowerCase();
    if (value.contains('tiktok') || value == 'tt') return 'tiktok';
    if (value.contains('douyin') || value == 'dy' || value == '抖音') {
      return 'douyin';
    }
    if (playUrl.toLowerCase().contains('tiktok')) return 'tiktok';
    return 'douyin';
  }
}

/// 原生重新解析直链时顺手带回来的视频元数据。
///
/// 只用来补标题 / 作者 / 封面 / 时长；`url` 仍是可播直链。
class ShortVideoResolved {
  const ShortVideoResolved({
    required this.url,
    this.title = '',
    this.author = '',
    this.cover = '',
    this.durationMs = 0,
    this.expiresAt = 0,
    this.metaIncomplete = false,
    this.verified = false,
  });

  /// 这条地址是否**按条目 id 校验过**（取自「属于本条 id」的对象窗口）。
  ///
  /// 2026-12-12 用户点出病根：第一版把「整页第一个 playAddr」的错地址**落库**了，
  /// 之后直接播库存、不再重解析 → 永远错。所以从现在起：
  /// **只有 verified 的地址才允许写回收藏**；整页猜来的地址只用来临时播一次，
  /// 绝不落库。
  final bool verified;

  final String url;
  final String title;
  final String author;
  final String cover;
  final int durationMs;

  /// 这次解析只拿到了地址，没拿到标题/作者/时长这类元数据。
  ///
  /// 兜底链路（`aweme/v1/play/?video_id=` 长期接口、带 cookie 的网页播放页）
  /// 只能拼出一条 URL，给不出元数据。以前这种结果和「完整解析」长得一样，
  /// 调用方看到 `url.isNotEmpty` 就当成功落库，于是收藏里出现一批
  /// 「未知作者 / 0:00 / 无封面」的条目——用户 2026-12-09 报的正是这个。
  ///
  /// 现在显式标出来：导入路径据此走「只拿到地址、可能播不了」的提示，
  /// 而不是显示「已添加 N 条」。
  final bool metaIncomplete;

  /// 这条直链的过期时间（毫秒时间戳），0 表示未知。
  ///
  /// 以前判断直链新不新鲜用的是收藏条目的 `updatedAt`——那是「这条记录最后
  /// 一次被写入的时间」，跟 CDN 签名什么时候失效毫无关系。15PM 解析完同步到
  /// 6S 的条目 `updatedAt` 是同步那一刻，直链却早就过期，于是被判成「新鲜」
  /// 直接丢给播放器，必然播不了。
  ///
  /// 现在从直链本身取：CDN 的 `Expires` 头 / URL 里的 `expire`/`x-expires`
  /// 参数。取不到就是 0，调用方按「未知」处理（宁可多解析一次）。
  final int expiresAt;

  /// 这条直链是否还值得直接用。
  ///
  /// 留 5 分钟余量：解析完成到真正起播之间还要走 setDataSource，掐着点用
  /// 很容易刚好在起播那一刻过期。未知过期时间（0）视为「不确定」，由调用方
  /// 决定——播放路径上宁可当它不新鲜，多解析一次也不要把 403 丢给用户。
  bool get isFresh {
    if (expiresAt <= 0) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    return expiresAt - now > 5 * 60 * 1000;
  }
}

/// 一次增量解析的结果。
///
/// `skipped` 是只看了 id 就跳过的条数，`parsed` 是真正进入逐条字段解析的条数；
/// 两者相加等于响应里可识别的条目总数（不含解析失败的条目）。
class ShortVideoParseResult {
  const ShortVideoParseResult({
    this.videos = const [],
    this.updates = const [],
    this.skipped = 0,
    this.parsed = 0,
  });

  final List<ShortVideo> videos;

  /// 已存在、但本次响应里带回了新字段（主要是封面）的条目。
  ///
  /// 直接同步先拿到收藏列表、随后才收到详情响应时，详情里的封面不能因为
  /// key 已存在就被整条跳过。
  final List<ShortVideo> updates;

  final int skipped;
  final int parsed;

  int get count => videos.length;
}

abstract final class ShortVideoParser {
  /// 解析网页里截获的一段 JSON。
  ///
  /// 抖音是 `aweme_list` / `aweme_detail`，TikTok 是 `itemList` / `itemStruct`；
  /// `video` 字段名也不同（`play_addr` vs `playAddr`），`duration` 一个是
  /// 毫秒一个是秒。
  static List<ShortVideo> fromResponseBody(
    String body,
    ShortVideoPlatform platform,
  ) {
    if (body.length < 40) return const [];
    if (!platform.markers.any(body.contains)) return const [];
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return const [];
      return fromJsonObject(decoded.cast<String, dynamic>(), platform);
    } catch (_) {
      return const [];
    }
  }

  static List<ShortVideo> fromJsonObject(
    Map<String, dynamic> root,
    ShortVideoPlatform platform,
  ) {
    return _itemMaps(root)
        .map((e) => _fromItem(e, platform))
        .whereType<ShortVideo>()
        .toList();
  }

  /// 只解析还没见过的条目。
  ///
  /// 旧流程每条响应都整段解析，一个收藏夹几百条时，加一个好视频也要把所有旧
  /// 条目重新走一遍字段提取。这里先只取 id 与 [knownKeys] 比对，命中就跳过，
  /// 不再构造 `ShortVideo`——平台列表必须重拉时，旧条目的成本只剩一次
  /// 字符串比较。
  static ShortVideoParseResult parseIncremental(
    String body,
    ShortVideoPlatform platform, {
    required Set<String> knownKeys,
    Set<String> fillKeys = const {},
  }) {
    if (body.length < 40) return const ShortVideoParseResult();
    if (!platform.markers.any(body.contains)) {
      return const ShortVideoParseResult();
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return const ShortVideoParseResult();
      final items = _itemMaps(decoded.cast<String, dynamic>());
      final videos = <ShortVideo>[];
      final updates = <ShortVideo>[];
      final seen = <String>{};
      final filled = <String>{};
      var skipped = 0;
      var parsed = 0;
      for (final item in items) {
        final id = _itemId(item);
        if (id.isEmpty) {
          skipped++;
          continue;
        }
        final key = '${platform.id}:$id';
        if (!knownKeys.contains(key)) {
          // 新增条目照旧：同一段响应里重复出现只算一次。
          if (!seen.add(key)) {
            skipped++;
            continue;
          }
          parsed++;
          final video = _fromItem(item, platform);
          if (video != null) videos.add(video);
          continue;
        }
        // 已知但还缺封面：允许再解析一次，从详情响应里把封面补回来。
        // 只有真正拿到封面才标记 key，否则同一响应里后面带封面的详情会被
        // 前面无封面的条目挡住；每个 key 最多回传一条 update。
        if (fillKeys.contains(key) && !filled.contains(key)) {
          parsed++;
          final video = _fromItem(item, platform);
          if (video != null && video.cover.isNotEmpty) {
            updates.add(video);
            filled.add(key);
          }
          continue;
        }
        skipped++;
      }
      return ShortVideoParseResult(
        videos: videos,
        updates: updates,
        skipped: skipped,
        parsed: parsed,
      );
    } catch (_) {
      return const ShortVideoParseResult();
    }
  }

  /// 从响应对象里取出所有候选条目（不解析字段）。
  /// 只数「顶层列表键」里的条目数（itemList / item_list / aweme_list）。
  ///
  /// 用于「这条响应是不是收藏夹」的核对：被白名单拒掉的响应，统计它里面
  /// 有多少条，落 `rejected-not-favorite`，让人能对比"被丢了多少条不是收藏的"。
  static int countItems(String body) {
    if (body.length < 40) return 0;
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return 0;
      return _itemMaps(decoded.cast<String, dynamic>()).length;
    } catch (_) {
      return 0;
    }
  }

  /// 诊断用：只报第一段条目的字段形状（键名，不含值）。
  /// 抓取「收到 N 段却没新增」时一眼看出接口给的字段是不是变了。
  static String describeFirstItem(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return 'not-json-object';
      final items = _itemMaps(decoded.cast<String, dynamic>());
      if (items.isEmpty) return 'items=0';
      final first = items.first;
      final nested = first['itemStruct'];
      final src = nested is Map ? nested.cast<String, dynamic>() : first;
      final video = src['video'];
      final vkeys = video is Map
          ? video.keys.take(24).join(',')
          : 'video:${video.runtimeType}';
      return 'itemKeys=${src.keys.take(24).join(',')}|videoKeys=$vkeys';
    } catch (_) {
      return '';
    }
  }

  static List<Map<String, dynamic>> _itemMaps(Map<String, dynamic> root) {
    for (final key in const [
      'aweme_list',
      'itemList',
      'item_list',
      'awemeList',
    ]) {
      final list = root[key];
      if (list is List) {
        return list
            .whereType<Map>()
            .map((e) => e.cast<String, dynamic>())
            .toList();
      }
    }
    for (final key in const ['aweme_detail', 'itemStruct', 'itemInfo']) {
      final detail = root[key];
      if (detail is Map) return [detail.cast<String, dynamic>()];
    }
    // 少数接口把列表再包一层 data。
    final data = root['data'];
    if (data is List) {
      final items = data
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
      if (items.isNotEmpty) return items;
    }
    if (data is Map) {
      final nested = _itemMaps(data.cast<String, dynamic>());
      if (nested.isNotEmpty) return nested;
    }
    return const [];
  }

  /// 与 `_fromItem` 完全一致的 id 取法，避免判重和解析认的不是同一条。
  static String _itemId(Map<String, dynamic> item) {
    final nested = item['itemStruct'];
    final source = nested is Map ? nested.cast<String, dynamic>() : item;
    return '${source['aweme_id'] ?? source['id'] ?? item['aweme_id'] ?? item['id'] ?? ''}';
  }

  static ShortVideo? _fromItem(
    Map<String, dynamic> item,
    ShortVideoPlatform platform,
  ) {
    // 有的接口把条目包一层：{ "itemStruct": { ... } }（App 端格式）。
    final nested = item['itemStruct'];
    final source = nested is Map ? nested.cast<String, dynamic>() : item;

    final id = _itemId(item);
    if (id.isEmpty) return null;
    final video = source['video'] ?? item['video'];
    final videoMap = video is Map
        ? video.cast<String, dynamic>()
        : const <String, dynamic>{};

    String? playUrl;
    var durationMs = 0;
    var cover = '';
    var videoId = '';

    switch (platform) {
      case ShortVideoPlatform.douyin:
        playUrl = _firstUrl(videoMap, const [
          'play_addr_h264',
          'play_addr',
          'download_addr',
        ]);
        videoId = _uri(videoMap);
        durationMs = _int(videoMap['duration']) ?? 0;
        cover =
            _coverUrl(videoMap, const ['cover', 'coverUrl', 'cover_url']) ??
            _coverUrl(source, const ['cover', 'coverUrl', 'cover_url']) ??
            '';
      case ShortVideoPlatform.tiktok:
        playUrl = _tiktokPlayUrl(videoMap);
        // TikTok 的 `video.id` 是视频文件 id，**不是**条目 id（aweme_id / item id）。
        // 解析详情页、拼长期接口、做缓存键都必须用条目 id。
        //
        // 2026-12-09 用户实测（iPad build 212）：收藏里大部分 TikTok 条目播出来
        // 是别的视频。真机诊断里条目声明 durationMs=44000，mpv 实际打开 36870ms；
        // `stream-choice` 在 open-start 后 34ms 就返回（真实解析要 3980ms），
        // 说明命中的是缓存、这条压根没解析过。根因就是这里取错层级：
        // videoId 拿的是 `video.id`，与条目 id 对不上，于是
        // `ShortVideoWeb._playUrlCache` 的 key 塌成同一个槽，谁先解析成功
        // 其他条目就读到谁的地址。
        //
        // 现在以条目 id 为准（它就是 aweme_id），`video.id` 只作兜底。
        videoId = id.isNotEmpty
            ? id
            : (_string(videoMap['id']) ?? _string(videoMap['videoID']) ?? '');
        // TikTok 的 duration 是秒。
        durationMs = (_int(videoMap['duration']) ?? 0) * 1000;
        cover =
            _coverUrl(videoMap, const ['cover', 'coverUrl', 'cover_url']) ??
            _coverUrl(source, const ['cover', 'coverUrl', 'cover_url']) ??
            '';
    }

    // 2026-12-27 用户实测：TikTok 收藏接口返回的条目有时不带可播直链
    // （`video` 里只有封面/时长），以前这里直接返回 null → 整段收藏被静默
    // 丢掉（列表一直停在旧条数）。没有直链也先落库：id 与元数据留下，播放
    // 时由 queue.dart 按条目 id 现解析（TikTok 本来就走这条路）。
    final playUrlOrEmpty = playUrl ?? '';

    final author = source['author'];
    return ShortVideo(
      id: id,
      platform: platform.id,
      desc: _string(source['desc']) ?? _string(item['desc']) ?? '',
      author: author is Map
          ? (_string(author['nickname']) ?? _string(author['uniqueId']) ?? '')
          : '',
      cover: cover,
      durationMs: durationMs,
      playUrl: playUrlOrEmpty,
      videoId: videoId,
      updatedAt: DateTime.now().millisecondsSinceEpoch.toDouble(),
    );
  }

  /// 抖音的 `video.play_addr.uri`，形如 `v0300fg10000cj2m3k3c77u7v6k0`。
  static String _uri(Map<String, dynamic> video) {
    for (final key in const [
      'play_addr',
      'play_addr_h264',
      'download_addr',
    ]) {
      final entry = video[key];
      if (entry is Map) {
        final value = _string(entry['uri']);
        if (value != null && value.isNotEmpty) return value;
      }
    }
    return '';
  }

  static String? _tiktokPlayUrl(Map<String, dynamic> video) {
    // 网页接口是字符串，App 接口是 { "UrlList": [...] }，两种都认。
    for (final key in const [
      'playAddr',
      'downloadAddr',
      'play_addr',
      'download_addr',
      'playAddrStruct',
      'playAddrH264',
      'play_addr_h264',
    ]) {
      final entry = video[key];
      final direct = _string(entry);
      if (direct != null && direct.isNotEmpty) return direct;
      final fromMap = _urlFromMap(entry);
      if (fromMap != null) return fromMap;
    }
    final bitrates = video['bitrateInfo'];
    if (bitrates is List) {
      for (final entry in bitrates) {
        if (entry is Map) {
          final play = entry['PlayAddr'];
          if (play is Map) {
            final urls = play['UrlList'];
            if (urls is List) {
              for (final url in urls) {
                if (url is String && url.isNotEmpty) return url;
              }
            }
          }
        }
      }
    }
    return _firstUrl(video, const ['play_addr', 'download_addr']);
  }

  /// `{ "UrlList": [...] }` / `{ "url_list": [...] }`
  static String? _urlFromMap(Object? entry) {
    if (entry is! Map) return null;
    for (final key in const ['UrlList', 'url_list', 'urlList']) {
      final urls = entry[key];
      if (urls is! List) continue;
      for (final url in urls) {
        if (url is String && url.isNotEmpty) return url;
      }
    }
    return null;
  }

  static String? _firstUrl(Map<String, dynamic> container, List<String> keys) {
    for (final key in keys) {
      final entry = container[key];
      if (entry is! Map) continue;
      final urls = entry['url_list'];
      if (urls is! List) continue;
      for (final url in urls) {
        if (url is String && url.isNotEmpty) return url;
      }
    }
    return null;
  }

  /// 只从缩略图字段取封面：`cover` 既可能是字符串，也可能是
  /// `{ "url_list": [...] }` / `{ "UrlList": [...] }`，老接口还有 `{ "url": … }`。
  /// 取到的地址统一过 [ShortVideo.thumbnailCover]，非 http(s) 一律丢弃。
  static String? _coverUrl(
    Map<String, dynamic> container,
    List<String> keys,
  ) {
    for (final key in keys) {
      final entry = container[key];
      final direct = _string(entry);
      if (direct != null) {
        final url = ShortVideo.thumbnailCover(direct);
        if (url.isNotEmpty) return url;
      }
      final fromMap = _urlFromMap(entry);
      if (fromMap != null) {
        final url = ShortVideo.thumbnailCover(fromMap);
        if (url.isNotEmpty) return url;
      }
      if (entry is Map) {
        final single = _string(entry['url']);
        if (single != null) {
          final url = ShortVideo.thumbnailCover(single);
          if (url.isNotEmpty) return url;
        }
      }
    }
    return null;
  }

  static String? _string(Object? value) {
    if (value is String) return value;
    if (value is num) return value.toString();
    return null;
  }

  static int? _int(Object? value) {
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }
}

/// 两个 App 共用的远端文件格式。
class ShortVideoSyncDocument {
  const ShortVideoSyncDocument({
    this.version = 1,
    this.updatedAt = 0,
    this.items = const [],
  });

  final int version;
  final double updatedAt;
  final List<ShortVideo> items;

  Map<String, dynamic> toJson() => {
    'version': version,
    'updatedAt': updatedAt,
    'items': items.map((e) => e.toJson()).toList(),
  };

  factory ShortVideoSyncDocument.fromJson(Map<String, dynamic> json) {
    final raw = json['items'];
    return ShortVideoSyncDocument(
      version: (json['version'] as num?)?.toInt() ?? 1,
      updatedAt: (json['updatedAt'] as num?)?.toDouble() ?? 0,
      items: raw is List
          ? raw
                .whereType<Map>()
                .map((e) => ShortVideo.fromJson(e.cast<String, dynamic>()))
                .toList()
          : const [],
    );
  }
}

/// 同一条目两侧合并：**字段级「信息更完整者优先」**，空值永不覆盖非空值。
///
/// 2026-12-27 用户实测：B 机重解析后（DOM 兜底写出的空壳条目 desc/cover/
/// playUrl 全空、durationMs=0，但 updatedAt=now 更新）在合并里按「更新的那条
/// 为准」胜出，把 A 机原本能播、有封面的条目冲成空壳；随后时长变 0 又让
/// 播放链路强制重解析，缓存条目也一起「看不了」。
///
/// 现在每个字段各取更完整的一侧：有 playUrl/cover/desc/author/durationMs
/// 的一侧胜出，updatedAt 取两者较大值（避免重复推），绝不降级。
///
/// 播放地址再单独加一层：地址是按设备会话签发的（见 [ShortVideo.playUrlDevice]），
/// 所以两侧都有地址时——
/// 1. [preferDevice] 给了本机 id：优先本机解析的那条（别机地址在本机必然 403）；
/// 2. 都不是本机（或未知）：选 `playExpiresAt` 更晚的那条（0 视为未知排最后）；
/// 3. 打平才按 `updatedAt` 新的那条。
/// 这样「B 机刚重解析出来的新地址」不会被 A 机更早、更旧的地址盖回去。
ShortVideo mergeShortVideoPair(
  ShortVideo a,
  ShortVideo b, {
  String preferDevice = '',
}) {
  final aNewer = a.updatedAt >= b.updatedAt;
  final newer = aNewer ? a : b;
  final older = aNewer ? b : a;
  String pick(String x, String y) => x.trim().isNotEmpty ? x : y;

  final aHasUrl = a.playUrl.trim().isNotEmpty;
  final bHasUrl = b.playUrl.trim().isNotEmpty;
  ShortVideo urlSide;
  if (aHasUrl && bHasUrl) {
    if (a.playUrl == b.playUrl) {
      urlSide = a.playExpiresAt >= b.playExpiresAt ? a : b;
    } else {
      final aOwn =
          preferDevice.isNotEmpty && a.playUrlDevice == preferDevice;
      final bOwn =
          preferDevice.isNotEmpty && b.playUrlDevice == preferDevice;
      if (aOwn != bOwn) {
        urlSide = aOwn ? a : b;
      } else {
        final aScore = a.playExpiresAt > 0 ? a.playExpiresAt : -1;
        final bScore = b.playExpiresAt > 0 ? b.playExpiresAt : -1;
        if (aScore != bScore) {
          urlSide = aScore > bScore ? a : b;
        } else {
          urlSide = aNewer ? a : b;
        }
      }
    }
  } else if (aHasUrl) {
    urlSide = a;
  } else if (bHasUrl) {
    urlSide = b;
  } else {
    urlSide = newer;
  }

  return newer.copyWith(
    desc: pick(newer.desc, older.desc),
    author: pick(newer.author, older.author),
    cover: ShortVideo.thumbnailCover(pick(newer.cover, older.cover)),
    durationMs: newer.durationMs > 0 ? newer.durationMs : older.durationMs,
    playUrl: urlSide.playUrl,
    playExpiresAt: urlSide.playExpiresAt,
    playUrlDevice: urlSide.playUrlDevice,
    videoId: pick(newer.videoId, older.videoId),
    updatedAt: newer.updatedAt >= older.updatedAt
        ? newer.updatedAt
        : older.updatedAt,
  );
}

/// 推送判定：`next` 相对远端现有的 `prev` 是否「值得推」。
///
/// 规则：只有补上了远端缺的内容（playUrl/cover/desc/author/videoId/时长）
/// 或内容不更差且更新时间更晚时才推；空壳条目永远不能覆盖远端可播条目。
/// 内容完全一致（仅 updatedAt 不同）不推，避免每轮同步重复写远端。
bool shortVideoImproves(ShortVideo next, ShortVideo prev) {
  final sameContent =
      next.playUrl == prev.playUrl &&
      next.cover == prev.cover &&
      next.desc == prev.desc &&
      next.author == prev.author &&
      next.videoId == prev.videoId &&
      next.durationMs == prev.durationMs;
  if (sameContent) return false;
  if (next.playUrl.trim().isNotEmpty && prev.playUrl.trim().isEmpty) return true;
  if (next.cover.trim().isNotEmpty && prev.cover.trim().isEmpty) return true;
  if (next.desc.trim().isNotEmpty && prev.desc.trim().isEmpty) return true;
  if (next.author.trim().isNotEmpty && prev.author.trim().isEmpty) return true;
  if (next.videoId.trim().isNotEmpty && prev.videoId.trim().isEmpty) return true;
  if (next.durationMs > 0 && prev.durationMs <= 0) return true;
  if (next.updatedAt > prev.updatedAt) {
    // 时间更晚也要保证内容没有比远端差，避免「空壳 + 新时间」把好条目推掉。
    if (prev.playUrl.trim().isNotEmpty && next.playUrl.trim().isEmpty) {
      return false;
    }
    if (prev.cover.trim().isNotEmpty && next.cover.trim().isEmpty) return false;
    if (prev.durationMs > 0 && next.durationMs <= 0) return false;
    if (prev.desc.trim().isNotEmpty && next.desc.trim().isEmpty) return false;
    return true;
  }
  return false;
}

/// 按 `platform:id` 取并集；同一条目字段级取更完整的一侧（见 [mergeShortVideoPair]）。
List<ShortVideo> mergeShortVideos(
  List<ShortVideo> local,
  List<ShortVideo> remote, {
  String preferDevice = '',
}) {
  final order = <String>[];
  final byKey = <String, ShortVideo>{};

  for (final video in [...local, ...remote]) {
    final key = video.key;
    final existing = byKey[key];
    if (existing == null) {
      byKey[key] = video;
      order.add(key);
      continue;
    }
    byKey[key] = mergeShortVideoPair(
      existing,
      video,
      preferDevice: preferDevice,
    );
  }

  return order.map((key) => byKey[key]!).toList();
}

/// TikTok 的 \weme/v1/play/\ 只认 App 的 UA，桌面 Safari 的 UA 会被直接拒掉，
/// 探出来全是 403——同步过来的 TikTok 一条都播不了就是这个原因。
///
/// 放在 models.dart 而不是 queue.dart：queue 和 web 都要用它，放 queue 会让
/// web 反向 import queue 形成循环。
const tiktokAppUserAgent =
    'com.zhiliaoapp.musically/2022803040 (Linux; U; Android 12; en; '
    'Pixel 6; Build/SQ3A.220705.004;tt-ok/3.12.13.4-tiktok) '
    'AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 '
    'Chrome/99.0.4844.88 Mobile Safari/537.36';
