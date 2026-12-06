import 'dart:convert';

import 'package:dio/dio.dart';

import '../../../core/network/music_api_service.dart';
import 'difm_config.dart';

/// 一次 DI.FM 请求的调试快照（仅内存，失败弹框展示用）。
class DifmExchange {
  const DifmExchange({this.request = '', this.response = ''});

  static const DifmExchange empty = DifmExchange();

  /// 请求方法 / 地址 / 请求头。
  final String request;

  /// HTTP 状态 + 响应正文（超长会截断）。
  final String response;
}

/// DI.FM 起播失败的完整上下文：请求、接口返回、错误原因。
class DifmFailure {
  const DifmFailure({
    required this.request,
    required this.response,
    required this.reason,
  });

  final String request;
  final String response;
  final String reason;
}

/// DI.FM（AudioAddict 网络）的公开接口客户端。
///
/// 这些接口是网页播放器自己使用的接口，并非官方开放 API，字段可能变动。
/// 域名、路径、UA、字段名等易变值都放在 [DifmConfig] 里（随构建产物打包，
/// 也支持外部文件覆盖），这里只保留解析逻辑。
///
/// 用到的接口：
/// * `GET /channels`：全部频道（名称、简介、封面、分类 id）。
/// * `GET /channel_filters`：频道分类（Trance / House / Techno…）。
/// * `GET /currently_playing`：所有频道当前正在播放的曲目。
/// * `GET /listen/{quality}/{key}`：某个频道的免费流服务器列表（旧接口）。
/// * `GET /routines/channel/{id}`：网页播放器实际使用的签名曲目地址。
class DifmApi {
  DifmApi({MusicApiService? api, DifmConfig? config})
    : _api = api ?? MusicApiService.shared,
      _config = config;

  /// 免费档位（默认值，实际以 [DifmConfig.streamQuality] 为准）。
  static const String publicQuality = 'public3';

  final MusicApiService _api;

  /// 外部注入的配置（测试用）；为空时走 [DifmConfig.load]。
  final DifmConfig? _config;

  DifmConfig? _resolvedConfig;

  Future<DifmConfig> _cfg() async {
    final ready = _resolvedConfig;
    if (ready != null) return ready;
    final config = _config ?? await DifmConfig.load();
    _resolvedConfig = config;
    return config;
  }

  /// 给请求加上统一 UA（`extra` 里的同名键优先）。
  ///
  /// UA 必须全流程一致：首页、channels、routines 都用它，否则会话会因为
  /// 「UA 与取会话时不一致」被判成 `Invalid Session`。
  Map<String, dynamic> _headers(
    DifmConfig cfg, [
    Map<String, dynamic>? extra,
  ]) => {'User-Agent': cfg.userAgent, ...?extra};

  /// 拼接口地址（`path` 是配置里的路径模板，已替换好占位符）。
  String _url(DifmConfig cfg, String path) => '${cfg.apiBaseUrl}$path';

  /// 最近一次请求 / 响应快照，失败时由播放器读取并展示在错误弹框里。
  DifmExchange lastExchange = DifmExchange.empty;

  /// 响应正文最多保留多少字符：routines 一般十几 KB，够定位问题又不撑爆弹框。
  static const int _maxDebugChars = 12000;

  void _recordRequest(
    String method,
    String url,
    Map<String, dynamic>? headers,
  ) {
    final headerText = headers == null || headers.isEmpty
        ? '（无）'
        : headers.entries.map((e) => '${e.key}: ${e.value}').join('\n');
    lastExchange = DifmExchange(request: '$method $url\n\n请求头：\n$headerText');
  }

  void _recordResponse(int? statusCode, Object? body, {String? statusText}) {
    final status = statusCode == null
        ? (statusText ?? 'HTTP 状态未知')
        : 'HTTP $statusCode';
    final text = _debugText(body);
    final clipped = text.length <= _maxDebugChars
        ? text
        : '${text.substring(0, _maxDebugChars)}\n'
              '…（已截断，原长 ${text.length} 字符）';
    lastExchange = DifmExchange(
      request: lastExchange.request,
      response: '$status\n\n$clipped',
    );
  }

