import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../player/application/playback_context.dart';
import '../../player/application/playback_controller.dart';
import '../../player/domain/models/song.dart';
import '../data/difm_api.dart';

export '../data/difm_api.dart'
    show DifmApi, DifmChannel, DifmException, DifmTrack;

final difmApiProvider = Provider<DifmApi>((ref) => DifmApi());

/// DI.FM 的全部频道（约 119 个，含封面与简介）。
final difmChannelsProvider = FutureProvider<List<DifmChannel>>((ref) async {
  return ref.read(difmApiProvider).channels();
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

/// 正在播放的 DI.FM 频道 key（仅用于界面高亮，不控制播放器）。
final currentDifmChannelProvider = Provider<String?>((ref) {
  final id = ref.watch(
    playbackControllerProvider.select((s) => s.currentSong?.id),
  );
  if (id == null || !id.startsWith(_songIdPrefix)) return null;
  return id.substring(_songIdPrefix.length);
});

const String _songIdPrefix = 'difm:';

/// DI.FM 频道的播放入口。
///
/// 频道是直播流，没有「上一首 / 下一首」的概念，所以每次点频道都用一个
/// 只有一首歌的队列交给现有播放器，通知栏、后台播放、媒体键都继续复用。
class DifmPlaybackController extends Notifier<void> {
  @override
  void build() {}

  /// 播放一个频道。返回是否成功发起播放。
  Future<bool> play(DifmChannel channel) async {
    final api = ref.read(difmApiProvider);
    final url = await api.streamUrl(channel.key);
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
