import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../library/domain/models/recently_played.dart';
import '../../player/application/playback_context.dart';
import '../../player/application/playback_controller.dart';
import '../../player/domain/models/playback_state.dart';
import '../../player/domain/models/song.dart';
import '../data/difm_api.dart';
import '../data/difm_catalog_cache.dart';
import '../data/difm_selection_store.dart';
import '../data/radio_cover_cache.dart';

export '../data/difm_api.dart'
    show DifmApi, DifmCategory, DifmChannel, DifmException;
export '../data/difm_catalog_cache.dart' show DifmCatalog, DifmCatalogCache;
export '../data/difm_selection_store.dart' show DifmSelection;

final difmApiProvider = Provider<DifmApi>((ref) => DifmApi());

/// 频道 + 分类的目录（30 天落盘缓存，见 [DifmCatalogCache]）。
///
/// 两个列表接口加起来 1.7MB，只有频道增删这种低频变动才需要重拉。
final difmCatalogProvider = FutureProvider<DifmCatalog>((ref) async {
  final cached = await DifmCatalogCache.read();
  if (cached != null) return cached;
  return DifmCatalogCache.fetch(ref.read(difmApiProvider));
});

/// DI.FM 的全部频道（约 119 个，含封面与简介）。
final difmChannelsProvider = FutureProvider<List<DifmChannel>>((ref) async {
  return (await ref.watch(difmCatalogProvider.future)).channels;
});

/// 频道分类，用于选择弹层里的分类筛选。
final difmCategoriesProvider = FutureProvider<List<DifmCategory>>((ref) async {
  return (await ref.watch(difmCatalogProvider.future)).categories;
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
  return _channelKeyOfSongId(id);
});

const String _songIdPrefix = 'difm:';

/// 本次 DI.FM 播放正在收听的频道（仅内存，用于队列播完后取下一轮）。
final difmActiveChannelProvider = StateProvider<DifmChannel?>((ref) => null);

/// 最近一次 DI.FM 起播失败的完整上下文（请求 / 响应 / 原因），供错误弹框展示。
final difmLastFailureProvider = StateProvider<DifmFailure?>((ref) => null);

/// 正在获取 DI.FM 播放地址（卡片显示转圈，与普通电台起播一致）。
final difmStartingProvider = StateProvider<bool>((ref) => false);

