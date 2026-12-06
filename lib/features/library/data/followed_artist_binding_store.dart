import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../core/storage/app_preferences.dart';

/// 「关注歌手」列表里，平台 → 本机插件音源 的绑定。
///
/// 关注记录本身只同步平台 id（`bilibili`），因为插件 id 由「平台-作者-版本」
/// 推导，同一平台在不同设备 / 不同安装版本上都不一样，跟着数据同步过去
/// 必然找不到音源。具体用哪个插件属于**本机**的事：
///
/// * 默认按本机已安装的插件音源自动解析（见 [FollowedArtistBindingStore] 的
///   调用方 `installedSourcesForPlatformProvider`）；
/// * 一个平台装了多个插件时，用户在列表右侧的下拉框里选的会被记在这里，
///   下次打开仍然用它。
///
/// 所以这份数据不进备份包、也不参与 WebDAV 同步，只写在本机 settings.json。
class FollowedArtistBindingStore {
  const FollowedArtistBindingStore();

  static const String key = 'followed_artist_source_bindings_v1';

  /// 读取「平台 id → 插件音源 id（`平台id@插件id`）」。
  Future<Map<String, String>> load() async {
    try {
      final prefs = await AppPreferences.getInstance();
      final raw = prefs.getString(key);
      if (raw == null || raw.trim().isEmpty) return <String, String>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, String>{};
      final result = <String, String>{};
      decoded.forEach((dynamic platform, dynamic sourceId) {
        final platformKey = '$platform'.trim();
        final source = '$sourceId'.trim();
        if (platformKey.isEmpty || source.isEmpty) return;
        result[platformKey] = source;
      });
      return result;
    } catch (e) {
      debugPrint('[FollowedArtistBindingStore] 读取音源绑定失败: $e');
      return <String, String>{};
    }
  }

  Future<void> save(Map<String, String> bindings) async {
    try {
      final prefs = await AppPreferences.getInstance();
      await prefs.setString(key, jsonEncode(bindings));
    } catch (e) {
      debugPrint('[FollowedArtistBindingStore] 保存音源绑定失败: $e');
    }
  }
}
