import 'dart:math';

import 'package:PiliPlus/utils/storage.dart';

/// 本机安装 id：只用来标记「这条播放直链是哪台设备解析出来的」。
///
/// 为什么要它：TikTok 的签名直链和页面下发的 `tt_chain_token` 会话 cookie
/// 是绑死的（2026-12-30 实测：同一条地址换另一个会话的 token 就 403）。
/// 所以 A 机解析的地址同步到 B 机之后，B 机不能直接拿来播 / 缓存，
/// 必须用 B 机自己的会话重新解析一条。
abstract final class ShortVideoDevice {
  static const _key = 'shortVideoDeviceId';
  static String? _cached;

  /// 取不到（存储还没初始化）时返回空串：调用方会把「空」当作未知，
  /// 不拦旧行为，等下一次能取到时再补上。
  static String get id {
    final cached = _cached;
    if (cached != null && cached.isNotEmpty) return cached;
    var value = '';
    try {
      final raw = GStorage.localCache.get(_key, defaultValue: '');
      if (raw is String) value = raw.trim();
      if (value.isEmpty) {
        final now = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
        final rnd = Random().nextInt(0x7fffffff).toRadixString(36);
        value = '$now-$rnd';
        GStorage.localCache.put(_key, value);
      }
    } catch (_) {
      return '';
    }
    _cached = value;
    return value;
  }
}
