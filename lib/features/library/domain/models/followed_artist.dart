import '../../../plugin/domain/source_id_mapping.dart';

/// 「关注歌手」列表里的一位歌手。
///
/// 只记歌手身份 + 歌曲 / 专辑**数量**，不保存歌曲列表，也不保存专辑列表：
/// 关注一个歌手可能对应上千首作品，全存下来既占空间又会让同步包膨胀。
/// 需要看具体内容时按 [artistId] + 本机绑定到的插件音源重新进歌手主页拉取。
class FollowedArtist {
  const FollowedArtist({
    required this.artistId,
    required this.name,
    required this.platform,
    this.coverUrl = '',
    this.songCount,
    this.albumCount,
    this.updatedAt = 0,
    this.active = true,
    this.raw = const {},
  });

  /// 跨平台稳定 id：`平台id::歌手id`。
  ///
  /// **不能带插件 id**。插件 id 由「平台-作者-版本」推导（见
  /// `PluginService._derivePluginId`），同一平台在另一台设备上装的版本不同，
  /// 插件 id 就变了：以前把它写进 id，同步过去会变成两条同名记录，而且
  /// 找不到对应插件音源（「没有找到该音源」）。插件绑定改成本机自己解析，
  /// 见 `FollowedArtistBindingStore`。
  static String buildId(String platform, String artistId) =>
      '${platformOf(platform)}::$artistId';

  /// 从任意音源 id（`平台id` / `平台id@插件id`）取出平台部分。
  static String platformOf(String sourceId) {
    final trimmed = sourceId.trim();
    final at = trimmed.indexOf('@');
    if (at <= 0) return trimmed;
    return trimmed.substring(0, at);
  }

  final String artistId;
  final String name;

  /// 音源平台 id（`bilibili` / `wy` / `kw` …）。
  ///
  /// 同步 / 备份只带它；具体用哪个插件由本机安装情况决定。
  final String platform;

  /// 歌手头像（可选，仅作为列表项封面；不是专辑 / 歌曲信息）。
  final String coverUrl;

  /// null 表示数量获取失败；旧版本失败时存下的 0 也按未知处理。
  final int? songCount;
  final int? albumCount;

  /// 最后一次关注 / 取消关注的时间（毫秒），跨设备同步按它取新。
  final int updatedAt;

  /// false 表示已取消关注的墓碑；合并远端数据时靠它阻止旧关注"复活"。
  final bool active;

  /// 插件返回的歌手原始条目，用来重新打开歌手主页。
  ///
  /// 这是**一条**歌手的元数据，不含任何歌曲 / 专辑明细。
  final Map<String, dynamic> raw;

  /// 记录 id（含平台，跨设备一致）。
  String get id => buildId(platform, artistId);

  /// 这条记录是否就是这个歌手。
  ///
  /// 平台按等价比较（`bilibili` / `官方_Bilibili_xxx` 视为同一个平台），
  /// 否则同一歌手在两台设备上会被当成两个，关注状态来回打架。
  bool matches(String otherPlatform, String otherArtistId) =>
      artistId == otherArtistId &&
      SourceIdMapping.samePlatform(platform, otherPlatform);

  FollowedArtist copyWith({
    String? artistId,
    String? name,
    String? platform,
    String? coverUrl,
    int? songCount,
    int? albumCount,
    int? updatedAt,
    bool? active,
    Map<String, dynamic>? raw,
  }) {
    return FollowedArtist(
      artistId: artistId ?? this.artistId,
      name: name ?? this.name,
      platform: platform ?? this.platform,
      coverUrl: coverUrl ?? this.coverUrl,
      songCount: songCount ?? this.songCount,
      albumCount: albumCount ?? this.albumCount,
      updatedAt: updatedAt ?? this.updatedAt,
      active: active ?? this.active,
      raw: raw ?? this.raw,
    );
  }

  Map<String, dynamic> toJson() => {
    'artistId': artistId,
    'name': name,
    'platform': platform,
    // 兼容旧版本读取：老代码只认 source，这里写平台 id 也能正常工作。
    'source': platform,
    'coverUrl': coverUrl,
    'songCount': songCount,
    'albumCount': albumCount,
    'updatedAt': updatedAt,
    'active': active,
    'raw': raw,
  };

  factory FollowedArtist.fromJson(Map<String, dynamic> json) {
    final legacyId = '${json['id'] ?? ''}';
    final legacySep = legacyId.lastIndexOf('::');
    var artistId = '${json['artistId'] ?? ''}'.trim();
    if (artistId.isEmpty && legacySep >= 0) {
      artistId = legacyId.substring(legacySep + 2);
    }

    // 平台：新字段优先；旧数据只有 source（`平台id@插件id`）或 id
    // （`平台id@插件id::歌手id`），取平台部分，丢掉随设备变化的插件 id。
    var platform = '${json['platform'] ?? ''}'.trim();
    if (platform.isEmpty) {
      final source = '${json['source'] ?? ''}'.trim();
      if (source.isNotEmpty) {
        platform = platformOf(source);
      } else if (legacySep > 0) {
        platform = platformOf(legacyId.substring(0, legacySep));
      }
    }

    return FollowedArtist(
      artistId: artistId,
      name: '${json['name'] ?? ''}',
      platform: platform,
      coverUrl: '${json['coverUrl'] ?? ''}',
      songCount: (json['songCount'] as num?)?.toInt(),
      albumCount: (json['albumCount'] as num?)?.toInt(),
      updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
      // 老快照没有墓碑字段，默认按「已关注」处理。
      active: json['active'] as bool? ?? true,
      raw: json['raw'] is Map
          ? (json['raw'] as Map).map((key, value) => MapEntry('$key', value))
          : const <String, dynamic>{},
    );
  }
}
