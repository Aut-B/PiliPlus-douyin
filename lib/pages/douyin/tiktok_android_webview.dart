import 'dart:async';
import 'dart:io' show Platform;

import 'package:PiliPlus/pages/douyin/diag_probe.dart';
import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/tiktok_dart_resolver.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

/// 安卓侧 TikTok 取流：真 WebView（Kotlin 通道 `piliplus/tiktok_web`）。
///
/// 背景（2026-12-14 用户实测）：安卓没有 iOS 那套 `shortvideo_web` 原生通道，
/// `cookieHeader()` 抛 MissingPluginException → cookie 空 → TikTok 只回壳页 →
/// 永远没有 playAddr，所以「看不了也缓存不了」。
///
/// 这里走安卓自己的 WebView：系统 CookieManager 管登录态，页面加载完由 Kotlin
/// 端用 JS 取 `__UNIVERSAL_DATA_FOR_REHYDRATION__` / `SIGI_STATE`（都是**带 id
/// 的结构化 JSON**），回传原文，再用 [TikTokDartResolver.pickItemByJson] 按
/// 条目 id 挑对象取地址 —— 取到的地址天然带 id 校验。
abstract final class TikTokAndroidWebView {
  static const MethodChannel _channel = MethodChannel('piliplus/tiktok_web');

  static bool get supported => !kIsWeb && Platform.isAndroid;

  /// 解析一条 TikTok。失败返回 null（调用方按「未解析」处理）。
  static Future<ShortVideoResolved?> resolve(
    String videoId, {
    String userAgent = '',
  }) async {
    if (videoId.isEmpty) return null;
    final sw = Stopwatch()..start();
    try {
      final raw = await _channel.invokeMethod<String>('resolve', <String, Object>{
        'videoId': videoId,
        'userAgent': userAgent,
      }).timeout(const Duration(seconds: 24));
      final text = raw ?? '';
      final resolved = text.isEmpty
          ? null
          : TikTokDartResolver.pickItemByJson(text, videoId);
      DiagProbe.event('android-webview-resolve', <String, Object?>{
        'videoId': videoId,
        'pageBytes': text.length,
        'elapsedMs': sw.elapsedMilliseconds,
        'hit': resolved != null,
        'host': resolved == null ? '' : (Uri.tryParse(resolved.url)?.host ?? ''),
      });
      return resolved;
    } on MissingPluginException {
      return null;
    } on TimeoutException {
      DiagProbe.event('android-webview-timeout', <String, Object?>{
        'videoId': videoId,
        'elapsedMs': sw.elapsedMilliseconds,
      });
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 让用户在 WebView 里登录一次 TikTok；cookie 落在系统 CookieManager。
  static Future<bool> login({String userAgent = ''}) async {
    try {
      final ok = await _channel.invokeMethod<bool>('login', <String, Object>{
        'userAgent': userAgent,
      }).timeout(const Duration(seconds: 20));
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 读系统 CookieManager 里某个域的 cookie（安卓侧 cookieHeader 的兜底）。
  static Future<String> cookie(String domain) async {
    if (domain.isEmpty) return '';
    try {
      final raw = await _channel.invokeMethod<String>('cookie', <String, Object>{
        'domain': domain,
      }).timeout(const Duration(seconds: 8));
      return raw ?? '';
    } catch (_) {
      return '';
    }
  }
}