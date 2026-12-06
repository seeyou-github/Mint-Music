import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../core/storage/app_preferences.dart';
import '../../plugin/domain/source_id_mapping.dart';

/// 「这台设备用哪个插件」的绑定表。
///
/// 收藏的歌曲 / 歌单 / 专辑 / 作者 / 榜单、关注歌手都只保存**平台 id**
/// （`bilibili` / `wy` …）：插件 id 由「平台-作者-版本」推导（见
/// `PluginService._derivePluginId`），换设备、重装插件都会变，跟着同步数据
/// 走必然对不上，表现为「没有找到该音源」。
///
/// 具体用哪个插件是**本机**的事：
/// * [platforms]：平台 → 插件音源 id，用户在某处切换后记住的默认值；
/// * [playlists]：歌单 → 插件音源 id，只对那个歌单生效（收藏的专辑 / 作者 /
///   榜单想单独用另一个插件时用）。
///
/// 两份都只写本机 settings.json，不进备份包、不参与 WebDAV 同步。
class SourceBindings {
  const SourceBindings({
    this.platforms = const <String, String>{},
    this.playlists = const <String, String>{},
  });

  static const SourceBindings empty = SourceBindings();

  /// 平台 id → 插件音源 id（`平台id@插件id`）。
  final Map<String, String> platforms;

  /// 歌单 id → 插件音源 id。
  final Map<String, String> playlists;

  String? forPlatform(String? platform) {
    final key = platform?.trim() ?? '';
    if (key.isEmpty) return null;
    return platforms[key] ?? platforms[SourceIdMapping.baseIdOf(key)];
  }

  String? forPlaylist(String? playlistId) {
    final key = playlistId?.trim() ?? '';
    if (key.isEmpty) return null;
    return playlists[key];
  }

  /// 某个歌单 / 平台该优先用哪个插件（歌单级优先）。
  String? resolve({String? playlistId, String? platform}) {
    return forPlaylist(playlistId) ?? forPlatform(platform);
  }

  SourceBindings withPlatform(String platform, String sourceId) {
    final key = SourceIdMapping.baseIdOf(platform);
    if (key.isEmpty) return this;
    return SourceBindings(
      platforms: {...platforms, key: sourceId},
      playlists: playlists,
    );
  }

  SourceBindings withPlaylist(String playlistId, String sourceId) {
    final key = playlistId.trim();
    if (key.isEmpty) return this;
    return SourceBindings(
      platforms: platforms,
      playlists: {...playlists, key: sourceId},
    );
  }

  SourceBindings withoutPlaylist(String playlistId) {
    final key = playlistId.trim();
    if (!playlists.containsKey(key)) return this;
    return SourceBindings(
      platforms: platforms,
      playlists: {...playlists}..remove(key),
    );
  }

  Map<String, dynamic> toJson() => {
    'platforms': platforms,
    'playlists': playlists,
  };

  factory SourceBindings.fromJson(Map<String, dynamic> json) {
    return SourceBindings(
      platforms: _readMap(json['platforms']),
      playlists: _readMap(json['playlists']),
    );
  }

  static Map<String, String> _readMap(Object? raw) {
    if (raw is! Map) return const <String, String>{};
    final result = <String, String>{};
    raw.forEach((dynamic key, dynamic value) {
      final name = '$key'.trim();
      final source = '$value'.trim();
      if (name.isEmpty || source.isEmpty) return;
      result[name] = source;
    });
    return result;
  }
}

/// [SourceBindings] 的本地持久化。
class SourceBindingStore {
  const SourceBindingStore();

  static const String key = 'source_bindings_v1';

  /// 上一版只存了「关注歌手」的平台绑定，读取时并进 [SourceBindings.platforms]。
  static const String legacyFollowedArtistKey =
      'followed_artist_source_bindings_v1';

  Future<SourceBindings> load() async {
    try {
      final prefs = await AppPreferences.getInstance();
      final bindings = _decode(prefs.getString(key));
      if (bindings != null) return bindings;
      // 老数据迁移：只有平台 → 插件的裸映射。
      final legacy = prefs.getString(legacyFollowedArtistKey);
      if (legacy == null || legacy.trim().isEmpty) return SourceBindings.empty;
      final decoded = jsonDecode(legacy);
      if (decoded is! Map) return SourceBindings.empty;
      return SourceBindings(platforms: SourceBindings._readMap(decoded));
    } catch (e) {
      debugPrint('[SourceBindingStore] 读取音源绑定失败: $e');
      return SourceBindings.empty;
    }
  }

  Future<void> save(SourceBindings bindings) async {
    try {
      final prefs = await AppPreferences.getInstance();
      await prefs.setString(key, jsonEncode(bindings.toJson()));
    } catch (e) {
      debugPrint('[SourceBindingStore] 保存音源绑定失败: $e');
    }
  }

  SourceBindings? _decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    return SourceBindings.fromJson(decoded.map((k, v) => MapEntry('$k', v)));
  }
}
