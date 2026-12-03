import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../core/storage/app_preferences.dart';
import '../../../shared/services/config_image_store.dart';
import 'radio_cover_cache.dart';

/// 用户选中的 DI.FM 内置频道。
///
/// 频道 key 决定直播流，封面一旦从网络取到或由用户手动上传，就落到配置目录
/// 并长期保存；下次启动直接用本地文件，不再依赖接口。
class DifmSelection {
  const DifmSelection({
    required this.channelKey,
    required this.channelName,
    this.coverUrl = '',
    this.coverPath,
  });

  final String channelKey;
  final String channelName;

  /// 接口给出的封面地址（只作为重新获取时的来源）。
  final String coverUrl;

  /// 已缓存到本地的封面绝对路径。
  final String? coverPath;

  bool get hasCover => (coverPath?.trim().isNotEmpty ?? false);

  /// 展示用封面：本地缓存优先，其次接口地址。
  String get displayCover {
    final local = coverPath?.trim() ?? '';
    if (local.isNotEmpty) return local;
    return coverUrl.trim();
  }

  DifmSelection copyWith({
    String? channelKey,
    String? channelName,
    String? coverUrl,
    String? coverPath,
    bool clearCoverPath = false,
  }) {
    return DifmSelection(
      channelKey: channelKey ?? this.channelKey,
      channelName: channelName ?? this.channelName,
      coverUrl: coverUrl ?? this.coverUrl,
      coverPath: clearCoverPath ? null : (coverPath ?? this.coverPath),
    );
  }

  Map<String, dynamic> toJson() => {
    'channelKey': channelKey,
    'channelName': channelName,
    'coverUrl': coverUrl,
    'coverPath': coverPath,
  };

  factory DifmSelection.fromJson(Map<String, dynamic> json) {
    return DifmSelection(
      channelKey: json['channelKey']?.toString() ?? '',
      channelName: json['channelName']?.toString() ?? '',
      coverUrl: json['coverUrl']?.toString() ?? '',
      coverPath: json['coverPath']?.toString(),
    );
  }
}

/// DI.FM 选中频道的本地存储。
class DifmSelectionStore {
  static const String _key = 'difm_selection_v1';

  /// 与电台封面共用目录，备份还原时按同一个目录处理。
  static const ConfigImageStore _covers = ConfigImageStore(
    RadioCoverCache.directoryName,
  );

  Future<DifmSelection?> load() async {
    try {
      final prefs = await AppPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null || raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final selection = DifmSelection.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      if (selection.channelKey.isEmpty) return null;

      // 设置里存的是文件名，换设备 / 搬目录后重新解析成绝对路径。
      final resolvedPath = await _covers.resolveCoverPath(selection.coverPath);
      final resolvedUrl = await _covers.resolveCoverUrl(selection.coverUrl);
      if (resolvedPath == selection.coverPath &&
          resolvedUrl == selection.coverUrl) {
        return selection;
      }
      final fixed = selection.copyWith(
        coverPath: resolvedPath,
        clearCoverPath: resolvedPath == null,
        coverUrl: resolvedUrl ?? '',
      );
      await save(fixed);
      return fixed;
    } catch (e) {
      debugPrint('[DifmSelectionStore] 读取失败: $e');
      return null;
    }
  }

  Future<void> save(DifmSelection selection) async {
    try {
      final prefs = await AppPreferences.getInstance();
      final json = selection.toJson();
      json['coverPath'] = _covers.storedValue(selection.coverPath);
      json['coverUrl'] = _covers.storedValue(selection.coverUrl);
      await prefs.setString(_key, jsonEncode(json));
    } catch (e) {
      debugPrint('[DifmSelectionStore] 保存失败: $e');
    }
  }
}
