import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../../core/platform/app_paths.dart';
import 'difm_api.dart';

/// 频道 + 分类的目录快照。
class DifmCatalog {
  const DifmCatalog({required this.channels, required this.categories});

  final List<DifmChannel> channels;
  final List<DifmCategory> categories;
}

/// DI.FM 频道目录的落盘缓存。
///
/// `/channels` 约 323KB、`/channel_filters` 约 1.4MB，开一次频道弹框要
/// 1.7MB 流量和好几秒；而这两个列表一年也变不了几次，所以缓存 30 天。
///
/// 过期、文件损坏、内容为空都当作「没有缓存」重新拉取；用户也可以在弹框
/// 右上角手动刷新（[fetch] 强制走网络并覆盖缓存）。
class DifmCatalogCache {
  const DifmCatalogCache._();

  static const String fileName = 'difm_catalog.json';

  /// 缓存有效期。频道增删属于低频变动，30 天足够。
  static const Duration ttl = Duration(days: 30);

  static const int _version = 1;

  /// 缓存固定写在 `AppData\config\setting\difm_catalog.json`。
  ///
  /// 启动时的旧结构迁移会把直接丢在 `config\` 下的文件搬进 `setting\`，
  /// 所以生成时也统一放这里，避免用户换位置后两边都读不到。
  static Future<File> _file() async {
    final setting = await AppPaths.settingsDirectory();
    return File(p.join(setting.path, fileName));
  }

  /// 候选位置：新位置优先，旧位置（`config\` 根下）兜底读取。
  static Future<List<File>> _candidates() async {
    final files = <File>[await _file()];
    final root = await AppPaths.rootDirectory();
    files.add(File(p.join(root.path, AppPaths.configFolderName, fileName)));
    return files;
  }

  /// 读缓存。不存在 / 解析失败 / 已过期 / 内容为空都返回 null。
  static Future<DifmCatalog?> read() async {
    try {
      File? file;
      for (final candidate in await _candidates()) {
        if (await candidate.exists()) {
          file = candidate;
          break;
        }
      }
      if (file == null) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      if (decoded['version'] != _version) return null;

      final savedAt = decoded['savedAt'];
      if (savedAt is! num) return null;
      final age = DateTime.now().difference(
        DateTime.fromMillisecondsSinceEpoch(savedAt.toInt()),
      );
      if (age > ttl) {
        debugPrint('[DifmCatalog] 缓存已过期（${age.inDays} 天），重新拉取');
        return null;
      }

      final rawChannels = decoded['channels'];
      final rawCategories = decoded['categories'];
      if (rawChannels is! List || rawCategories is! List) return null;

      final channels = rawChannels
          .whereType<Map>()
          .map((e) => DifmChannel.fromJson(Map<String, dynamic>.from(e)))
          .where((e) => e.key.isNotEmpty)
          .toList(growable: false);
      if (channels.isEmpty) return null;
      final categories = rawCategories
          .whereType<Map>()
          .map((e) => DifmCategory.fromJson(Map<String, dynamic>.from(e)))
          .where((e) => e.key.isNotEmpty)
          .toList(growable: false);

      // 成员关系始终按频道重算：即使缓存里的数据是旧版写法也能用。
      return _withMemberships(channels, categories);
    } catch (error) {
      debugPrint('[DifmCatalog] 读取缓存失败: $error');
      return null;
    }
  }

  /// 强制走网络拉一份，并写入缓存。网络失败会抛出，缓存保持原样。
  static Future<DifmCatalog> fetch(DifmApi api) async {
    final channels = await api.channels();
    final categories = await api.channelCategories();
    final catalog = _withMemberships(channels, categories);
    await write(catalog);
    return catalog;
  }

  static Future<void> write(DifmCatalog catalog) async {
    try {
      final file = await _file();
      if (!await file.parent.exists()) {
        await file.parent.create(recursive: true);
      }
      await file.writeAsString(
        jsonEncode({
          'version': _version,
          'savedAt': DateTime.now().millisecondsSinceEpoch,
          'channels': catalog.channels
              .map((e) => e.toJson())
              .toList(growable: false),
          'categories': catalog.categories
              .map((e) => e.toJson())
              .toList(growable: false),
        }),
      );
      // 旧位置（`config\` 根下）如果还留着同名缓存，删掉避免两份过期数据混淆。
      final legacy = (await _candidates()).skip(1).first;
      if (await legacy.exists()) {
        try {
          await legacy.delete();
        } catch (_) {
          // 删不掉就留着，读取时新位置优先，不影响结果。
        }
      }
    } catch (error) {
      debugPrint('[DifmCatalog] 写入缓存失败: $error');
    }
  }

  /// 用频道自带的 `channel_filter_ids` 反推每个分类的成员。
  ///
  /// `channel_filters` 会为每个分类内嵌完整频道数组，解析它既慢又没必要；
  /// 频道列表里本来就有 `channel_filter_ids`，反推结果与内嵌数组完全一致。
  static DifmCatalog _withMemberships(
    List<DifmChannel> channels,
    List<DifmCategory> categories,
  ) {
    final members = <int, Set<int>>{};
    for (final channel in channels) {
      for (final id in channel.categoryIds) {
        (members[id] ??= <int>{}).add(channel.id);
      }
    }
    final resolved = categories
        .map(
          (cat) => cat.copyWith(channelIds: members[cat.id] ?? const <int>{}),
        )
        .toList(growable: false);
    return DifmCatalog(channels: channels, categories: resolved);
  }
}
