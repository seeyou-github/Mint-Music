import '../../../core/network/music_api_service.dart';

/// DI.FM（AudioAddict 网络）的公开接口客户端。
///
/// 这些接口是网页播放器自己使用的接口，并非官方开放 API，字段可能变动。
/// 三个接口都不需要登录：
/// * `GET /v1/di/channels`：全部频道（名称、简介、封面、分类 id）。
/// * `GET /v1/di/channel_filters`：频道分类（Trance / House / Techno…）。
/// * `GET /v1/di/currently_playing`：所有频道当前正在播放的曲目。
/// * `GET /v1/di/listen/{quality}/{key}`：某个频道的免费流服务器列表（旧接口）。
/// * `GET /v1/di/routines/channel/{id}`：网页播放器实际使用的签名曲目地址。
class DifmApi {
  DifmApi({MusicApiService? api, String baseUrl = _defaultBaseUrl})
    : _api = api ?? MusicApiService.shared,
      _baseUrl = baseUrl;

  static const String _defaultBaseUrl = 'https://api.audioaddict.com/v1/di';

  /// 免费档位：96k MP3。另一个可选档位是 `public1`（64k AAC）。
  static const String publicQuality = 'public3';

  final MusicApiService _api;
  final String _baseUrl;

  /// 访问 DI.FM 时统一使用的 UA。
  ///
  /// 这里**不能**伪装成浏览器，两个地方都会被拦：
  /// 1. 首页前面挂着 Cloudflare，「自称 Chrome 但没有 JS 能力」的请求直接
  ///    返回 403 的 `Just a moment...` 挑战页（补齐 `sec-ch-ua`、
  ///    `sec-fetch-*` 也一样，实测必挂）。
  /// 2. `api.audioaddict.com` 会把会话和拿会话时的 UA 绑定：用 A UA 取的
  ///    `session_key`，换成 B UA 调 `routines` 就返回 403 `Invalid Session`。
  ///
  /// 所以整个类里所有请求都必须带同一个非浏览器 UA，不能落到
  /// [MusicApiService] 默认的移动 Chrome UA 上。
  static const String _userAgent = 'MintMusic/1.0 (Flutter; DI.FM client)';

  /// 给请求加上统一 UA（`extra` 里的同名键优先）。
  Map<String, dynamic> _headers([Map<String, dynamic>? extra]) => {
    'User-Agent': _userAgent,
    ...?extra,
  };

