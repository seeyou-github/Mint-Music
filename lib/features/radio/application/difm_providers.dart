import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../player/application/playback_context.dart';
import '../../player/application/playback_controller.dart';
import '../../player/domain/models/song.dart';
import '../data/difm_api.dart';
import '../data/difm_selection_store.dart';
import '../data/radio_cover_cache.dart';

export '../data/difm_api.dart'
    show DifmApi, DifmCategory, DifmChannel, DifmException, DifmTrack;
export '../data/difm_selection_store.dart' show DifmSelection;

final difmApiProvider = Provider<DifmApi>((ref) => DifmApi());

/// DI.FM 的全部频道（约 119 个，含封面与简介）。
final difmChannelsProvider = FutureProvider<List<DifmChannel>>((ref) async {
  return ref.read(difmApiProvider).channels();
});

/// 频道分类，用于选择弹层里的分类筛选。
final difmCategoriesProvider = FutureProvider<List<DifmCategory>>((ref) async {
  return ref.read(difmApiProvider).channelCategories();
});

/// 所有频道的当前播放曲目。
final difmNowPlayingProvider = FutureProvider<Map<String, DifmTrack>>((
  ref,
) async {
  return ref.read(difmApiProvider).nowPlaying();
});

/// 某个频道的免费流地址。
final difmStreamUrlProvider = FutureProvider.family<String, String>((
  ref,
  key,
) async {
  return ref.read(difmApiProvider).streamUrl(key);
});

/// 用户上次选中的 DI.FM 频道（含永久保存的封面）。
final difmSelectionStoreProvider = Provider<DifmSelectionStore>((ref) {
  return DifmSelectionStore();
});

final difmSelectionProvider =
    NotifierProvider<DifmSelectionController, DifmSelection?>(
      DifmSelectionController.new,
    );

/// 正在播放的 DI.FM 频道 key（仅用于界面高亮，不控制播放器）。
final currentDifmChannelProvider = Provider<String?>((ref) {
  final id = ref.watch(
    playbackControllerProvider.select((s) => s.currentSong?.id),
  );
  if (id == null || !id.startsWith(_songIdPrefix)) return null;
  final value = id.substring(_songIdPrefix.length);
  final hash = value.indexOf('#');
  return hash < 0 ? value : value.substring(0, hash);
});

const String _songIdPrefix = 'difm:';

/// 用户选中的频道：持久化 + 封面永久缓存。
class DifmSelectionController extends Notifier<DifmSelection?> {
  bool _loaded = false;
  bool _userChanged = false;

  @override
  DifmSelection? build() {
    if (!_loaded) unawaited(_load());
    return null;
  }

  Future<void> _load() async {
    final selection = await ref.read(difmSelectionStoreProvider).load();
    _loaded = true;
    // 用户在读盘完成前就选了频道：以用户的最新选择为准。
    if (!_userChanged && selection != null) state = selection;
  }

  /// 切换频道。返回封面是否已经成功缓存到本地。
  Future<bool> selectChannel(DifmChannel channel) async {
    _userChanged = true;
    final selection = DifmSelection(
      channelKey: channel.key,
      channelName: channel.name,
      coverUrl: channel.coverUrl,
    );
    state = selection;
    await ref.read(difmSelectionStoreProvider).save(selection);
    return _cacheCover(selection);
  }

  /// 封面没取到时重试（例如网络恢复后）。
  Future<bool> retryCover() async {
    final selection = state;
    if (selection == null || selection.coverUrl.isEmpty) return false;
    return _cacheCover(selection);
  }

  /// 用户手动上传封面：同样落到配置目录永久保存。
  Future<void> setManualCover(String localPath) async {
    _userChanged = true;
    final selection = state;
    if (selection == null || localPath.trim().isEmpty) return;
    final cached = await RadioCoverCache.cache(localPath);
    if (cached == null) return;
    final updated = selection.copyWith(coverPath: cached);
    state = updated;
    await ref.read(difmSelectionStoreProvider).save(updated);
  }

