import '../../../player/domain/models/song.dart';
import '../../../plugin/domain/source_id_mapping.dart';

class Playlist {
  final String id;
  final String name;
  final String description;
  final String coverImgUrl;
  final String source;
  final DateTime createTime;
  final DateTime updateTime;
  final List<Song> songs;
  final Map<String, dynamic> meta;

  const Playlist({
    required this.id,
    required this.name,
    this.description = '',
    this.coverImgUrl = '',
    this.source = 'local',
    required this.createTime,
    required this.updateTime,
    this.songs = const [],
    this.meta = const {},
  });

  int get songCount => songs.length;

  Playlist copyWith({
    String? id,
    String? name,
    String? description,
    String? coverImgUrl,
    String? source,
    DateTime? createTime,
    DateTime? updateTime,
    List<Song>? songs,
    Map<String, dynamic>? meta,
  }) {
    return Playlist(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      coverImgUrl: coverImgUrl ?? this.coverImgUrl,
      source: source ?? this.source,
      createTime: createTime ?? this.createTime,
      updateTime: updateTime ?? this.updateTime,
      songs: songs ?? this.songs,
      meta: meta ?? this.meta,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'description': description,
      'coverImgUrl': coverImgUrl,
      'source': source,
      'createTime': createTime.toIso8601String(),
      'updateTime': updateTime.toIso8601String(),
      'songs': songs.map((s) => s.toJson()).toList(),
      'meta': meta,
    };
  }

  /// 落盘 / 同步快照用的瘦身版：歌曲不带整段歌词 / 请求头、插件原始数据
  /// 也裁掉，见 [Song.toPersistJson]。导出 / 分享用 [toJson] 保持完整。
  Map<String, dynamic> toPersistJson() {
    return {
      'id': id,
      'name': name,
      'description': description,
      'coverImgUrl': coverImgUrl,
      'source': source,
      'createTime': createTime.toIso8601String(),
      'updateTime': updateTime.toIso8601String(),
      'songs': songs.map((s) => s.toPersistJson()).toList(),
      'meta': meta,
    };
  }

  factory Playlist.fromJson(Map<String, dynamic> json) {
    return Playlist(
      id: json['id'] ?? '',
      name: json['name'] ?? '',
      description: json['description'] ?? '',
      coverImgUrl: json['coverImgUrl'] ?? '',
      // 音源只留平台 id：老数据里可能是 `平台id@插件id`（收藏时绑定的插件），
      // 插件 id 换设备就变，读出来统一成平台，下次保存即完成迁移。
      source: SourceIdMapping.baseIdOf('${json['source'] ?? 'local'}'),
      createTime: DateTime.tryParse(json['createTime'] ?? '') ?? DateTime.now(),
      updateTime: DateTime.tryParse(json['updateTime'] ?? '') ?? DateTime.now(),
      songs:
          (json['songs'] as List<dynamic>?)
              ?.map((s) => Song.fromJson(s as Map<String, dynamic>))
              .toList() ??
          [],
      meta: json['meta'] as Map<String, dynamic>? ?? {},
    );
  }
}
