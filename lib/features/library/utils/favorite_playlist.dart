import '../../player/domain/models/song.dart';
import '../../plugin/domain/source_id_mapping.dart';
import '../domain/models/playlist.dart';
import '../domain/models/recently_played.dart';

/// 收藏专辑 / 作者时写进歌单描述的标记：
/// `mintmusic:album:<平台id>:<id>` / `mintmusic:artist:<平台id>:<id>`。
///
/// 只记**平台** id：插件 id 换设备 / 重装就会变，存进同步数据会让另一台设备
/// 找不到音源。具体用哪个插件由本机解析（见 `SourceBindingStore`）。
final _collectionMarker = RegExp(r'^mintmusic:(album|artist):([^:]+):([^:]+)');

/// 歌单 meta 里的封面来源标记：`true` 表示封面跟随第一首歌（自动封面），
/// `false` 表示歌单有自己的封面（远端歌单封面 / 专辑封面 / 作者头像）。
const String coverFromFirstSongKey = 'coverFromFirstSong';

/// 收藏页里的歌单：区分普通歌单与「收藏的专辑 / 作者」。
extension FavoritePlaylistX on Playlist {
  /// 收藏的专辑 / 作者类型；普通歌单为空。
  ///
  /// 新数据看描述里的标记，早期数据只能按名称前缀识别。
  PlaybackSourceType? get favoriteType {
    final match = _collectionMarker.firstMatch(description.trim());
    if (match != null) {
      return match.group(1) == 'artist'
          ? PlaybackSourceType.artist
          : PlaybackSourceType.album;
    }
    if (name.startsWith('专辑：')) return PlaybackSourceType.album;
    if (name.startsWith('作者：')) return PlaybackSourceType.artist;
    return null;
  }

  /// 是否是用户自己创建 / 导入的歌单。
  ///
  /// 「我的收藏」、收藏的专辑 / 作者、收藏的远端歌单都不算。
  bool get isUserCreated {
    if (id == '__favorites__') return false;
    if (favoriteType != null) return false;
    return meta['discoverId'] == null;
  }

  /// 歌曲列表里是否逐首标注音源。
  ///
  /// 「我的收藏」/ 自建歌单里的歌可能来自不同音源，逐首标出来有用；收藏的
  /// 第三方歌单 / 专辑 / 作者绑定统一音源，顶部已有可切换的音源按钮，
  /// 列表里不再逐首标注。
  ///
  /// 收藏红心不跟这个走：所有歌曲列表都显示（见 `SongListItem.showFavoriteHeart`）。
  bool get showsSourceTag => id == '__favorites__' || isUserCreated;

  /// 去掉「专辑：」「作者：」前缀后的展示名称。
  String get displayName {
    for (final prefix in const ['专辑：', '作者：']) {
      if (name.startsWith(prefix)) {
        final rest = name.substring(prefix.length);
        if (rest.isNotEmpty) return rest;
      }
    }
    return name;
  }

  /// 收藏时所在的音源平台（`bilibili` / `wy` …）；普通本地歌单返回 null。
  ///
  /// 老数据里的标记可能还带着插件 id（`bilibili@插件id`），这里统一取平台。
  String? get favoriteSource {
    final match = _collectionMarker.firstMatch(description.trim());
    if (match != null) {
      final platform = SourceIdMapping.baseIdOf(match.group(2) ?? '');
      return platform.isEmpty ? null : platform;
    }
    final value = SourceIdMapping.baseIdOf(source);
    if (value.isEmpty || value == 'local') return null;
    return value;
  }

  /// 收藏时记录的专辑 / 作者 id，重新拉取详情时使用。
  String? get favoriteCollectionId {
    return _collectionMarker.firstMatch(description.trim())?.group(3);
  }

  /// 封面是否「跟随第一首歌」（也就是歌单自己没有封面）。
  ///
  /// 新建歌单、没有自带封面的远端歌单用第一首歌的封面；收藏的专辑 / 作者
  /// 与收藏、导入的远端歌单都有自己的封面，不随歌曲变化。
  ///
  /// 新数据看 [coverFromFirstSongKey] 标记；早期数据没有标记，按封面对比推断：
  /// 收藏的专辑 / 作者、收藏 / 导入的远端歌单视为自带封面，其余在上述封面
  /// 为空、或正好等于当前第一首歌封面时视为自动封面。
  bool get coverFromFirstSong {
    // 「我的收藏」没有自己的封面，永远跟随第一首歌（删光就是空封面）。
    //
    // 必须放在标记判断**之前**：老数据没有 [coverFromFirstSongKey]，早期推断
    // 可能把「封面恰好与当时第一首歌不一致」判成 false 并固化进 meta，之后
    // 删光歌曲也不会清空封面 —— 这张残留封面会随同步传到别的设备。
    if (id == '__favorites__') return true;
    final flag = meta[coverFromFirstSongKey];
    if (flag is bool) return flag;
    if (favoriteType != null) return false;
    if (meta['discoverId'] != null) return false;
    final cover = coverImgUrl.trim();
    if (cover.isEmpty) return true;
    final firstCover = songs.isNotEmpty
        ? (songs.first.coverUrl ?? '').trim()
        : '';
    return firstCover.isNotEmpty && cover == firstCover;
  }

