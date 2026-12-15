import 'package:PiliPlus/pages/douyin/tiktok_dart_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

/// 2026-12-14：「按条目 id 结构化挑对象」是 TikTok 取流的主路径，
/// 这个测试锁住它的四个关键形状（camel / snake / bitrate / 找不到 id）。
/// 文本窗口那套已经不用了——对象里 author/music 也带 "id"，窗口会被截断。
void main() {
  test('camel playAddr in itemList picks the object whose id matches', () {
    const body =
        '{"itemList":['
        '{"id":"111","desc":"other","video":{"playAddr":"https://cdn/a.mp4","duration":5000}},'
        '{"id":"222","desc":"target","author":{"nickname":"Azita"},'
        '"video":{"playAddr":"https://cdn/b.mp4","duration":44000}}'
        ']}';
    final r = TikTokDartResolver.pickItemByJson(body, '222');
    expect(r, isNotNull);
    expect(r!.url, 'https://cdn/b.mp4');
    expect(r.durationMs, 44000);
    expect(r.author, 'Azita');
    expect(r.title, 'target');
    expect(r.verified, isTrue);
  });

  test('snake play_addr.url_list is accepted', () {
    const body = '{"data":{"aweme_detail":{"aweme_id":"333",'
        '"video":{"play_addr":{"url_list":["https://cdn/c.mp4"]},"duration":39000}}}';
    final r = TikTokDartResolver.pickItemByJson(body, '333');
    expect(r?.url, 'https://cdn/c.mp4');
    expect(r?.durationMs, 39000);
  });

  test('bitrateInfo PlayAddr UrlList is the last resort', () {
    const body = '{"itemStruct":{"itemId":"444","video":{'
        '"bitrateInfo":[{"PlayAddr":{"UrlList":["https://cdn/d.mp4"]}}],"duration":8000}}}';
    final r = TikTokDartResolver.pickItemByJson(body, '444');
    expect(r?.url, 'https://cdn/d.mp4');
  });

  test('id not present returns null (never falls back to first playAddr)', () {
    const body = '{"itemList":[{"id":"111","video":{"playAddr":"https://cdn/a.mp4"}}]}';
    expect(TikTokDartResolver.pickItemByJson(body, '999'), isNull);
  });

  test('non-json body returns null instead of guessing', () {
    expect(TikTokDartResolver.pickItemByJson('<html>no json</html>', '222'), isNull);
  });
}