import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 2026-12-27 用户实测：B 机重新解析后，15PM 主机上原本能播、有封面的条目
/// 被 B 机的空壳条目（DOM 兜底：无封面/无直链/时长 0，但 updatedAt=now 更新）
/// 盖掉；随后时长变 0 又让播放链路强制重解析，缓存条目也一起看不了。
///
/// 这里锁住两条不变量：
/// 1. 合并（本地 ∪ 远端）字段级取更完整的一侧 —— 空值永不覆盖非空值；
/// 2. 推送判定 —— 空壳永远不算「改进」，不能覆盖远端可播条目；好条目能反向修复空壳。
ShortVideo _v({
  required String id,
  String platform = 'tiktok',
  String desc = '',
  String author = '',
  String cover = '',
  int durationMs = 0,
  String playUrl = '',
  String videoId = '',
  double updatedAt = 0,
  int playExpiresAt = 0,
}) => ShortVideo(
  id: id,
  platform: platform,
  desc: desc,
  author: author,
  cover: cover,
  durationMs: durationMs,
  playUrl: playUrl,
  videoId: videoId,
  updatedAt: updatedAt,
  playExpiresAt: playExpiresAt,
);

void main() {
  // A 机（主机）：有可播带封面的好条目
  final aGood = _v(
    id: '7001',
    desc: '好标题',
    author: 'alice',
    cover: 'https://p16.tiktokcdn.com/cover1.jpg',
    durationMs: 15000,
    playUrl: 'https://cdn.example/7001.mp4',
    videoId: '7001',
    updatedAt: 100,
    playExpiresAt: 9999999999999,
  );

  // B 机重解析出来的空壳条目：无封面 / 无直链 / 时长 0，updatedAt 更新
  final bShell = _v(id: '7001', author: 'alice', videoId: '7001', updatedAt: 500);

  test('shell from device B never degrades device A entry (both orders)', () {
    final mergedAB = mergeShortVideos([aGood], [bShell]).single;
    final mergedBA = mergeShortVideos([bShell], [aGood]).single;
    for (final m in [mergedAB, mergedBA]) {
      expect(m.playUrl, aGood.playUrl);
      expect(m.playExpiresAt, aGood.playExpiresAt);
      expect(m.cover, aGood.cover);
      expect(m.desc, '好标题');
      expect(m.durationMs, 15000);
      expect(m.videoId, '7001');
      // 保留较新时间，避免每轮都判「有变化」重复推。
      expect(m.updatedAt, 500);
    }
  });

  test('push decision: shell never overwrites remote good entry', () {
    expect(shortVideoImproves(bShell, aGood), isFalse);
  });

  test('push decision: good entry heals remote shell', () {
    expect(shortVideoImproves(aGood, bShell), isTrue);
  });

  test('new entries from B are added to the union (shell kept for on-demand resolve)', () {
    final bNew = _v(id: '7002', author: 'bob', videoId: '7002', updatedAt: 500);
    final merged = mergeShortVideos([aGood], [bShell, bNew]);
    expect(merged.map((e) => e.id).toSet(), {'7001', '7002'});
    final n = merged.firstWhere((e) => e.id == '7002');
    expect(n.playUrl, isEmpty);
  });

  test('two-device sync round trip keeps A playable entry and B adds only new', () {
    // remote 里是 A 的好条目
    final remote = <String, ShortVideo>{aGood.key: aGood};
    // B 本地有 shell（时间更新）
    final mergedOnB = mergeShortVideos([bShell], remote.values.toList());
    expect(mergedOnB.single.playUrl, aGood.playUrl);
    expect(mergedOnB.single.cover, aGood.cover);
    expect(mergedOnB.single.durationMs, 15000);
    // B 相对 remote 没有改进 → 不推（不会把 A 的条目盖掉）
    expect(shortVideoImproves(mergedOnB.single, remote[aGood.key]!), isFalse);

    // A 若收到 B 的 shell 增量，合并后仍完好
    final onA = mergeShortVideos([aGood], [bShell]).single;
    expect(onA.playUrl, aGood.playUrl);
    expect(onA.durationMs, 15000);
    expect(onA.cover, aGood.cover);

    // B 新解析出的另一条（remote 没有）→ 会被推送并新增到 A
    final bNew = _v(id: '7003', author: 'carol', videoId: '7003', updatedAt: 600);
    final mergedWithNew = mergeShortVideos([bShell, bNew], remote.values.toList());
    final adds = <String>[
      for (final v in mergedWithNew)
        if (!remote.containsKey(v.key) || shortVideoImproves(v, remote[v.key]!))
          v.key,
    ];
    expect(adds, contains(bNew.key));
    expect(adds, isNot(contains(aGood.key)));
  });

  test('douyin entry merge keeps playUrl/cover too', () {
    final a = _v(
      id: '9001',
      platform: 'douyin',
      desc: 'dy',
      cover: 'https://p3.douyinpic.com/c.jpg',
      durationMs: 30000,
      playUrl: 'https://aweme.snssdk.com/9001.mp4',
      videoId: 'v0200fg',
      updatedAt: 10,
    );
    final b = _v(id: '9001', platform: 'douyin', updatedAt: 99);
    final m = mergeShortVideos([a], [b]).single;
    expect(m.playUrl, a.playUrl);
    expect(m.cover, a.cover);
    expect(m.durationMs, 30000);
    expect(m.videoId, 'v0200fg');
    expect(shortVideoImproves(b, a), isFalse);
  });
}