  /// 歌单是否有自己的封面（有的话增删歌曲都不能改它）。
  bool get hasOwnCover => !coverFromFirstSong;
}

/// 歌曲列表变化后歌单应使用的封面。
///
/// 歌单有自己的封面（收藏的专辑 / 作者、收藏或导入的远端歌单、用户设置的
/// 封面）时保持原样；只有封面本来就跟随第一首歌时才换成新的第一首歌封面。
String playlistCoverAfterSongChange(
  Playlist playlist,
  List<Song> updatedSongs,
) {
  if (!playlist.coverFromFirstSong) return playlist.coverImgUrl;
  if (updatedSongs.isEmpty) return '';
  return updatedSongs.first.coverUrl ?? '';
}

/// 给歌单补上封面来源标记。
///
/// 新建歌单时由创建方决定；[stored] 用于早期数据（没有标记）——按它当时
/// 的封面推断，避免删歌时把用户自己挑的封面改成第一首歌的封面。
Playlist withCoverSourceMeta(Playlist playlist, {Playlist? stored}) {
  if (playlist.meta.containsKey(coverFromFirstSongKey)) return playlist;
  final follows = (stored ?? playlist).coverFromFirstSong;
  return playlist.copyWith(
    meta: {...playlist.meta, coverFromFirstSongKey: follows},
  );
}

/// 把收藏专辑 / 作者时写进描述的标记音源统一成平台 id。
///
/// 标记只存平台（`mintmusic:album:<平台id>:<id>`）：插件 id 换设备就变，
/// 存进同步数据会让另一台设备找不到音源。老数据里的插件 id 读取时由
/// [FavoritePlaylistX.favoriteSource] 归一化，这里在写入时兜底一次。
/// 不是收藏标记的描述原样返回。
String normalizeFavoriteMarkerSource(String description) {
  final match = _collectionMarker.firstMatch(description.trim());
  if (match == null) return description;
  final current = match.group(2) ?? '';
  final platform = SourceIdMapping.baseIdOf(current);
  if (platform.isEmpty || platform == current) return description;
  return description.replaceRange(
    match.start,
    match.end,
    'mintmusic:${match.group(1)}:$platform:${match.group(3)}',
  );
}

/// 播放收藏内容前，把「这台设备选中的插件」套到歌曲上。
///
/// [source] 现在通常是**平台 id**（收藏只存平台）：歌曲本来就在这个平台上的
/// 会原样返回，播放时由 `MusicSourceManager` 按本机插件解析；只有歌单里混进
/// 别的平台的歌时才会被改写成这个平台。
///
/// 传插件变体（`平台id@插件id`，来自本机 `SourceBindingStore` 的手动切换）时，
/// 把它记成歌曲级「优先插件」——优先级高于设置里的「优先音源」，插件不可用
/// 时仍按平台回退，所以这里不改写歌曲的平台音源（[Song.source] 保持平台）。
List<Song> applyFavoriteSource(List<Song> songs, String? source) {
  final target = source?.trim();
  if (target == null || target.isEmpty || target == 'local') return songs;
  final targetIsPlugin = target.contains('@');

  return [
    for (final song in songs)
      if (_keepSongSource(song, target, targetIsPlugin))
        song
      else if (targetIsPlugin)
        // 记下优先插件；歌曲原本硬绑在别的插件上时退回平台 id，
        // 否则优先插件根本轮不到（选插件前会按音源过滤 host）。
        song.copyWith(
          source: _shouldDropPluginSource(song, target)
              ? _baseSource(song.source!.trim())
              : null,
          preferredSource: target,
          clearSourceUrl: true,
          clearSourceHeaders: true,
          clearSourceQuality: true,
        )
      else
        song.copyWith(
          source: target,
          clearPreferredSource: true,
          clearSourceUrl: true,
          clearSourceHeaders: true,
          clearSourceQuality: true,
        ),
  ];
}

/// 歌曲当前硬绑的插件和 [target] 不是同一个时，需要退回平台 id。
bool _shouldDropPluginSource(Song song, String target) {
  final current = song.source?.trim() ?? '';
  return current.contains('@') && current != target;
}

/// 歌曲已经在用收藏音源（或同一平台的插件变体）时保持原样。
///
/// 收藏音源只精确到平台（`wy`）时，保留原有的 `wy@插件` —— 变体信息更具体；
/// 收藏音源本身就是插件变体时，已经绑定同一个插件就不必再改。
bool _keepSongSource(Song song, String target, bool targetPlugin) {
  if (song.isLocal) return true;
  final current = song.source?.trim();
  if (targetPlugin) {
    // 已经硬绑到同一个插件，或者已经记着这个优先插件，都不用再改。
    return song.preferredSource == target || current == target;
  }
  if (current == null || current.isEmpty) return false;
  if (current == target) return true;
  return _baseSource(current) == target;
}

String _baseSource(String source) {
  final separator = source.indexOf('@');
  return separator <= 0 ? source : source.substring(0, separator);
}
