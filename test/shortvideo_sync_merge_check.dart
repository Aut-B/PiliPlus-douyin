// language: Dart, file: test/shortvideo_sync_merge_check.dart
//
// 纯 Dart 自检（不依赖 Flutter，绕开本机 SDK 中文路径导致 flutter test 的
// shader 编译崩溃）：模拟两台设备同步，锁住「好条目不被空壳盖掉」的不变量。
// 运行：dart run test/shortvideo_sync_merge_check.dart
import '../lib/pages/douyin/models.dart';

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

var _failed = 0;
void check(String name, bool ok, [Object? detail]) {
  if (ok) {
    print('PASS $name');
  } else {
    _failed++;
    print('FAIL $name ${detail ?? ''}');
  }
}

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
  // B 机重解析出来的空壳（DOM 兜底：无封面/无直链/时长 0，updatedAt 更新）
  final bShell = _v(id: '7001', author: 'alice', videoId: '7001', updatedAt: 500);

  for (final pair in [
    ('A∪B', mergeShortVideos([aGood], [bShell])),
    ('B∪A', mergeShortVideos([bShell], [aGood])),
  ]) {
    final m = pair.$2.single;
    check('${pair.$1} keeps playUrl', m.playUrl == aGood.playUrl, m.playUrl);
    check('${pair.$1} keeps cover', m.cover == aGood.cover, m.cover);
    check('${pair.$1} keeps desc', m.desc == '好标题', m.desc);
    check('${pair.$1} keeps duration', m.durationMs == 15000, m.durationMs);
    check('${pair.$1} keeps videoId', m.videoId == '7001', m.videoId);
    check('${pair.$1} keeps newer timestamp', m.updatedAt == 500, m.updatedAt);
  }

  check('push: shell never overwrites remote good', !shortVideoImproves(bShell, aGood));
  check('push: good heals remote shell', shortVideoImproves(aGood, bShell));

  // 两机同步一轮：remote 是 A 的好条目，B 本地有 shell（时间更新）
  final remote = <String, ShortVideo>{aGood.key: aGood};
  final mergedOnB = mergeShortVideos([bShell], remote.values.toList());
  check('B merge keeps A playUrl', mergedOnB.single.playUrl == aGood.playUrl);
  check('B merge keeps A cover', mergedOnB.single.cover == aGood.cover);
  check(
    'B push decision: no downgrade',
    !shortVideoImproves(mergedOnB.single, remote[aGood.key]!),
  );

  // B 新解析的另一条（remote 没有）→ 只新增这一条
  final bNew = _v(id: '7003', author: 'carol', videoId: '7003', updatedAt: 600);
  final mergedWithNew = mergeShortVideos([bShell, bNew], remote.values.toList());
  final adds = <String>[
    for (final v in mergedWithNew)
      if (!remote.containsKey(v.key) || shortVideoImproves(v, remote[v.key]!))
        v.key,
  ];
  check('new entry from B is pushed', adds.contains(bNew.key), adds);
  check('A entry not re-pushed as downgrade', !adds.contains(aGood.key), adds);
  final newOnA = mergedWithNew.firstWhere((e) => e.id == '7003');
  check('new entry shell kept for on-demand resolve', newOnA.playUrl.isEmpty);

  // 抖音同样
  final aDy = _v(
    id: '9001',
    platform: 'douyin',
    desc: 'dy',
    cover: 'https://p3.douyinpic.com/c.jpg',
    durationMs: 30000,
    playUrl: 'https://aweme.snssdk.com/9001.mp4',
    videoId: 'v0200fg',
    updatedAt: 10,
  );
  final bDy = _v(id: '9001', platform: 'douyin', updatedAt: 99);
  final mDy = mergeShortVideos([aDy], [bDy]).single;
  check('douyin merge keeps playUrl', mDy.playUrl == aDy.playUrl);
  check('douyin merge keeps cover', mDy.cover == aDy.cover);
  check('douyin merge keeps duration', mDy.durationMs == 30000);
  check('douyin merge keeps videoId', mDy.videoId == 'v0200fg');
  check('douyin shell not an improvement', !shortVideoImproves(bDy, aDy));

  if (_failed > 0) {
    print('RESULT: FAIL ($_failed checks failed)');
    throw StateError('sync merge checks failed');
  }
  print('RESULT: PASS');
}

