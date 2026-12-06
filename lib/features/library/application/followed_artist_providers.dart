import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../plugin/application/plugin_providers.dart';
import '../../plugin/domain/plugin_types.dart';
import '../../plugin/domain/source_id_mapping.dart';
import '../data/followed_artist_binding_store.dart';
import '../data/followed_artist_store.dart';
import '../domain/models/followed_artist.dart';

final followedArtistStoreProvider = Provider<FollowedArtistStore>((ref) {
  return FollowedArtistStore();
});

final followedArtistBindingStoreProvider = Provider<FollowedArtistBindingStore>(
  (ref) {
    return const FollowedArtistBindingStore();
  },
);

/// 已关注的歌手（按最近关注时间倒序）。
final followedArtistsProvider =
    AsyncNotifierProvider<FollowedArtistsNotifier, List<FollowedArtist>>(
      FollowedArtistsNotifier.new,
    );

class FollowedArtistsNotifier extends AsyncNotifier<List<FollowedArtist>> {
  @override
  Future<List<FollowedArtist>> build() async {
    return ref.read(followedArtistStoreProvider).loadActive();
  }

  Future<void> reload() async {
    state = AsyncData(await ref.read(followedArtistStoreProvider).loadActive());
  }

  /// 找这个歌手已关注的那条记录（平台按等价比较），没关注返回 null。
  FollowedArtist? followedEntry(String platform, String artistId) {
    for (final artist in state.valueOrNull ?? const <FollowedArtist>[]) {
      if (artist.matches(platform, artistId)) return artist;
    }
    return null;
  }

  bool isFollowed(String platform, String artistId) =>
      followedEntry(platform, artistId) != null;

  /// 关注（或更新数量）：再次关注已取消的歌手时会重新激活。
  Future<void> follow(FollowedArtist artist) async {
    final store = ref.read(followedArtistStoreProvider);
    final now = DateTime.now().millisecondsSinceEpoch;
    final all = await store.load();
    final index = all.indexWhere(
      (item) => item.matches(artist.platform, artist.artistId),
    );
    final stored = artist.copyWith(updatedAt: now, active: true);
    if (index >= 0) {
      all[index] = stored;
    } else {
      all.add(stored);
    }
    await store.saveAll(all);
    state = AsyncData(await store.loadActive());
    // 保存 settings.json 会触发 DataSyncCoordinator 的延迟同步，这里不额外打网络。
  }

  /// 取消关注：留一条墓碑，跨设备同步时不会被旧快照"复活"。
  Future<void> unfollow(String id) async {
    final store = ref.read(followedArtistStoreProvider);
    final now = DateTime.now().millisecondsSinceEpoch;
    final all = await store.load();
    final index = all.indexWhere((item) => item.id == id);
    if (index < 0) return;
    all[index] = all[index].copyWith(updatedAt: now, active: false);
    await store.saveAll(all);
    state = AsyncData(await store.loadActive());
  }
}

/// 本机某个平台已安装（且启用）的插件音源，供列表右侧的下拉框切换。
///
/// 同步过来的关注记录只带平台 id，插件由本机解析：装了哪个版本、有没有
/// 被用户在插件管理页关掉，都以这里为准。
final installedSourcesForPlatformProvider =
    Provider.family<List<SourceInfo>, String>((ref, platform) {
      final baseId = FollowedArtist.platformOf(platform);
      if (baseId.isEmpty) return const <SourceInfo>[];
      final sources = ref.watch(pluginSupportedSourcesProvider);
      final manager = ref.watch(musicSourceManagerProvider);
      final all = [
        for (final source in sources)
          if (SourceIdMapping.samePlatform(
            SourceInfo.baseIdOf(source.id),
            baseId,
          ))
            source,
      ];
      // 落雪（LX）格式插件只解析播放地址，没有作者详情接口：能选别的就不列它，
      // 但整个平台只装了 LX 插件时仍然列出来（至少能点进错误页看到原因）。
      final usable = [
        for (final source in all)
          if (!manager.isLxFormatSource(source.id)) source,
      ];
      return usable.isEmpty ? all : usable;
    });

/// 平台 id → 用户手动选过的插件音源 id（只存本机）。
final followedArtistBindingsProvider =
    AsyncNotifierProvider<FollowedArtistBindingsNotifier, Map<String, String>>(
      FollowedArtistBindingsNotifier.new,
    );

class FollowedArtistBindingsNotifier
    extends AsyncNotifier<Map<String, String>> {
  @override
  Future<Map<String, String>> build() {
    return ref.read(followedArtistBindingStoreProvider).load();
  }

  /// 把某个平台绑定到本机指定的插件音源。
  Future<void> bind(String platform, String sourceId) async {
    final baseId = FollowedArtist.platformOf(platform);
    if (baseId.isEmpty || sourceId.trim().isEmpty) return;
    final store = ref.read(followedArtistBindingStoreProvider);
    final current = <String, String>{
      ...(state.valueOrNull ?? await store.load()),
    };
    if (current[baseId] == sourceId) return;
    current[baseId] = sourceId;
    await store.save(current);
    state = AsyncData(current);
  }
}