  Future<bool> _cacheCover(DifmSelection selection) async {
    _userChanged = true;
    if (selection.coverUrl.isEmpty) return false;
    final cached = await RadioCoverCache.cache(selection.coverUrl);
    if (cached == null) return false;
    final updated = selection.copyWith(coverPath: cached);
    state = updated;
    await ref.read(difmSelectionStoreProvider).save(updated);
    return true;
  }
}

/// DI.FM 频道的播放入口。
///
/// 网页播放器实际走的是 `routines/channel/{id}`，逐首返回带签名的
/// `content.audioaddict.com` 音频地址；这里把整个 routine 的曲目放进队列，
/// 复用主播放器的通知栏、后台播放和媒体键。
class DifmPlaybackController extends Notifier<void> {
  @override
  void build() {}

  Future<bool> play(DifmChannel channel) async {
    final api = ref.read(difmApiProvider);
    try {
      final session = await api.session();
      final playable = await api.routineTracks(channel.id, session);
      if (playable.isNotEmpty) return _playTracks(channel, playable);
    } catch (_) {
      // 老接口兜底：部分网络下仍能拿到 pub*.di.fm 流。
    }
    final url = await api.streamUrl(channel.key);
    return _play(channel, url);
  }

  /// 播放当前选中的频道（卡片下次直接点时使用）。
  Future<bool> playSelected() async {
    final selection = ref.read(difmSelectionProvider);
    if (selection == null || selection.channelKey.isEmpty) return false;
    final channels = await ref.read(difmChannelsProvider.future);
    final channel = channels.where((e) => e.key == selection.channelKey);
    if (channel.isEmpty) return false;
    return play(channel.first);
  }

  Future<bool> _playTracks(
    DifmChannel channel,
    List<DifmPlayableTrack> tracks,
  ) async {
    final quality = ref.read(playbackControllerProvider).currentQuality;
    final nowPlaying = ref.read(difmNowPlayingProvider).valueOrNull;
    final live = nowPlaying?[channel.key];

    final songs = tracks
        .map((track) {
          return Song(
            id: '$_songIdPrefix${channel.key}#${track.id}',
            title: track.title.isNotEmpty
                ? track.title
                : (live?.title ?? channel.name),
            artist: track.artist.isNotEmpty ? track.artist : 'DI.FM',
            album: 'DI.FM 网络电台',
            duration: track.duration.inSeconds,
            coverUrl: channel.coverUrl,
            sourceUrl: track.url,
            sourceQuality: quality,
            source: 'difm',
          );
        })
        .toList(growable: false);
    if (songs.isEmpty) return false;

    PlaybackContext.instance.set(
      PlaybackSourceType.radio,
      id: songs.first.id,
      name: channel.name,
    );
    await ref
        .read(playbackControllerProvider.notifier)
        .setQueue(songs, userInitiated: false);
    return true;
  }

  Future<bool> _play(DifmChannel channel, String url) async {
    if (url.isEmpty) return false;

    final tracks = ref.read(difmNowPlayingProvider).valueOrNull;
    final track = tracks?[channel.key];
    final quality = ref.read(playbackControllerProvider).currentQuality;

    final song = Song(
      id: '$_songIdPrefix${channel.key}',
      title: track?.title ?? channel.name,
      artist: track?.artist ?? 'DI.FM',
      album: 'DI.FM 网络电台',
      duration: track?.duration.inSeconds ?? 0,
      coverUrl: channel.coverUrl,
      // 流地址已经解析好，不要再交给插件音源处理。
      sourceUrl: url,
      sourceQuality: quality,
      source: 'difm',
    );
    PlaybackContext.instance.set(
      PlaybackSourceType.radio,
      id: song.id,
      name: channel.name,
    );
    await ref.read(playbackControllerProvider.notifier).setQueue([
      song,
    ], userInitiated: false);
    return true;
  }
}

final difmPlaybackControllerProvider =
    NotifierProvider<DifmPlaybackController, void>(DifmPlaybackController.new);
