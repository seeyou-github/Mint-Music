import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../features/library/data/followed_artist_store.dart';
import '../../features/library/domain/models/followed_artist.dart';
import 'data_snapshot.dart';
import 'webdav_service.dart';

/// 「关注歌手」跨平台同步。
///
/// 远端布局与播放进度一致：`followed_artists.meta.json` +
/// `followed_artists.<sha256>.json.gz`。快照里只有歌手身份 + 两个数量 +
/// 取消关注的墓碑，不含任何歌曲 / 专辑明细。
///
/// 合并规则：同 id 取 `updatedAt` 较新的一条；取消关注也是一条记录
/// （`active: false`），所以不会有「这边取关、那边同步又把关注加回来」。
class FollowedArtistSyncService {
  const FollowedArtistSyncService._();

  static const String baseName = 'followed_artists';
  static const int _maxSyncAttempts = 4;

  static Future<void> _chain = Future<void>.value();

  static Future<bool> pullAndMerge(WebDavService webdav) {
    final result = _chain.then((_) => _syncAllAttempts(webdav));
    _chain = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static Future<bool> _syncAllAttempts(WebDavService webdav) async {
    final writer = await syncDeviceId();
    for (var attempt = 0; attempt < _maxSyncAttempts; attempt++) {
      try {
        return await _syncOnce(webdav, writer);
      } on WebDavException catch (e) {
        if (e.statusCode == 412 && attempt + 1 < _maxSyncAttempts) {
          _throwIfCancelled(webdav);
          debugPrint('[FollowedArtists] 云端版本被其它设备抢先更新，重新合并');
          continue;
        }
        rethrow;
      }
    }
    return false;
  }

  static Future<bool> _syncOnce(WebDavService webdav, String writer) async {
    final store = const FollowedArtistStore();
    final localItems = await store.exportSnapshot();
    final localDigest = await DataSnapshotCodec.digestOfAsync(
      _buildSnapshot(localItems),
    );

    DataSnapshotMeta? meta;
    var metaCorrupt = false;
    try {
      meta = await webdav.readDataMeta(baseName);
    } on DataSnapshotSchemaException {
      rethrow;
    } on FormatException catch (e) {
      metaCorrupt = true;
      debugPrint('[FollowedArtists] 远端版本描述不可用: $e');
    }
    _throwIfCancelled(webdav);
    if (meta == null && metaCorrupt) {
      throw const WebDavException(
        '远端关注歌手版本描述损坏，请删除远端 followed_artists.meta.json 后重试',
      );
    }

    if (meta != null && meta.digest == localDigest) return false;

    var mergedItems = localItems;
    var changed = false;
    if (meta != null) {
      final remote = await webdav.readDataSnapshot(baseName, meta);
      _throwIfCancelled(webdav);
      final parsed = _parseItems(remote['items']);
      final result = await store.mergeRemote(parsed);
      mergedItems = result.$1;
      changed = result.$2;
    }
    _throwIfCancelled(webdav);

    final snapshot = _buildSnapshot(mergedItems);
    final digest = await DataSnapshotCodec.digestOfAsync(snapshot);
    if (meta != null && meta.digest == digest) return changed;

    final (compressed, encodedDigest) = await DataSnapshotCodec.encodeAndDigest(
      snapshot,
    );
    _throwIfCancelled(webdav);
    final next = meta == null
        ? DataSnapshotMeta.initial(
            digest: encodedDigest,
            size: compressed.length,
            writer: writer,
          )
        : meta.next(
            digest: encodedDigest,
            size: compressed.length,
            writer: writer,
          );
    await webdav.writeDataSnapshot(baseName, encodedDigest, compressed);
    _throwIfCancelled(webdav);
    await webdav.writeDataMeta(baseName, next, expected: meta);
    unawaited(webdav.gcDataSnapshots(baseName, encodedDigest));
    return changed;
  }

  static Map<String, dynamic> _buildSnapshot(List<FollowedArtist> items) => {
    'schema': dataSnapshotSchema,
    'items': items.map((a) => a.toJson()).toList(),
  };

  static List<FollowedArtist> _parseItems(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map)
          FollowedArtist.fromJson(item.map((k, v) => MapEntry('$k', v))),
    ];
  }

  static void _throwIfCancelled(WebDavService webdav) {
    if (webdav.isCancelled) {
      throw const WebDavException('同步已停止');
    }
  }
}
