import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/followed_artist_store.dart';
import '../domain/models/followed_artist.dart';

final followedArtistStoreProvider = Provider<FollowedArtistStore>((ref) {
  return FollowedArtistStore();
});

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

  bool isFollowed(String id) =>
      (state.valueOrNull ?? const []).any((artist) => artist.id == id);

  /// 关注（或更新数量）：再次关注已取消的歌手时会重新激活。
  Future<void> follow(FollowedArtist artist) async {
    final store = ref.read(followedArtistStoreProvider);
    final now = DateTime.now().millisecondsSinceEpoch;
    final all = await store.load();
    final index = all.indexWhere((item) => item.id == artist.id);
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
