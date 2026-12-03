import '../../../core/network/music_api_service.dart';

/// DI.FM（AudioAddict 网络）的公开接口客户端。
///
/// 这些接口是网页播放器自己使用的接口，并非官方开放 API，字段可能变动。
/// 三个接口都不需要登录：
/// * `GET /v1/di/channels`：全部频道（名称、简介、封面、分类 id）。
/// * `GET /v1/di/channel_filters`：频道分类（Trance / House / Techno…）。
/// * `GET /v1/di/currently_playing`：所有频道当前正在播放的曲目。
/// * `GET /v1/di/listen/{quality}/{key}`：某个频道的免费流服务器列表。
class DifmApi {
  DifmApi({MusicApiService? api, String baseUrl = _defaultBaseUrl})
    : _api = api ?? MusicApiService.shared,
      _baseUrl = baseUrl;

  static const String _defaultBaseUrl = 'https://api.audioaddict.com/v1/di';

  /// 免费档位：96k MP3。另一个可选档位是 `public1`（64k AAC）。
  static const String publicQuality = 'public3';

  final MusicApiService _api;
  final String _baseUrl;

  /// 频道。
  Future<List<DifmChannel>> channels() async {
    final response = await _api.get('$_baseUrl/channels');
    if (response.statusCode != 200) {
      throw DifmException('获取 DI.FM 频道失败（HTTP ${response.statusCode}）');
    }
    final data = response.data;
    if (data is! List) throw const DifmException('DI.FM 频道数据格式错误');
    return data
        .whereType<Map>()
        .map((e) => DifmChannel.fromJson(Map<String, dynamic>.from(e)))
        .where((e) => e.key.isNotEmpty)
        .toList(growable: false);
  }

  /// 各频道当前播放的曲目，按频道 key 索引。
  Future<Map<String, DifmTrack>> nowPlaying() async {
    final response = await _api.get('$_baseUrl/currently_playing');
    if (response.statusCode != 200) {
      throw DifmException('获取 DI.FM 曲目信息失败（HTTP ${response.statusCode}）');
    }
    final data = response.data;
    if (data is! List) return const {};
    final result = <String, DifmTrack>{};
    for (final item in data) {
      if (item is! Map) continue;
      final key = '${item['channel_key'] ?? ''}';
      final track = item['track'];
      if (key.isEmpty || track is! Map) continue;
      result[key] = DifmTrack.fromJson(Map<String, dynamic>.from(track));
    }
    return result;
  }

  /// 频道分类。接口里带 `meta: true` 的是 Popular / New 这类元分类，
  /// 选频道时用普通流派分类就够了。
  Future<List<DifmCategory>> channelCategories() async {
    final response = await _api.get('$_baseUrl/channel_filters');
    if (response.statusCode != 200) return const [];
    final data = response.data;
    if (data is! List) return const [];
    return data
        .whereType<Map>()
        .map((e) => DifmCategory.fromJson(Map<String, dynamic>.from(e)))
        .where((e) => e.key.isNotEmpty && e.name.isNotEmpty && !e.meta)
        .toList(growable: false);
  }

  /// 免费流服务器列表。
  ///
  /// 接口返回的是 `http://pubN.di.fm:80/di_<key>` 这样的裸流地址；
  /// 部分地区访问不到这些服务器时，只能借助网络代理播放。
  Future<List<String>> streamServers(
    String channelKey, {
    String quality = publicQuality,
  }) async {
    if (channelKey.isEmpty) return const [];
    final response = await _api.get(
      '$_baseUrl/listen/$quality/${Uri.encodeComponent(channelKey)}',
    );
    if (response.statusCode != 200) return const [];
    final data = response.data;
    if (data is! List) return const [];
    return data
        .map((e) => '$e'.trim())
        .where((e) => e.startsWith('http://') || e.startsWith('https://'))
        .toList(growable: false);
  }

