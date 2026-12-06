import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../plugin/application/music_source_manager.dart';
import '../../plugin/application/plugin_providers.dart';
import '../../plugin/domain/plugin_types.dart';
import '../data/source_binding_store.dart';
import '../domain/models/playlist.dart';
import '../utils/favorite_playlist.dart';

final sourceBindingStoreProvider = Provider<SourceBindingStore>((ref) {
  return const SourceBindingStore();
});

/// 「这台设备用哪个插件」的绑定表（平台级 + 歌单级）。
final sourceBindingsProvider =
    AsyncNotifierProvider<SourceBindingsNotifier, SourceBindings>(
      SourceBindingsNotifier.new,
    );

class SourceBindingsNotifier extends AsyncNotifier<SourceBindings> {
  @override
  Future<SourceBindings> build() {
    return ref.read(sourceBindingStoreProvider).load();
  }

  Future<SourceBindings> _current() async {
    return state.valueOrNull ??
        await ref.read(sourceBindingStoreProvider).load();
  }

  Future<void> _apply(SourceBindings next) async {
    await ref.read(sourceBindingStoreProvider).save(next);
    state = AsyncData(next);
  }

  /// 这个平台的默认插件换成 [sourceId]（关注歌手页 / 歌单页共用）。
  Future<void> bindPlatform(String platform, String sourceId) async {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty) return;
    final current = await _current();
    if (current.forPlatform(platform) == trimmed) return;
    await _apply(current.withPlatform(platform, trimmed));
  }

  /// 只给这个歌单换插件（收藏的专辑 / 作者 / 榜单）。
  Future<void> bindPlaylist(String playlistId, String sourceId) async {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty || playlistId.trim().isEmpty) return;
    final current = await _current();
    if (current.forPlaylist(playlistId) == trimmed) return;
    await _apply(current.withPlaylist(playlistId, trimmed));
  }

  /// 取消歌单级绑定，回到平台默认。
  Future<void> clearPlaylist(String playlistId) async {
    final current = await _current();
    await _apply(current.withoutPlaylist(playlistId));
  }
}

/// 本机某个平台已安装（且启用）的插件音源，供下拉框 / 切换绑定用。
///
/// 同步过来的数据只带平台 id，插件由本机解析：装了哪个版本、有没有被用户在
/// 插件管理页关掉，都以这里为准。
final installedSourcesForPlatformProvider =
    Provider.family<List<SourceInfo>, String>((ref, platform) {
      // 插件装 / 卸 / 开关变化都要让下拉框跟着变。
      ref.watch(pluginSupportedSourcesProvider);
      final manager = ref.watch(musicSourceManagerProvider);
      return manager.installedSourcesForPlatform(platform, includeLx: false);
    });

/// 收藏的歌单 / 专辑 / 作者 / 榜单实际该用哪个插件音源。
///
/// 歌单级绑定（本机手动切换）→ 平台绑定 → 本机默认插件；本机没装同平台插件
/// 时返回 null（界面提示「未安装」）。
String? resolvePlaylistSourceId({
  required MusicSourceManager manager,
  required SourceBindings bindings,
  required String playlistId,
  required String? platform,
}) {
  final resolvedPlatform = platform?.trim() ?? '';
  if (resolvedPlatform.isEmpty) return null;
  final preferred = bindings.resolve(
    playlistId: playlistId,
    platform: resolvedPlatform,
  );
  return manager.localSourceIdForPlatform(
    resolvedPlatform,
    preferred: preferred,
  );
}

/// [Playlist] 版本：音源取 `favoriteSource`（收藏标记里的平台 id）。
String? resolvePlaylistSourceIdFor(
  MusicSourceManager manager,
  SourceBindings bindings,
  Playlist playlist,
) {
  return resolvePlaylistSourceId(
    manager: manager,
    bindings: bindings,
    playlistId: playlist.id,
    platform: playlist.favoriteSource,
  );
}
