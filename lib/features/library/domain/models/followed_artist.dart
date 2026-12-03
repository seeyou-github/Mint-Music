/// 「关注歌手」列表里的一位歌手。
///
/// 只记歌手身份 + 歌曲 / 专辑**数量**，不保存歌曲列表，也不保存专辑列表：
/// 关注一个歌手可能对应上千首作品，全存下来既占空间又会让同步包膨胀。
/// 需要看具体内容时按 [artistId] + [source] 重新进歌手主页拉取。
class FollowedArtist {
  const FollowedArtist({
    required this.id,
    required this.artistId,
    required this.name,
    required this.source,
    this.coverUrl = '',
    this.songCount,
    this.albumCount,
    this.updatedAt = 0,
    this.active = true,
    this.raw = const {},
  });

  /// 跨音源同名歌手也算不同条目（不同插件的详情接口互不通用）。
  static String buildId(String source, String artistId) =>
      '${source.trim()}::$artistId';

  final String id;
  final String artistId;
  final String name;
  final String source;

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

  FollowedArtist copyWith({
    String? id,
    String? artistId,
    String? name,
    String? source,
    String? coverUrl,
    int? songCount,
    int? albumCount,
    int? updatedAt,
    bool? active,
    Map<String, dynamic>? raw,
  }) {
    return FollowedArtist(
      id: id ?? this.id,
      artistId: artistId ?? this.artistId,
      name: name ?? this.name,
      source: source ?? this.source,
      coverUrl: coverUrl ?? this.coverUrl,
      songCount: songCount ?? this.songCount,
      albumCount: albumCount ?? this.albumCount,
      updatedAt: updatedAt ?? this.updatedAt,
      active: active ?? this.active,
      raw: raw ?? this.raw,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'artistId': artistId,
    'name': name,
    'source': source,
    'coverUrl': coverUrl,
    'songCount': songCount,
    'albumCount': albumCount,
    'updatedAt': updatedAt,
    'active': active,
    'raw': raw,
  };

  factory FollowedArtist.fromJson(Map<String, dynamic> json) {
    final id = '${json['id'] ?? ''}';
    final artistId = '${json['artistId'] ?? ''}';
    final source = '${json['source'] ?? ''}';
    return FollowedArtist(
      id: id.isNotEmpty ? id : FollowedArtist.buildId(source, artistId),
      artistId: artistId,
      name: '${json['name'] ?? ''}',
      source: source,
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
