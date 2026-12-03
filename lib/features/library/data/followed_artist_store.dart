import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../core/storage/app_preferences.dart';
import '../domain/models/followed_artist.dart';

/// 「关注歌手」的本地存储。
///
/// 数据量很小（只有歌手身份 + 两个数量），跟着设置一起存在 `settings.json`
/// 的一个字段里即可；备份包里的 `config/setting/` 会带上它，WebDAV 同步则
/// 由 `FollowedArtistSyncService` 单独走一份内容寻址快照。
class FollowedArtistStore {
  const FollowedArtistStore();

  static const String key = 'followed_artists_v1';

  /// 取消关注的墓碑保留时长：超过它就不再参与同步（与歌单墓碑一致）。
  static const Duration tombstoneTtl = Duration(days: 90);

  /// 读取全部关注记录（含取消关注的墓碑）。
  ///
  /// 必须返回可修改列表：`follow` / `unfollow` 会直接在这个列表上增改，
  /// 返回 `const []` 会让首次关注抛 `Cannot add to an unmodifiable list`。
  Future<List<FollowedArtist>> load() async {
    try {
      final prefs = await AppPreferences.getInstance();
      final raw = prefs.getString(key);
      if (raw == null || raw.trim().isEmpty) return <FollowedArtist>[];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <FollowedArtist>[];
      return [
        for (final item in decoded)
          if (item is Map)
            FollowedArtist.fromJson(item.map((k, v) => MapEntry('$k', v))),
      ];
    } catch (e) {
      debugPrint('[FollowedArtistStore] 读取关注歌手失败: $e');
      return <FollowedArtist>[];
    }
  }

  Future<List<FollowedArtist>> loadActive() async {
    return [
      for (final artist in await load())
        if (artist.active && artist.id.isNotEmpty) artist,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  Future<void> saveAll(List<FollowedArtist> artists) async {
    try {
      final prefs = await AppPreferences.getInstance();
      await prefs.setString(
        key,
        jsonEncode(artists.map((a) => a.toJson()).toList()),
      );
    } catch (e) {
      debugPrint('[FollowedArtistStore] 保存关注歌手失败: $e');
    }
  }

  /// 同步 / 备份导出的快照：丢掉过期的取消关注墓碑。
  Future<List<FollowedArtist>> exportSnapshot() async {
    final cutoff = DateTime.now().subtract(tombstoneTtl).millisecondsSinceEpoch;
    final items = await load();
    final kept = [
      for (final artist in items)
        if (artist.id.isNotEmpty &&
            (artist.active || artist.updatedAt >= cutoff))
          artist,
    ];
    kept.sort((a, b) => a.id.compareTo(b.id));
    return kept;
  }

  /// 备份还原：用备份快照整体覆盖本地数据。
  Future<void> importSnapshot(List<FollowedArtist> artists) async {
    final byId = <String, FollowedArtist>{};
    for (final artist in artists) {
      if (artist.id.isNotEmpty) byId[artist.id] = artist;
    }
    await saveAll(byId.values.toList());
  }

  /// 合并远端快照：同 id 取 [updatedAt] 较新的一条（含取消关注的墓碑）。
  ///
  /// 返回 `(合并结果, 本地是否发生变化)`；时间相同时按 JSON 稳定比较，保证
  /// 两台设备算出同一个赢家，不会来回互相覆盖。
  Future<(List<FollowedArtist>, bool)> mergeRemote(
    List<FollowedArtist> remote,
  ) async {
    final local = await load();
    final merged = <String, FollowedArtist>{
      for (final artist in local)
        if (artist.id.isNotEmpty) artist.id: artist,
    };
    var changed = false;
    for (final artist in remote) {
      if (artist.id.isEmpty) continue;
      final current = merged[artist.id];
      if (current == null) {
        merged[artist.id] = artist;
        changed = true;
        continue;
      }
      final winner = _newer(current, artist);
      if (!identical(winner, current)) {
        merged[artist.id] = winner;
        changed = true;
      }
    }
    final result = merged.values.toList()..sort((a, b) => a.id.compareTo(b.id));
    if (changed) await saveAll(result);
    return (result, changed);
  }

  FollowedArtist _newer(FollowedArtist a, FollowedArtist b) {
    if (a.updatedAt != b.updatedAt) {
      return a.updatedAt > b.updatedAt ? a : b;
    }
    // 时间相同：用内容做稳定决胜（顺序无关），避免两端各留一份。
    final keyA = jsonEncode(a.toJson());
    final keyB = jsonEncode(b.toJson());
    return keyA.compareTo(keyB) >= 0 ? a : b;
  }
}