  /// 频道。
  Future<List<DifmChannel>> channels() async {
    final response = await _api.get('$_baseUrl/channels', headers: _headers());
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

  /// 会话缓存时长。签名地址有效期内复用同一个会话，避免每次续播都重新
  /// 下载 500KB 首页。
  static const Duration _sessionTtl = Duration(minutes: 10);

  DifmSession? _cachedSession;
  DateTime? _cachedAt;

  /// 从首页内嵌配置里取网页播放器使用的会话参数。
  ///
  /// 高音质/正常播放走的是 `content.audioaddict.com` 的签名音频地址，
  /// 拿它需要先有 `audio_token`（query 参数）和 `session_key`（请求头）。
  Future<DifmSession> session({bool forceRefresh = false}) async {
    final cached = _cachedSession;
    final cachedAt = _cachedAt;
    if (!forceRefresh &&
        cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < _sessionTtl) {
      return cached;
    }
    final headers = _headers({
      'Accept': 'text/html,application/xhtml+xml,*/*;q=0.8',
    });
    for (var attempt = 0; attempt < 5; attempt++) {
      final html = await _api.getPlainText(
        'https://www.di.fm/',
        headers: headers,
      );
      if (html != null && html.isNotEmpty) {
        String? field(String name) =>
            RegExp('"$name":"([^"]+)"').firstMatch(html)?.group(1);
        final sessionKey = field('session_key');
        final audioToken = field('audio_token');
        if (sessionKey != null && audioToken != null) {
          final session = DifmSession(
            sessionKey: sessionKey,
            audioToken: audioToken,
          );
          _cachedSession = session;
          _cachedAt = DateTime.now();
          return session;
        }
      }
      if (attempt < 4) {
        await Future<void>.delayed(Duration(milliseconds: 600 * (attempt + 1)));
      }
    }
    throw const DifmException('无法获取 DI.FM 会话信息，请检查网络后重试');
  }

  /// 取一个频道的可播放曲目：自动带会话，会话过期（HTTP 403）时刷新重试一次。
  Future<List<DifmPlayableTrack>> tracks(
    int channelId, {
    bool tuneIn = true,
  }) async {
    try {
      return await routineTracks(channelId, await session(), tuneIn: tuneIn);
    } on DifmSessionExpiredException {
      _cachedSession = null;
      _cachedAt = null;
      return routineTracks(
        channelId,
        await session(forceRefresh: true),
        tuneIn: tuneIn,
      );
    }
  }

  /// 取一个频道的播放列表（routine）。
  ///
  /// 网页播放器不再使用 `pub*.di.fm` 流，而是逐首请求带签名的
  /// `content.audioaddict.com/...mp4` 地址。这里把 routine 里的曲目地址
  /// 解析出来，直接交给播放器。
  Future<List<DifmPlayableTrack>> routineTracks(
    int channelId,
    DifmSession session, {
    bool tuneIn = true,
  }) async {
    if (channelId <= 0) return const [];
    // 网页播放器首次收听会带 tune_in=true 重新开一轮 routine；
    // `_` 是 jQuery cache:false 的防缓存参数。
    final uri = Uri.parse('$_baseUrl/routines/channel/$channelId').replace(
      queryParameters: {
        'tune_in': tuneIn.toString(),
        'audio_token': session.audioToken,
        '_': DateTime.now().millisecondsSinceEpoch.toString(),
      },
    );
    final response = await _api.get(
      uri.toString(),
      headers: _headers({
        'X-Session-Key': session.sessionKey,
        'Accept': 'application/json, text/plain, */*',
      }),
    );
    if (response.statusCode == 403) {
      // 会话失效 / 被判定成非法听众，由调用方换一个新会话重试。
      throw const DifmSessionExpiredException();
    }
    if (response.statusCode != 200) {
      throw DifmException('获取 DI.FM 播放列表失败（HTTP ${response.statusCode}）');
    }
    final data = response.data;
    if (data is! Map) return const [];
    final rawTracks = data['tracks'];
    if (rawTracks is! List) return const [];

    final result = <DifmPlayableTrack>[];
    for (final item in rawTracks) {
      if (item is! Map) continue;
      final content = item['content'];
      final assets = content is Map ? content['assets'] : null;
      String? url;
      if (assets is List) {
        for (final asset in assets) {
          if (asset is! Map) continue;
          var value = '${asset['url'] ?? ''}'.trim();
          if (value.startsWith('//')) value = 'https:$value';
          if (value.startsWith('http://') || value.startsWith('https://')) {
            url = value;
            break;
          }
        }
      }
      if (url == null || url.isEmpty) continue;
      result.add(
        DifmPlayableTrack(
          id: int.tryParse('${item['id'] ?? ''}') ?? 0,
          artist: '${item['display_artist'] ?? ''}',
          title: '${item['display_title'] ?? ''}',
          duration: Duration(
            seconds: (double.tryParse('${item['length'] ?? 0}') ?? 0).round(),
          ),
          url: url,
          coverUrl: _imageUrl(item['images']),
        ),
      );
    }
    return result;
  }

  /// 各频道当前播放的曲目，按频道 key 索引。
  Future<Map<String, DifmTrack>> nowPlaying() async {
    final response = await _api.get(
      '$_baseUrl/currently_playing',
      headers: _headers(),
    );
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
    final response = await _api.get(
      '$_baseUrl/channel_filters',
      headers: _headers(),
    );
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
      headers: _headers(),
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

  factory DifmChannel.fromJson(Map<String, dynamic> json) {
    final cover = _imageUrl(json['images']);
    final rawCategories = json['channel_filter_ids'];
    return DifmChannel(
      id: int.tryParse('${json['id'] ?? ''}') ?? 0,
      key: '${json['key'] ?? ''}',
      name: '${json['name'] ?? ''}',
      description: '${json['description_short'] ?? json['description'] ?? ''}',
      coverUrl: cover.isNotEmpty
          ? cover
          : _normalizeImageUrl(json['asset_url']),
      categoryIds: rawCategories is List
          ? rawCategories
                .map((e) => int.tryParse('$e'))
                .whereType<int>()
                .toList(growable: false)
          : const [],
    );
  }
}

/// 网页播放器的临时会话，只在内存里使用，不要持久化。
class DifmSession {
  const DifmSession({required this.sessionKey, required this.audioToken});

  final String sessionKey;
  final String audioToken;
}

/// 一条带签名的可播放曲目（来自 routine 接口）。
class DifmPlayableTrack {
  const DifmPlayableTrack({
    required this.id,
    required this.artist,
    required this.title,
    required this.duration,
    required this.url,
    this.coverUrl = '',
  });

  final int id;
  final String artist;
  final String title;
  final Duration duration;
  final String url;

  /// 这首曲目自己的封面（DI.FM 的曲库封面）。
  ///
  /// 接口不保证每首都给图，取不到时为空字符串，调用方应退回频道封面。
  final String coverUrl;

  String get display => [artist, title].where((e) => e.isNotEmpty).join(' - ');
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

/// 把接口给的图片地址规范化成可直接加载的 https 地址。
///
/// CDN 返回的是带 `{?size,height,width,quality,pad}` 模板参数的地址，
/// 原样请求会 404，必须把模板部分截掉。
String _normalizeImageUrl(Object? raw) {
  var value = '$raw'.trim();
  final template = value.indexOf('{');
  if (template > 0) value = value.substring(0, template);
  if (value.startsWith('//')) return 'https:$value';
  if (value.startsWith('http://')) return 'https://${value.substring(7)}';
  return value;
}

/// 从 `images` 对象里挑一张可用的封面（方形优先）。
///
/// 频道和曲目用的是同一套结构，所以抽出来共用；没有图片时返回空字符串，
/// 由调用方决定兜底（曲目兜底到频道封面）。
String _imageUrl(Object? images) {
  if (images is! Map) return '';
  return _normalizeImageUrl(
    images['square'] ?? images['default'] ?? images['compact'],
  );
}

class DifmException implements Exception {
  const DifmException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 会话失效（接口返回 403 `A valid listener is required`）。
///
/// 单独建一个类型，方便调用方「换会话重试」而不是把 403 直接抛给用户。
class DifmSessionExpiredException extends DifmException {
  const DifmSessionExpiredException() : super('DI.FM 会话已失效');
}