  /// 给出一个可直接交给播放器的流地址。
  ///
  /// 优先使用接口返回的服务器（https 优先），接口不可用时退回到已知的地址
  /// 规则；仍取不到时返回空字符串，由调用方提示用户。
  Future<String> streamUrl(
    String channelKey, {
    String quality = publicQuality,
  }) async {
    final servers = await streamServers(channelKey, quality: quality);
    if (servers.isNotEmpty) {
      final https = servers.where((e) => e.startsWith('https://'));
      return https.isNotEmpty ? https.first : servers.first;
    }
    if (channelKey.isEmpty) return '';
    return 'http://pub1.di.fm/di_$channelKey';
  }
}

class DifmChannel {
  const DifmChannel({
    required this.id,
    required this.key,
    required this.name,
    required this.description,
    required this.coverUrl,
    required this.categoryIds,
  });

  final int id;
  final String key;
  final String name;
  final String description;

  /// 已规范化成 https 的封面地址（去掉 CDN 模板参数）。
  final String coverUrl;

  /// DI.FM 自己的频道分类 id，可用于分组 / 搜索关键词。
  final List<int> categoryIds;

  static String _normalizeCover(Object? raw) {
    var value = '$raw'.trim();
    final template = value.indexOf('{');
    if (template > 0) value = value.substring(0, template);
    if (value.startsWith('//')) return 'https:$value';
    if (value.startsWith('http://')) return 'https://${value.substring(7)}';
    return value;
  }

  factory DifmChannel.fromJson(Map<String, dynamic> json) {
    final images = json['images'];
    final cover = images is Map
        ? (images['square'] ?? images['default'] ?? images['compact'])
        : null;
    final rawCategories = json['channel_filter_ids'];
    return DifmChannel(
      id: int.tryParse('${json['id'] ?? ''}') ?? 0,
      key: '${json['key'] ?? ''}',
      name: '${json['name'] ?? ''}',
      description: '${json['description_short'] ?? json['description'] ?? ''}',
      coverUrl: _normalizeCover(cover ?? json['asset_url']),
      categoryIds: rawCategories is List
          ? rawCategories
                .map((e) => int.tryParse('$e'))
                .whereType<int>()
                .toList(growable: false)
          : const [],
    );
  }
}

/// 频道分类（如 Trance、House、Techno）。
class DifmCategory {
  const DifmCategory({
    required this.id,
    required this.key,
    required this.name,
    required this.meta,
    required this.channelIds,
  });

  final int id;
  final String key;
  final String name;
  final bool meta;
  final Set<int> channelIds;

  factory DifmCategory.fromJson(Map<String, dynamic> json) {
    final channels = json['channels'];
    return DifmCategory(
      id: int.tryParse('${json['id'] ?? ''}') ?? 0,
      key: '${json['key'] ?? ''}',
      name: '${json['name'] ?? ''}',
      meta: json['meta'] == true,
      channelIds: channels is List
          ? channels
                .whereType<Map>()
                .map((e) => int.tryParse('${e['id'] ?? ''}'))
                .whereType<int>()
                .toSet()
          : <int>{},
    );
  }
}

/// 频道当前播放的曲目。
class DifmTrack {
  const DifmTrack({
    required this.id,
    required this.artist,
    required this.title,
    required this.startAt,
    required this.duration,
  });

  final int id;
  final String artist;
  final String title;

  /// 曲目开始的本地时间（由接口给出带时区的 ISO 字符串）。
  final DateTime? startAt;
  final Duration duration;

  String get display => [artist, title].where((e) => e.isNotEmpty).join(' - ');

  factory DifmTrack.fromJson(Map<String, dynamic> json) {
    final rawStart = json['start_time']?.toString();
    final rawDuration = json['duration'];
    return DifmTrack(
      id: int.tryParse('${json['id'] ?? ''}') ?? 0,
      artist: '${json['display_artist'] ?? ''}',
      title: '${json['display_title'] ?? ''}',
      startAt: rawStart == null ? null : DateTime.tryParse(rawStart),
      duration: Duration(
        seconds: (double.tryParse('$rawDuration') ?? 0).round(),
      ),
    );
  }
}

class DifmException implements Exception {
  const DifmException(this.message);

  final String message;

  @override
  String toString() => message;
}