String? _channelKeyOfSongId(String? id) {
  if (id == null || !id.startsWith(_songIdPrefix)) return null;
  final value = id.substring(_songIdPrefix.length);
  final hash = value.indexOf('#');
  return hash < 0 ? value : value.substring(0, hash);
}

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
  /// 正在拉取下一轮，避免播放状态每 200ms 触发一次重复请求。
  bool _appending = false;

  /// 拉取失败后的冷却时间。
  DateTime? _nextRetryAt;

  @override
  void build() {
    ref.listen<PlaybackState>(playbackControllerProvider, (_, next) {
      _onPlaybackChanged(next);
    });
  }

  Future<bool> play(DifmChannel channel) async {
    _nextRetryAt = null;
    ref.read(difmActiveChannelProvider.notifier).state = channel;
    ref.read(difmLastFailureProvider.notifier).state = null;
    final starting = ref.read(difmStartingProvider.notifier);
    starting.state = true;
    final api = ref.read(difmApiProvider);
    List<DifmPlayableTrack> playable;
    try {
      playable = await api.tracks(channel.id);
    } catch (error, stack) {
      // pub*.di.fm 主机已失效，兜底只会把真正的错误藏起来；这里记录完整上下文。
      _reportFailure(api, error, stack);
      return false;
    } finally {
      starting.state = false;
    }
    if (playable.isEmpty) {
      _reportFailure(
        api,
        const DifmException('接口返回了空曲目（tracks 为空，或 content.assets 没有可用地址）'),
      );
      return false;
    }
    try {
      final played = await _playTracks(channel, playable);
      if (!played) {
        _reportFailure(api, const DifmException('曲目解析后没有可播放的歌曲'));
      }
      return played;
    } catch (error, stack) {
      _reportFailure(api, error, stack);
      return false;
    }
  }

  /// 播放当前选中的频道（卡片下次直接点时使用）。
  Future<bool> playSelected() async {
    final selection = ref.read(difmSelectionProvider);
    if (selection == null || selection.channelKey.isEmpty) return false;
    final api = ref.read(difmApiProvider);
    try {
      final channels = await ref.read(difmChannelsProvider.future);
      final channel = channels.where((e) => e.key == selection.channelKey);
      if (channel.isEmpty) {
        _reportFailure(api, DifmException('频道目录里找不到 ${selection.channelKey}'));
        return false;
      }
      return await play(channel.first);
    } catch (error, stack) {
      _reportFailure(api, error, stack);
      return false;
    }
  }

  /// 把异常和最近一次请求 / 响应打包，供界面弹框展示。
  void _reportFailure(DifmApi api, Object error, [StackTrace? stack]) {
    final exchange = api.lastExchange;
    final message = error is DifmException ? error.message : '$error';
    var reason = stack == null ? message : '$message\n\n$stack';
    if (reason.length > 4000) {
      reason = '${reason.substring(0, 4000)}\n…（已截断）';
    }
    ref.read(difmLastFailureProvider.notifier).state = DifmFailure(
      request: exchange.request.isEmpty ? '无：失败前没有记录到请求。' : exchange.request,
      response: exchange.response.isEmpty ? '无：请求没有拿到响应数据。' : exchange.response,
      reason: reason.trim().isEmpty ? '未知错误' : reason,
    );
  }

  /// 队列快播完时，继续取下一轮曲目接到后面。
  ///
  /// 网页播放器的做法就是：同一轮曲目用 `tune_in=false` 继续取，
  /// 到期或取空了才用 `tune_in=true` 重新开一轮。
  void _onPlaybackChanged(PlaybackState playback) {
    final channel = ref.read(difmActiveChannelProvider);
    if (channel == null || _appending) return;
    if (_channelKeyOfSongId(playback.currentSong?.id) != channel.key) return;

    final remaining = playback.queue.length - playback.currentIndex - 1;
    if (remaining > 1) return;
    final retryAt = _nextRetryAt;
    if (retryAt != null && DateTime.now().isBefore(retryAt)) return;
    unawaited(_appendNextRound(channel));
  }

  Future<void> _appendNextRound(DifmChannel channel) async {
    _appending = true;
    try {
      final api = ref.read(difmApiProvider);
      var tracks = await api.tracks(channel.id, tuneIn: false);
      if (tracks.isEmpty) {
        tracks = await api.tracks(channel.id);
      }
      if (tracks.isEmpty) throw const DifmException('DI.FM 没有返回曲目');

      final playback = ref.read(playbackControllerProvider);
      if (_channelKeyOfSongId(playback.currentSong?.id) != channel.key) return;
      final existing = playback.queue.map((e) => e.id).toSet();
      final fresh = _buildSongs(
        channel,
        tracks,
      ).where((song) => !existing.contains(song.id)).toList(growable: false);
      if (fresh.isEmpty) throw const DifmException('下一轮曲目重复');

      await ref.read(playbackControllerProvider.notifier).appendToQueue(fresh);
      _nextRetryAt = null;
    } catch (_) {
      // 失败后冷却，避免播放状态 tick 造成请求风暴。
      _nextRetryAt = DateTime.now().add(const Duration(seconds: 10));
    } finally {
      _appending = false;
    }
  }

  List<Song> _buildSongs(DifmChannel channel, List<DifmPlayableTrack> tracks) {
    final quality = ref.read(playbackControllerProvider).currentQuality;
    // 封面优先用已永久缓存的本地文件，避免播放页再去请求 CDN。
    final cachedCover = ref.read(difmSelectionProvider)?.coverPath?.trim();
    // 频道封面：曲目自己没有封面时用它兜底。
    final channelCover = (cachedCover == null || cachedCover.isEmpty)
        ? channel.coverUrl
        : cachedCover;
    return tracks
        .map((track) {
          return Song(
            id: '$_songIdPrefix${channel.key}#${track.id}',
            title: track.title.isNotEmpty ? track.title : channel.name,
            artist: track.artist.isNotEmpty ? track.artist : 'DI.FM',
            album: 'DI.FM 网络电台',
            duration: track.duration.inSeconds,
            // 曲目封面优先，接口没给图时退回频道封面。
            coverUrl: track.coverUrl.isNotEmpty ? track.coverUrl : channelCover,
            sourceUrl: track.url,
            sourceQuality: quality,
            source: 'difm',
          );
        })
        .toList(growable: false);
  }

  Future<bool> _playTracks(
    DifmChannel channel,
    List<DifmPlayableTrack> tracks,
  ) async {
    final songs = _buildSongs(channel, tracks);
    if (songs.isEmpty) return false;

    PlaybackContext.instance.set(
      PlaybackSourceType.radio,
      id: songs.first.id,
      name: channel.name,
    );
    await ref
        .read(playbackControllerProvider.notifier)
        // 电台队列不保存、不记进度（见 PlaybackController.isRadioQueue）。
        .setQueue(songs, userInitiated: false, radio: true);
    return true;
  }
}

final difmPlaybackControllerProvider =
    NotifierProvider<DifmPlaybackController, void>(DifmPlaybackController.new);