  /// 发 GET 并记录请求 / 响应；异常时也把「没有响应」记下来再抛出。
  Future<Response<dynamic>> _debugGet(
    String url, {
    Map<String, dynamic>? headers,
  }) async {
    _recordRequest('GET', url, headers);
    try {
      final response = await _api.get(url, headers: headers);
      _recordResponse(response.statusCode, response.data);
      return response;
    } catch (error) {
      _recordResponse(null, '请求异常：$error', statusText: '请求失败，没有拿到 HTTP 响应');
      rethrow;
    }
  }

  static String _debugText(Object? body) {
    if (body == null) return '（空）';
    if (body is String) return body;
    try {
      return jsonEncode(body);
    } catch (_) {
      return '$body';
    }
  }

  /// 频道。
  Future<List<DifmChannel>> channels() async {
    final cfg = await _cfg();
    final response = await _debugGet(
      _url(cfg, cfg.endpoint('channels')),
      headers: _headers(cfg),
    );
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

  DifmSession? _cachedSession;
  DateTime? _cachedAt;

  /// 从首页内嵌配置里取网页播放器使用的会话参数。
  ///
  /// 高音质/正常播放走的是 `content.audioaddict.com` 的签名音频地址，
  /// 拿它需要先有 `audio_token`（query 参数）和 `session_key`（请求头）。
  Future<DifmSession> session({bool forceRefresh = false}) async {
    final cfg = await _cfg();
    final cached = _cachedSession;
    final cachedAt = _cachedAt;
    if (!forceRefresh &&
        cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < cfg.sessionCacheTtl) {
      return cached;
    }
    final headers = _headers(cfg, {
      'Accept': 'text/html,application/xhtml+xml,*/*;q=0.8',
    });
    final attempts = cfg.sessionAttempts < 1 ? 1 : cfg.sessionAttempts;
    for (var attempt = 0; attempt < attempts; attempt++) {
      _recordRequest('GET', cfg.homeUrl, headers);
      final html = await _api.getPlainText(cfg.homeUrl, headers: headers);
      _recordResponse(
        null,
        html ?? '（无响应或请求失败）',
        statusText: '首页响应（此请求不返回 HTTP 状态码）',
      );
      if (html != null && html.isNotEmpty) {
        String? field(String name) =>
            RegExp('"$name":"([^"]+)"').firstMatch(html)?.group(1);
        final sessionKey = field(cfg.sessionKeyField);
        final audioToken = field(cfg.audioTokenField);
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
      if (attempt < attempts - 1) {
        await Future<void>.delayed(Duration(milliseconds: 600 * (attempt + 1)));
      }
    }
    throw const DifmException('无法获取 DI.FM 会话信息，请检查网络后重试');
  }

  /// 取一个频道的可播放曲目：自动带会话，会话过期（HTTP 403）时刷新重试一次。
  ///
  /// 返回空列表基本只有一个原因：当前 UA 被 DI.FM 判定成非浏览器，不给签名
  /// 地址。此时自动换一个随机 UA，并丢掉绑定旧 UA 的会话与配置缓存，再试一次；
  /// 用户手动设过 UA 就不随机（见 [DifmConfig.rotateUserAgent]）。
  Future<List<DifmPlayableTrack>> tracks(
    int channelId, {
    bool tuneIn = true,
  }) async {
    final first = await _tracksOnce(channelId, tuneIn: tuneIn);
    if (first.isNotEmpty) return first;
    if (!DifmConfig.rotateUserAgent()) return first;
    _resolvedConfig = null;
    _cachedSession = null;
    _cachedAt = null;
    return _tracksOnce(channelId, tuneIn: tuneIn);
  }

  Future<List<DifmPlayableTrack>> _tracksOnce(
    int channelId, {
    required bool tuneIn,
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
    final cfg = await _cfg();
    // 网页播放器首次收听会带 tune_in=true 重新开一轮 routine；
    // `_` 是 jQuery cache:false 的防缓存参数。
    final path = cfg.endpoint('routine').replaceAll('{id}', '$channelId');
    final uri = Uri.parse(_url(cfg, path)).replace(
      queryParameters: {
        'tune_in': tuneIn.toString(),
        'audio_token': session.audioToken,
        '_': DateTime.now().millisecondsSinceEpoch.toString(),
      },
    );
    final response = await _debugGet(
      uri.toString(),
      headers: _headers(cfg, {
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

  /// 频道分类。接口里带 `meta: true` 的是 Popular / New 这类元分类，
  /// 选频道时用普通流派分类就够了。
  ///
  /// 注意：接口会为每个分类内嵌完整频道数组（整包 1.4MB），这里只取
  /// id/key/name/meta，成员关系由调用方用频道的 `channel_filter_ids` 反推。
  Future<List<DifmCategory>> channelCategories() async {
    final cfg = await _cfg();
    final response = await _debugGet(
      _url(cfg, cfg.endpoint('categories')),
      headers: _headers(cfg),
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
    String? quality,
  }) async {
    if (channelKey.isEmpty) return const [];
    final cfg = await _cfg();
    final path = cfg
        .endpoint('listen')
        .replaceAll('{quality}', quality ?? cfg.streamQuality)
        .replaceAll('{key}', Uri.encodeComponent(channelKey));
    final response = await _debugGet(_url(cfg, path), headers: _headers(cfg));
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
  Future<String> streamUrl(String channelKey, {String? quality}) async {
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
    // 缓存文件里存的是拍平后的字段，接口返回的是原始结构，两种都认。
    final rawCategories = json['channel_filter_ids'] ?? json['categoryIds'];
    return DifmChannel(
      id: int.tryParse('${json['id'] ?? ''}') ?? 0,
      key: '${json['key'] ?? ''}',
      name: '${json['name'] ?? ''}',
      description: '${json['description_short'] ?? json['description'] ?? ''}',
      coverUrl: cover.isNotEmpty
          ? cover
          : _normalizeImageUrl(json['coverUrl'] ?? json['asset_url']),
      categoryIds: rawCategories is List
          ? rawCategories
                .map((e) => int.tryParse('$e'))
                .whereType<int>()
                .toList(growable: false)
          : const [],
    );
  }

  /// 落盘缓存用（字段与 [DifmChannel.fromJson] 的兼容分支对应）。
  Map<String, dynamic> toJson() => {
    'id': id,
    'key': key,
    'name': name,
    'description': description,
    'coverUrl': coverUrl,
    'categoryIds': categoryIds,
  };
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

  /// 该分类下的频道 id。
  ///
  /// 接口里每个分类都内嵌了完整频道对象（17 条 × 最多 101 个，共 1.4MB），
  /// 这里**不再解析**那部分：成员关系改由 `/channels` 响应里每个频道的
  /// `channel_filter_ids` 反推（见 `DifmCatalogCache`），结果与内嵌数组一致。
  final Set<int> channelIds;

  DifmCategory copyWith({Set<int>? channelIds}) => DifmCategory(
    id: id,
    key: key,
    name: name,
    meta: meta,
    channelIds: channelIds ?? this.channelIds,
  );

  factory DifmCategory.fromJson(Map<String, dynamic> json) {
    final rawIds = json['channelIds'];
    return DifmCategory(
      id: int.tryParse('${json['id'] ?? ''}') ?? 0,
      key: '${json['key'] ?? ''}',
      name: '${json['name'] ?? ''}',
      meta: json['meta'] == true,
      channelIds: rawIds is List
          ? rawIds.map((e) => int.tryParse('$e')).whereType<int>().toSet()
          : const <int>{},
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'key': key,
    'name': name,
    'meta': meta,
    'channelIds': channelIds.toList(growable: false),
  };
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
