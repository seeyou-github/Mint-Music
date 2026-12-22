import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import '../../../shared/utils/display_name_sanitizer.dart';
import '../../../shared/pagination/page_result.dart';
import '../../player/domain/models/song.dart';
import '../../player/domain/models/lyric_line.dart';
import '../../player/domain/services/lyric_parser.dart';
import '../../discover/domain/models/playlist.dart';
import '../../discover/domain/models/playlist_page.dart';
import '../../discover/domain/models/leaderboard.dart';
import '../domain/plugin_types.dart';
import '../domain/song_year.dart';
import '../../discover/domain/models/search_collection.dart';
import '../domain/source_id_mapping.dart';
import '../domain/source_login_state.dart';
import '../domain/plugin_source_states.dart';
import '../domain/quality_ladder.dart';
import '../domain/source_health.dart';
import '../data/plugin_source_preferences.dart';
import '../data/source_health_store.dart';
import '../data/plugin_service.dart';
import '../data/plugin_host.dart';

/// 调试日志：release 构建直接丢弃。搜索 / 取地址 / 歌词这些热路径以前用
/// 裸 print，release 也要付字符串拼接和控制台 IO 的成本。
///
/// 参数用闭包而不是 String：release 下先 return，实参里的插值 / toList
/// 等求值也不会发生。
void _log(String Function() message) {
  if (!kDebugMode) return;
  debugPrint(message());
}

/// 一次「数据源 → 播放源」尝试的结果。
///
/// 失败尝试也会被记录下来：全失败时用它拼出「哪个源、为什么失败」的汇总，
/// 顺带给界面提供逐步提示（「1/3 失败，正在尝试 XXX…」）。
class DataSourceAttempt {
  /// 播放源 id（`平台id@插件id`）。
  final String sourceId;

  /// 界面上显示的播放源名。
  final String sourceName;
  final bool success;

  /// 这个源耗时（含超时的 10 秒）。
  final Duration elapsed;

  /// 失败原因摘要（成功时为 null）。
  final String? error;

  const DataSourceAttempt({
    required this.sourceId,
    required this.sourceName,
    required this.success,
    required this.elapsed,
    this.error,
  });
}

/// 数据源歌曲解析成功的结果。
class DataSourceResolveOutcome {
  /// 拿到的播放地址（`source` 为实际成功的播放源）。
  final PluginMusicUrlResult result;

  /// 实际成功的播放源 id（`平台id@插件id`）。
  final String playbackSourceId;

  /// 本次尝试过的所有源（最后一条是成功的那个）。
  final List<DataSourceAttempt> attempts;

  const DataSourceResolveOutcome({
    required this.result,
    required this.playbackSourceId,
    required this.attempts,
  });
}

class _CacheEntry<T> {
  final T data;
  final DateTime timestamp;
  final Duration ttl;

  _CacheEntry(this.data, this.ttl) : timestamp = DateTime.now();

  bool get isValid => DateTime.now().difference(timestamp) < ttl;
}

/// 带条数上限的 LRU：插件缓存以前是普通 Map，翻页 / 搜索一多就无限增长
/// （每个 key 都带着整页歌曲）。读命中会把条目移到末尾，超出上限先淘汰
/// 最久没用过的。
class _LruCache<K, V> {
  _LruCache(this.maxEntries);

  final int maxEntries;
  final LinkedHashMap<K, V> _entries = LinkedHashMap();

  V? operator [](K key) {
    final value = _entries.remove(key);
    if (value != null) _entries[key] = value;
    return value;
  }

  /// 是否存在某 key（含缓存的 null 值）；命中的非 null 条目顺带刷新位置。
  bool containsKey(K key) {
    final value = _entries[key];
    if (value != null) {
      _entries.remove(key);
      _entries[key] = value;
    }
    return _entries.containsKey(key);
  }

  void operator []=(K key, V value) {
    _entries.remove(key);
    _entries[key] = value;
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void clear() => _entries.clear();
}

class MusicSourceManager {
  final PluginService _pluginService;

  /// 各类插件结果缓存的条数上限：一页搜索 / 详情通常几十条，50 条足够覆盖
  /// 用户在几个页面间来回切换，又不至于把整页歌曲留到退出。
  static const int _maxCacheEntries = 50;

  final _LruCache<String, _CacheEntry<List<Playlist>>> _hotPlaylistsCache =
      _LruCache(_maxCacheEntries);
  final _LruCache<String, _CacheEntry<Playlist?>> _playlistDetailCache =
      _LruCache(_maxCacheEntries);
  final _LruCache<String, _CacheEntry<List<String>>> _searchSuggestionsCache =
      _LruCache(_maxCacheEntries);
  final _LruCache<String, _CacheEntry<PageResult<Song>>> _searchPageCache =
      _LruCache(_maxCacheEntries);
  final _LruCache<String, _CacheEntry<String?>> _coverCache = _LruCache(
    _maxCacheEntries,
  );
  final _LruCache<String, _CacheEntry<Map<String, List<Song>>>>
  _searchResultsCache = _LruCache(_maxCacheEntries);

  int _suggestRequestId = 0;
  int _searchRequestId = 0;

  static const _hotPlaylistsTTL = Duration(minutes: 5);
  static const _playlistDetailTTL = Duration(minutes: 5);
  static const _searchSuggestionsTTL = Duration(hours: 1);
  static const _searchResultsTTL = Duration(minutes: 5);
  static const _maxConcurrentSources = 5;
  static const _perSourceTimeout = Duration(seconds: 4);

  void clearSearchCache() {
    _searchPageCache.clear();
    _playlistSearchCache = null;
    _coverCache.clear();
    _searchResultsCache.clear();
  }

  void clearAllCaches() {
    _hotPlaylistsCache.clear();
    _playlistDetailCache.clear();
    _searchSuggestionsCache.clear();
    _searchPageCache.clear();
    _playlistSearchCache = null;
    _coverCache.clear();
    _searchResultsCache.clear();
  }

  static const Map<String, String> _sourceIdToName = SourceIdMapping.idToName;

  bool _isValidAudioUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  /// 判断 URL 是否为酷我不可播放地址（提示音或加密格式）。
  ///
  /// 玉宁熙等 LX 插件走 `nmobi.kuwo.cn` 车机端，正常情况下返回真实音频；
  /// 仅当响应中包含 `kw_promo` 等标记、或返回 `.mflac` / `.mgg` 加密封装
  /// 时才需要丢弃。不再因 host 是 `nmobi.kuwo.cn` 就全盘拒绝，避免误杀
  /// 可用的车机地址。
  bool _isKuwoPromptUrl(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('kw_promo')) return true;
    if (lower.contains('kuwo_promo')) return true;
    if (lower.contains('/promo/')) return true;
    if (lower.contains('permission_prompt')) return true;
    if (lower.contains('trial')) return true;
    final pathWithoutQuery = lower.split('?').first;
    if (pathWithoutQuery.endsWith('.mflac')) return true;
    if (pathWithoutQuery.endsWith('.mgg')) return true;
    return false;
  }

  MusicSourceManager(this._pluginService);

  /* ------------------------------------------------------------------ *
   * 插件自带音源的启用/关闭状态
   *
   * 一个插件文件可能同时提供多个音源，用户可以在插件管理页逐个开关。
   * ------------------------------------------------------------------ */

  final PluginSourcePreferences _pluginSourcePreferences =
      PluginSourcePreferences();
  PluginSourceStates _pluginSourceStates = const PluginSourceStates();
  bool _pluginSourceStatesLoaded = false;

  /// 每个播放源「最近一次为什么失败」，只用于拼失败提示。
  ///
  /// 以前源被标记失败后（`excludedSources`），下一次进来会直接走「都已失败」
  /// 的短路分支，原来那句真实原因就丢了 —— 用户只能看到「共 1 个，已停止播放」。
  /// 这里按播放源 id 记住原因，短路时一起带出去。
  final Map<String, String> _lastPlaybackFailure = {};

  /// 记录某个播放源的失败原因（播放器音频层放不出来时由控制器调用）。
  void notePlaybackSourceFailure(String playbackSourceId, String reason) {
    final text = reason.trim();
    if (playbackSourceId.isEmpty || text.isEmpty) return;
    _lastPlaybackFailure[playbackSourceId] = text;
  }

  PluginSourceStates get pluginSourceStates => _pluginSourceStates;

  bool get pluginSourceStatesLoaded => _pluginSourceStatesLoaded;

  /// 插件的某个音源是否启用（未记录过时默认启用）。
  bool isPluginSourceEnabled(String? pluginId, String sourceId) {
    if (pluginId == null || pluginId.isEmpty) return true;
    return _pluginSourceStates.isEnabled(pluginId, sourceId);
  }

  Future<void> loadPluginSourceStates() async {
    if (_pluginSourceStatesLoaded) return;
    _pluginSourceStates = await _pluginSourcePreferences.load();
    _pluginSourceStatesLoaded = true;
  }

  /// 重新从设置文件里读插件音源开关（备份还原后调用）。
  ///
  /// 开关存在 settings.json 里，但这里加载一次就置位不再读，还原后不重读的话
  /// 「插件音源」的开关状态要等重启才变成备份里的样子。
  Future<void> reloadPluginSourceStates() async {
    _pluginSourceStatesLoaded = false;
    await loadPluginSourceStates();
  }

  /// 开启/关闭插件自带的某个音源。
  Future<void> setPluginSourceEnabled(
    String pluginId,
    String sourceId,
    bool enabled,
  ) async {
    await loadPluginSourceStates();
    final disabled = <String>{..._pluginSourceStates.disabled};
    final key = PluginSourceStates.key(pluginId, sourceId);
    if (enabled) {
      disabled.remove(key);
    } else {
      disabled.add(key);
    }
    await _applyPluginSourceStates(
      _pluginSourceStates.copyWith(disabled: disabled),
    );
  }

  /// 清空某个插件的全部音源开关（恢复默认：全部启用）。
  Future<void> resetPluginSources(String pluginId) async {
    await loadPluginSourceStates();
    final disabled = <String>{..._pluginSourceStates.disabled}
      ..removeWhere((key) => key.startsWith('$pluginId:'));
    await _applyPluginSourceStates(
      _pluginSourceStates.copyWith(disabled: disabled),
    );
  }

  Future<void> _applyPluginSourceStates(PluginSourceStates next) async {
    _pluginSourceStates = next;
    _pluginSourceStatesLoaded = true;
    // 音源集合变了，之前缓存的搜索结果/歌单可能包含已关闭的音源，直接丢弃。
    clearAllCaches();
    await _pluginSourcePreferences.save(next);
  }

  void dispose() {}

  /// 插件提供的音源列表（发现页 / 搜索页共用同一份 id 与名称）。
  ///
  /// * 名称取插件声明的 platform（音源平台名，例如「网易云音乐」），不再追加
  ///   插件名——插件名通常就包含平台名，追加会重复；
  /// * 同名同平台（不同作者）的插件都能显示，每个插件的音源用
  ///   `平台id@插件id` 作为唯一 id。
  List<SourceInfo> getPluginSupportedSources() {
    final sources = <SourceInfo>[];
    final seenIds = <String>{};
    final plugins = _pluginService.enabledPlugins;
    final orderedPlugins = [
      ...plugins.where((host) => host.isDataSource),
      ...plugins.where((host) => !host.isDataSource),
    ];

    for (final host in orderedPlugins) {
      final pluginId = _pluginService.getPluginIdForHost(host);
      // 只有插件自带多个音源时才把插件名加上：
      // 单音源插件（MusicFree 常见）的 platform 本身就是插件名，再加一次
      // 会变成「platform - platform」，又长又重复。
      final pluginName = host.sources.length > 1
          ? _pluginDisplayName(host)
          : '';
      for (final source in host.sources) {
        // 名称 → id 的推导与 MusicFree 适配器保持一致（见 SourceIdMapping）。
        // 注意要用插件原始的 platform 名推导，附加的插件名不能参与推导。
        final baseId = SourceIdMapping.deriveId(source.name);
        // 用户在插件管理页关掉的音源不再出现在音源列表里。
        if (!isPluginSourceEnabled(pluginId, baseId)) continue;
        final id = _uniqueSourceId(baseId, pluginId, seenIds);
        seenIds.add(id);
        final displayName = _sourceDisplayName(source.name, pluginName);
        sources.add(
          SourceInfo(
            id: id,
            // 数据源只提供元数据，名字上标出来，避免和同名插件音源混淆。
            name: host.isDataSource ? '$displayName（数据源）' : displayName,
          ),
        );
      }
    }
    return sources;
  }

  /// 平台是否已有已启用（且未在插件管理页关闭）的插件音源。
  ///
  /// 用于区分两种播放失败：真的没装插件（提示去安装）和装了插件但接口
  /// 解析失败（如 bilibili 风控 412，应显示接口返回的具体错误）。
  bool hasPluginForPlatform(String baseId) {
    if (baseId.isEmpty) return false;
    for (final source in getPluginSupportedSources()) {
      if (source.id == baseId || source.id.startsWith('$baseId@')) {
        return true;
      }
    }
    return false;
  }

  /// 插件名（多音源插件用来区分各平台的来源）。
  String _pluginDisplayName(PluginHost host) {
    final name = host.pluginInfo?.name?.trim() ?? '';
    if (name.isEmpty) return '';
    return name.length <= 12 ? name : '${name.substring(0, 12)}…';
  }

  /// 音源展示名。
  ///
  /// * 单音源插件：直接用平台名（平台名本身就是插件名，再加会重复）；
  /// * 多音源插件：平台名 + 插件名（如「酷我音乐-星海音乐源」）。
  String _sourceDisplayName(String sourceName, String pluginName) {
    // 花体 Unicode 混排的名字（𝖧౿ᥣᥣ𝗈 Ԝ𝗈𝗋ᥣᑯ 这类）应用字体没有对应
    // 字形，音源列表 / 播放源下拉里全是豆腐块：展示前统一清洗。
    final source = sanitizeDisplayName(sourceName);
    final plugin = sanitizeDisplayName(pluginName);
    if (plugin.isEmpty) return source;
    return '$source-$plugin';
  }

  /// 插件音源在应用层的 id（`平台id@插件id`）。
  ///
  /// 插件内部只认自己的音源 id（`wy` / `kw` …），应用层要用带插件 id 的
  /// 变体 id 才能区分是哪个插件提供的。
  String _pluginSourceAppId(PluginHost host, String pluginSourceId) {
    final pluginId = _pluginService.getPluginIdForHost(host);
    if (pluginId == null || pluginId.isEmpty) return pluginSourceId;
    if (pluginSourceId.contains('@')) return pluginSourceId;
    return '$pluginSourceId@$pluginId';
  }

  /// 插件音源的唯一 id。
  ///
  /// 插件音源始终使用「平台id@插件id」，避免同名同平台的插件（作者、版本
  /// 完全相同）在音源切换列表里互相覆盖。
  static String _uniqueSourceId(
    String baseId,
    String? pluginId,
    Set<String> seenIds,
  ) {
    if (pluginId != null && pluginId.isNotEmpty) {
      var id = '$baseId@$pluginId';
      var counter = 2;
      while (seenIds.contains(id)) {
        id = '$baseId@$pluginId$counter';
        counter++;
      }
      return id;
    }
    if (!seenIds.contains(baseId)) return baseId;
    var id = '$baseId@${seenIds.length}';
    var counter = 2;
    while (seenIds.contains(id)) {
      id = '$baseId@${pluginId ?? 'plugin'}$counter';
      counter++;
    }
    return id;
  }

  /// 某个音源实际由哪个插件提供服务。
  ///
  /// 歌曲的音源字段可能只记平台 id（例如从搜索结果直接播放时），这里给出
  /// 真正提供地址的插件音源 id（`平台id@插件id`）。
  String? resolvingSourceIdFor(String sourceId, {String? preferredPlugin}) {
    if (sourceId.isEmpty) return null;
    // 已经是插件音源就直接用它。
    final (_, pluginId) = splitSourceId(sourceId);
    if (pluginId != null) return sourceId;
    // 平台 id：找提供该平台的插件。按「优先音源」排序后取第一个，
    // 这样解析播放地址时用的就是真正会被优先使用的那个音源。
    for (final host in _orderedHostsForSource(
      sourceId,
      preferredPlugin: preferredPlugin,
    )) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId == null) continue;
      return _pluginSourceAppId(host, pluginSourceId);
    }
    return null;
  }

  /// 音源的展示名。
  ///
  /// * 平台 id（歌曲只记了平台时）：平台名；
  /// * 单音源插件：插件声明的平台名；
  /// * 多音源插件：平台名 + 插件名（如「酷我音乐-星海音乐源」）。
  String sourceDisplayName(String sourceId) {
    final (baseId, pluginId) = splitSourceId(sourceId);
    if (pluginId == null) {
      return _sourceIdToName[baseId] ?? sourceId;
    }
    for (final host in _pluginService.enabledPlugins) {
      if (_pluginService.getPluginIdForHost(host) != pluginId) continue;
      final pluginName = host.sources.length > 1
          ? _pluginDisplayName(host)
          : '';
      for (final source in host.sources) {
        if (SourceIdMapping.deriveId(source.name) == baseId) {
          final displayName = _sourceDisplayName(source.name, pluginName);
          return host.isDataSource ? '$displayName（数据源）' : displayName;
        }
      }
    }
    final platformName = _sourceIdToName[baseId];
    return platformName ?? baseId;
  }

  /// 本机某个平台已安装（且启用）的插件音源。
  ///
  /// 顺序与 [getPluginSupportedSources] 一致（数据源在前），界面上的音源
  /// 下拉框直接用它。[includeLx] 为 false 时优先排除落雪格式插件（只解析
  /// 播放地址，没有作者 / 专辑详情），但整个平台只装了落雪插件时仍然返回。
  List<SourceInfo> installedSourcesForPlatform(
    String platform, {
    bool includeLx = true,
  }) {
    final baseId = SourceIdMapping.baseIdOf(platform);
    if (baseId.isEmpty) return const <SourceInfo>[];
    final all = [
      for (final source in getPluginSupportedSources())
        if (SourceIdMapping.samePlatform(
          SourceInfo.baseIdOf(source.id),
          baseId,
        ))
          source,
    ];
    if (includeLx || all.isEmpty) return all;
    final usable = [
      for (final source in all)
        if (!isLxFormatSource(source.id)) source,
    ];
    return usable.isEmpty ? all : usable;
  }

  /// 把「平台 id」落到本机实际使用的插件音源 id（`平台id@插件id`）。
  ///
  /// 收藏 / 歌单 / 关注歌手只存平台 id：插件 id 由「平台-作者-版本」推导，
  /// 换设备、重装插件都会变，存下来必然对不上。真正用哪个插件由本机决定：
  ///
  /// 1. [preferred] —— 用户在这台设备上手动选过的插件（本机还在才生效）；
  /// 2. 设置里给该平台指定的「优先音源」；
  /// 3. 能直接解析播放地址的插件 → 配了播放源的数据源 → 其它；
  /// 4. 兜底取第一个同平台插件。
  ///
  /// 本机一个同平台插件都没有时返回 null（界面提示「未安装」）。
  String? localSourceIdForPlatform(String platform, {String? preferred}) {
    final baseId = SourceIdMapping.baseIdOf(platform);
    if (baseId.isEmpty) return null;
    final candidates = installedSourcesForPlatform(baseId);
    if (candidates.isEmpty) return null;

    for (final candidate in [
      preferred?.trim() ?? '',
      _preferredSources[baseId]?.trim() ?? '',
    ]) {
      if (candidate.isEmpty) continue;
      final (_, pluginId) = splitSourceId(candidate);
      for (final source in candidates) {
        if (source.id == candidate) return source.id;
      }
      if (pluginId != null) {
        for (final source in candidates) {
          if (splitSourceId(source.id).$2 == pluginId) return source.id;
        }
      }
    }

    // 按优先级分桶（List.sort 不保证稳定，分桶能保住插件列表原顺序）。
    final buckets = <int, List<SourceInfo>>{};
    for (final source in candidates) {
      buckets.putIfAbsent(_localSourceRank(source), () => []).add(source);
    }
    for (final rank in const [0, 1, 2, 3]) {
      final list = buckets[rank];
      if (list != null && list.isNotEmpty) return list.first.id;
    }
    return candidates.first.id;
  }

  /// 默认解析时的优先级：能直接播放的插件 > 配了播放源的数据源 > 其它。
  int _localSourceRank(SourceInfo source) {
    final (_, pluginId) = splitSourceId(source.id);
    if (pluginId != null && isDataSourcePlugin(pluginId)) {
      return dataSourcePlaybackSourcesFor(pluginId).isEmpty ? 3 : 1;
    }
    return _pluginSourceCanResolveUrls(source.id) ? 0 : 2;
  }

  /// 已启用的插件音源 id 列表（`平台id@插件id`）。
  List<String> get pluginSourceIds =>
      getPluginSupportedSources().map((source) => source.id).toList();

  List<SourceInfo> getSearchSupportedSources() {
    final sources = <SourceInfo>[];
    final seenIds = <String>{};

    // 音源全部来自插件，各自成条（同名同平台也各显示一条）。
    for (final source in getPluginSupportedSources()) {
      if (seenIds.contains(source.id)) continue;
      // 插件要么能解析播放地址，要么能搜索，否则既搜不到也放不了。
      if (!_pluginSourceCanResolveUrls(source.id) &&
          !_pluginSourceSupportsSearch(source.id)) {
        continue;
      }
      seenIds.add(source.id);
      sources.add(source);
    }

    return sources;
  }

  /// 这个音源是不是落雪（LX）格式插件提供的。
  ///
  /// 落雪脚本只解析播放地址（`musicUrl` / `lyric` / `pic`），没有歌单与榜单，
  /// 多数连搜索都没有；列在音源切换列表里，用户选中后只能得到空结果。
  /// 界面上的切换按钮据此把它们过滤掉（播放地址仍然照常由这个插件解析）。
  ///
  /// 这里按 [getPluginSupportedSources] 的同一套顺序 / 去重规则反推 id 归属，
  /// 避免「同一个平台既有 MF 插件又有落雪插件时把两个都当成落雪」。
  bool isLxFormatSource(String sourceId) {
    if (sourceId.trim().isEmpty) return false;
    final plugins = _pluginService.enabledPlugins;
    final orderedPlugins = [
      ...plugins.where((host) => host.isDataSource),
      ...plugins.where((host) => !host.isDataSource),
    ];
    final seenIds = <String>{};
    for (final host in orderedPlugins) {
      final pluginId = _pluginService.getPluginIdForHost(host);
      for (final source in host.sources) {
        final baseId = SourceIdMapping.deriveId(source.name);
        if (!isPluginSourceEnabled(pluginId, baseId)) continue;
        final id = _uniqueSourceId(baseId, pluginId, seenIds);
        seenIds.add(id);
        if (id != sourceId) continue;
        // 数据源插件（只提供元数据、播放交给别的音源）不参与过滤：
        // 它的价值就是搜索 / 浏览，藏起来反而没法用。
        if (host.isDataSource) return false;
        // 安装时记下的格式 + 运行时识别（混淆脚本靠后者兜底）。
        if (host.isLxAdapter) return true;
        return pluginId != null && _pluginService.isLxPlugin(pluginId);
      }
    }
    return false;
  }

  /// 插件音源是否支持搜索。
  ///
  /// 变体 id（`wy@插件id`）只认对应插件提供的音源。
  bool _pluginSourceSupportsSearch(String sourceId) {
    final (baseId, pluginId) = splitSourceId(sourceId);
    for (final host in _pluginService.enabledPlugins) {
      final hostPluginId = _pluginService.getPluginIdForHost(host);
      if (pluginId != null && hostPluginId != pluginId) {
        continue;
      }
      final pluginSourceId = _getSourceIdForHost(host, baseId);
      if (pluginSourceId == null) continue;
      // 用户在插件管理页关掉的音源等同于不存在。
      if (!isPluginSourceEnabled(
        hostPluginId,
        _pluginSourceKey(host, pluginSourceId),
      )) {
        continue;
      }
      final actions = host.sourceActions[pluginSourceId] ?? const <String>[];
      if (actions
          .map((action) => action.toLowerCase())
          .any((action) => action == 'musicsearch' || action == 'search')) {
        return true;
      }
    }
    return false;
  }

  /// 插件音源是否能够解析播放链接（action 里带 musicUrl）。
  ///
  /// 落雪脚本通常只提供链接解析（没有搜索接口），这类插件接管平台后，
  /// 搜索只能由插件自己的搜索能力决定，播放地址由插件解析。
  bool _pluginSourceCanResolveUrls(String sourceId) {
    final (baseId, pluginId) = splitSourceId(sourceId);
    for (final host in _pluginService.enabledPlugins) {
      final hostPluginId = _pluginService.getPluginIdForHost(host);
      if (pluginId != null && hostPluginId != pluginId) {
        continue;
      }
      final pluginSourceId = _getSourceIdForHost(host, baseId);
      if (pluginSourceId == null) continue;
      // 用户在插件管理页关掉的音源不能再算「能解析播放地址」：
      // 数据源播放源的自动发现 / 手动列表过滤 / 收藏绑定都依赖这里，
      // 漏掉这一步会让被关闭的音源（如星海的酷我源）继续出现在播放源里。
      if (!isPluginSourceEnabled(
        hostPluginId,
        _pluginSourceKey(host, pluginSourceId),
      )) {
        continue;
      }
      final actions = host.sourceActions[pluginSourceId] ?? const <String>[];
      if (actions
          .map((action) => action.toLowerCase())
          .any((action) => action == 'musicurl')) {
        return true;
      }
    }
    return false;
  }

  /// 音质的用途：播放菜单与下载菜单用的是两套插件声明。
  ///
  /// 插件可以只声明 `qualitys`（播放），下载沿用同一份；也可以额外声明
  /// `downloadQualitys`，让下载菜单只列「真的能下」的档位。
  List<String> getSupportedQualitiesForSourceId(String sourceId) =>
      getQualitiesForSourceId(sourceId);

  /// 播放音质列表（音质切换菜单用）。
  List<String> getQualitiesForSourceId(
    String sourceId, {
    QualityUsage usage = QualityUsage.play,
  }) {
    final (baseId, _) = splitSourceId(sourceId);
    final declared = _declaredSourceFor(sourceId);
    if (declared != null) {
      final list = usage == QualityUsage.download
          ? declared.$2.downloadQualities
          : declared.$2.qualities;
      if (list.isNotEmpty) return list;
    }

    // 插件没有声明这个源的音质（老插件 / 只有 action 没有 source info）：
    // 回退到平台默认档位，保持旧行为。界面上会标注「音源未声明音质」，
    // 不会假装这是插件真实支持的档位。
    return _defaultQualities[baseId] ?? const ['128k', '320k', 'flac'];
  }

  /// 下载音质列表（下载菜单 / 下载音质校验用）。
  List<String> getDownloadQualitiesForSourceId(String sourceId) =>
      getQualitiesForSourceId(sourceId, usage: QualityUsage.download);

  /// 该音源当前是否真的声明了音质（用于界面标注「未声明」）。
  bool sourceDeclaresQualities(String sourceId) {
    final declared = _declaredSourceFor(sourceId);
    return declared != null && declared.$2.qualities.isNotEmpty;
  }

  /// 需要登录才能使用的档位（界面置灰用）。
  ///
  /// 返回空集合代表两种情况：插件没有登录门槛，或者已经确认登录。
  /// 只有**明确未登录 / 登录失效**的插件才返回非空集合——登录态未知时
  /// 不置灰（用户可能已填凭据，只是插件不支持检测）。
  Set<String> getLoginGatedQualities(
    String sourceId, {
    QualityUsage usage = QualityUsage.play,
  }) {
    final declared = _declaredSourceFor(sourceId);
    if (declared == null) return const {};
    final login = declared.$2.login;
    if (login == null || !login.required) return const {};
    final state = _loginStateForDeclared(declared.$1, sourceId);
    if (!state.isRejected) return const {};

    final all = usage == QualityUsage.download
        ? declared.$2.downloadQualities
        : declared.$2.qualities;
    return {
      for (final quality in all)
        if (!login.freeAllows(quality)) quality,
    };
  }

  /// 该音源声明的凭据（没有返回空列表）。
  List<SourceCredentialSpec> credentialsForSource(String sourceId) {
    final declared = _declaredSourceFor(sourceId);
    return declared?.$2.credentials ?? const [];
  }

  /// 该音源当前的登录态。
  SourceLoginState loginStateForSourceId(String sourceId) {
    final declared = _declaredSourceFor(sourceId);
    if (declared == null) return SourceLoginState.unknown;
    return _loginStateForDeclared(declared.$1, sourceId);
  }

  /// 该音源所属的插件 id（找不到返回 null）。
  String? pluginIdForSource(String sourceId) {
    final declared = _declaredSourceFor(sourceId);
    if (declared == null) return null;
    return _pluginService.getPluginIdForHost(declared.$1);
  }

  SourceLoginState _loginStateForDeclared(PluginHost host, String sourceId) {
    final pluginSourceId = _getSourceIdForHost(host, sourceId);
    if (pluginSourceId == null) return SourceLoginState.unknown;
    final pluginId = _pluginService.getPluginIdForHost(host);
    if (pluginId == null || pluginId.isEmpty) {
      return host.loginStateOf(pluginSourceId);
    }
    return _pluginService.loginStateOf(pluginId, pluginSourceId);
  }

  /// 找到 [sourceId] 对应的插件宿主与它声明的音源信息。
  ///
  /// 找不到（插件未安装 / 该源只是静态推断出来的）返回 null。
  (PluginHost, PluginSourceInfo)? _declaredSourceFor(String sourceId) {
    final (baseId, _) = splitSourceId(sourceId);
    if (baseId.isEmpty) return null;
    for (final host in _findPluginHostsForSource(sourceId)) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId == null) continue;
      // 优先按插件声明的键匹配，其次按展示名推导出的平台 id 匹配。
      for (final source in host.sources) {
        if ((source.id ?? '') == pluginSourceId) return (host, source);
      }
      for (final source in host.sources) {
        if (SourceIdMapping.deriveId(source.name) == baseId) {
          return (host, source);
        }
      }
    }
    return null;
  }

  static const Map<String, List<String>> _defaultQualities = {
    'wy': ['128k', '320k', 'flac', 'flac24bit', 'hires', 'atmos'],
    'tx': ['128k', '320k', 'flac', 'flac24bit', 'hires', 'atmos', 'master'],
    'kg': ['128k', '320k', 'flac', 'flac24bit', 'hires'],
    'kw': ['128k', '320k', 'flac', 'flac24bit', 'hires'],
    'mg': ['128k', '320k', 'flac', 'flac24bit', 'hires', 'atmos', 'master'],
  };

  /// 插件测试：返回指定插件宿主声明的音源与各源音质列表。
  ///
  /// 音源名规范化为平台 id（如"酷我音乐"→kw），未声明的源沿用插件
  /// 原名作为 id；插件未声明音质时回退到该平台的默认音质。
  List<PluginSourceSpec> getHostSourceSpecs(PluginHost host) {
    final specs = <PluginSourceSpec>[];
    final seenIds = <String>{};
    for (final source in host.sources) {
      final id = SourceIdMapping.deriveId(source.name);
      if (id.isEmpty || seenIds.contains(id)) continue;
      seenIds.add(id);
      final qualities = source.qualities.isNotEmpty
          ? source.qualities
          : (_defaultQualities[id] ?? const ['128k', '320k', 'flac']);
      specs.add(
        PluginSourceSpec(id: id, name: source.name, qualities: qualities),
      );
    }
    return specs;
  }

  /// 插件测试：优先通过指定插件宿主搜索。
  ///
  /// 与插件启用后的实际播放路径保持一致：插件自己的搜索结果携带完整
  /// LX 元数据（songmid/hash/songId 等），供后续 musicUrl 解析使用；
  /// 宿主不支持搜索或无结果时回退常规插件搜索。
  Future<List<Song>> searchViaHost(
    PluginHost host,
    String query, {
    required String sourceId,
    int limit = 15,
  }) async {
    if (query.isEmpty) return [];

    final effectiveSourceId = _canonicalSourceId(sourceId);
    final pluginSourceId = _getSourceIdForHost(host, effectiveSourceId);
    // Some LX sources expose a usable search method but omit `musicSearch`
    // from their source action metadata. Keep the method-level check as a
    // compatibility fallback; sources that truly do not support search simply
    // return an empty result and continue to the normal fallback path.
    final canTryPluginSearch =
        pluginSourceId != null &&
        (host.supportsSearch(pluginSourceId) || host.hasMethod('search'));
    if (canTryPluginSearch) {
      try {
        final resultJson = await host.search(
          pluginSourceId,
          query,
          limit: limit,
        );
        if (resultJson != null && resultJson.isNotEmpty) {
          final results = _parsePluginSearchResult(
            resultJson,
            effectiveSourceId,
          );
          if (results.isNotEmpty) return results;
        }
      } catch (e) {
        _log(() => '[MusicSourceManager] searchViaHost search失败: $e');
      }

      try {
        final resultJson = await host.searchWithHandler(
          pluginSourceId,
          query,
          limit: limit,
        );
        if (resultJson != null && resultJson.isNotEmpty) {
          final results = _parsePluginSearchResult(
            resultJson,
            effectiveSourceId,
          );
          if (results.isNotEmpty) return results;
        }
      } catch (e) {
        _log(
          () => '[MusicSourceManager] searchViaHost searchWithHandler失败: $e',
        );
      }
    }

    // 插件宿主没给出结果时，让同一个音源的其它宿主再试一次。
    return search(query, sourceId: effectiveSourceId, limit: limit);
  }

  PluginHost? _findPluginForSource(String sourceId) {
    final hosts = _findPluginHostsForSource(sourceId);
    return hosts.isEmpty ? null : hosts.first;
  }

  String _canonicalSourceId(String sourceId) {
    final normalized = sourceId.trim().toLowerCase();

    for (final entry in SourceIdMapping.aliases.entries) {
      if (entry.key.toLowerCase() == normalized || entry.value == normalized) {
        return entry.value;
      }
    }

    for (final host in _pluginService.enabledPlugins) {
      for (final pluginSourceId in host.sourceActions.keys) {
        final pluginId = pluginSourceId.trim().toLowerCase();
        if (pluginId == normalized) return pluginSourceId;
        if (SourceIdMapping.knownId(pluginSourceId) == normalized) {
          return normalized;
        }
      }
    }

    return sourceId;
  }

  /// 平台 id → 优先插件音源。
  ///
  /// 由播放控制器在设置变化时同步进来：解析裸平台 id 时优先使用用户指定
  /// 的插件音源，失败后再按原顺序尝试其它音源。
  Map<String, String> _preferredSources = const {};

  void setPreferredSources(Map<String, String> map) {
    _preferredSources = Map<String, String>.from(map);
  }

  /// 「隐藏B站会员专属歌曲」开关（默认开启）。
  ///
  /// 由设置页在启动加载 / 用户切换时同步进来：开启时插件音源返回的
  /// 会员专属歌曲（`isVipExclusive`，如 bilibili 充电专属）在解析搜索 /
  /// 详情 / 榜单结果时直接过滤掉。已收藏的歌单由收藏详情页按同一开关
  /// 过滤展示（歌曲仍保留在歌单数据里）。
  bool hideVipExclusiveSongs = true;

  /// 用户已安装、且能解析播放地址的插件音源（绑定切换 / 播放详情页的
  /// 手动音源列表都用它）。
  List<SourceInfo> playbackPluginSources() {
    return [
      for (final source in getPluginSupportedSources())
        if (_pluginSourceCanResolveUrls(source.id)) source,
    ];
  }

  // ---------------------------------------------------------------------
  // 数据源（只提供元数据、不解析播放地址的插件）
  // ---------------------------------------------------------------------

  /// 已启用且声明自己是「数据源」的插件 id。
  Set<String> get dataSourcePluginIds {
    final ids = <String>{};
    for (final host in _pluginService.enabledPlugins) {
      if (!host.isDataSource) continue;
      final pluginId = _pluginService.getPluginIdForHost(host);
      if (pluginId != null && pluginId.isNotEmpty) ids.add(pluginId);
    }
    return ids;
  }

  /// 插件是否是数据源。
  bool isDataSourcePlugin(String pluginId) {
    if (pluginId.isEmpty) return false;
    for (final host in _pluginService.enabledPlugins) {
      if (_pluginService.getPluginIdForHost(host) != pluginId) continue;
      return host.isDataSource;
    }
    return false;
  }

  /// 音源 id（`平台id@插件id`）是否由数据源插件提供。
  bool isDataSourceSource(String sourceId) {
    final (baseId, pluginId) = splitSourceId(sourceId.trim());
    if (baseId.isEmpty || pluginId == null) return false;
    return isDataSourcePlugin(pluginId);
  }

  /// 歌曲实际归属的数据源插件 id（不是数据源的歌返回 null）。
  ///
  /// 优先看歌曲级绑定（收藏 / 歌单记下的 `preferredSource`），再看音源本身。
  String? dataSourcePluginIdForSong(Song song) {
    final preferred = song.preferredSource?.trim() ?? '';
    if (preferred.isNotEmpty) {
      final (preferredBase, preferredPlugin) = splitSourceId(preferred);
      if (preferredPlugin != null && isDataSourcePlugin(preferredPlugin)) {
        return preferredPlugin;
      }
      // 插件卸载 / 重装会换 id：老歌曲记的还是旧数据源 id。找一个同平台、
      // 已经在用（配了播放源）的数据源插件顶上，否则这批老歌会直接放不了。
      if (preferredPlugin != null && !_isPluginIdLive(preferredPlugin)) {
        final replacement = _liveDataSourcePluginFor(preferredBase);
        if (replacement != null) return replacement;
      }
    }
    final source = song.source?.trim() ?? '';
    final (sourceBase, pluginId) = splitSourceId(source);
    if (pluginId != null && isDataSourcePlugin(pluginId)) return pluginId;
    if (pluginId != null &&
        sourceBase.isNotEmpty &&
        !_isPluginIdLive(pluginId)) {
      return _liveDataSourcePluginFor(sourceBase);
    }
    return null;
  }

  /// 歌曲实际生效的播放源 id（`平台id@插件id`）。
  ///
  /// * 数据源歌曲（元数据来自数据源插件）→ 该数据源播放源列表的**第一个**，
  ///   界面据此显示「这个源声明了哪些音质」。真正播放时若它失败会自动换到
  ///   下一个，届时音质列表由播放器按实际成功的源重算。
  /// * 非数据源歌曲 → null（音质直接看歌曲自己的 source）。
  String? effectivePlaybackSourceForSong(Song song) {
    final dataSourcePluginId = dataSourcePluginIdForSong(song);
    if (dataSourcePluginId == null) return null;
    final list = dataSourcePlaybackSourcesFor(dataSourcePluginId);
    return list.isEmpty ? null : list.first;
  }

  /// 同一平台上仍在用（并且配了播放源）的数据源插件。
  ///
  /// 只用于「歌曲里记着的数据源插件已经不在了」这种兜底场景。
  String? _liveDataSourcePluginFor(String baseId) {
    if (baseId.isEmpty) return null;
    for (final host in _pluginService.enabledPlugins) {
      if (!host.isDataSource) continue;
      final pluginId = _pluginService.getPluginIdForHost(host);
      if (pluginId == null || pluginId.isEmpty) continue;
      // 得支持这个平台，而且能解析地址（自动发现即可得出播放源）。
      if (_getSourceIdForHost(host, baseId) == null) continue;
      if (dataSourcePlaybackSourcesFor(pluginId).isEmpty) continue;
      return pluginId;
    }
    return null;
  }

  /// 数据源的展示名（用于「此 xxx数据源…」提示）。
  ///
  /// 插件名本身可能已经带「数据源」后缀，避免出现「xx数据源数据源」。
  String dataSourceDisplayName(String pluginId) {
    for (final host in _pluginService.enabledPlugins) {
      if (_pluginService.getPluginIdForHost(host) != pluginId) continue;
      final name = (host.pluginInfo?.name ?? '').trim();
      if (name.isEmpty) break;
      final stripped = name.endsWith('数据源')
          ? name.substring(0, name.length - 3).trim()
          : name;
      return stripped.isEmpty ? name : '$stripped数据源';
    }
    return '数据源';
  }

  /// 数据源 → **有序的**播放源列表（`平台id@插件id`）。
  ///
  /// 数据源只提供元数据，播放地址要由播放源解析。列表由「自动发现」得到，
  /// 用户在插件管理页拖动调整后覆盖自动顺序；靠前的优先使用，失败自动切换
  /// 到下一个（见 `resolveViaDataSource`）。
  Map<String, List<String>> _dataSourcePlaybackSources = const {};

  void setDataSourcePlaybackSources(Map<String, List<String>> map) {
    _dataSourcePlaybackSources = {
      for (final entry in map.entries)
        if (entry.key.trim().isNotEmpty && entry.value.isNotEmpty)
          entry.key.trim(): List<String>.from(entry.value),
    };
  }

  /// 用户手动排过的播放源列表（原样返回，不做存活过滤；界面排序时用）。
  List<String> configuredPlaybackSourcesFor(String pluginId) =>
      List<String>.from(_dataSourcePlaybackSources[pluginId] ?? const []);

  /// 某个数据源**实际生效**的播放源列表（已剔除卸载 / 停用的源）。
  ///
  /// 顺序：用户排过的顺序（过滤失效项）> 自动发现（按安装时间升序）。
  List<String> dataSourcePlaybackSourcesFor(String pluginId) {
    final configured = [
      for (final id in _dataSourcePlaybackSources[pluginId] ?? const <String>[])
        if (isAutoSwitchEligible(id)) id,
    ];
    if (configured.isNotEmpty) return configured;
    return autoDiscoverPlaybackSourcesFor(pluginId);
  }

  /// 某个数据源当前优先使用的播放源 id（未配置且自动发现为空时返回 null）。
  String? dataSourcePlaybackSource(String pluginId) {
    final list = dataSourcePlaybackSourcesFor(pluginId);
    return list.isEmpty ? null : list.first;
  }

  /// 自动发现：数据源支持的每个平台 × 已启用且能解析地址的播放源插件。
  ///
  /// 排序规则：插件安装时间升序（先装的排前面），同插件内按数据源平台顺序。
  /// 已卸载 / 已关闭 / 不支持该平台的插件不会出现在结果里。
  ///
  /// 格式上放行落雪（lx）与澜音（cr）：两者都导出按平台取址的 `musicUrl`，
  /// 澜音虽然自带搜索 / 歌单，也能只借用它的解析能力给数据源播放。
  /// MusicFree（mf）仍不参与，避免绕开用户选择的数据源。
  List<String> autoDiscoverPlaybackSourcesFor(String pluginId) {
    final platforms = _platformsOfDataSource(pluginId);
    if (platforms.isEmpty) return const [];

    final discovered = <({String sourceId, int order, DateTime installed})>[];
    var order = 0;
    for (final host in _pluginService.enabledPlugins) {
      if (host.isDataSource) continue;
      final hostPluginId = _pluginService.getPluginIdForHost(host);
      if (hostPluginId == null || hostPluginId.isEmpty) continue;
      if (!isPlaybackSourcePluginFormat(hostPluginId)) continue;
      final installed =
          _pluginService.installTimeOf(hostPluginId) ??
          DateTime.fromMillisecondsSinceEpoch(0);
      for (final baseId in platforms) {
        final pluginSourceId = _getSourceIdForHost(host, baseId);
        if (pluginSourceId == null) continue;
        final appId = _pluginSourceAppId(host, pluginSourceId);
        if (!_pluginSourceCanResolveUrls(appId)) continue;
        discovered.add((sourceId: appId, order: order++, installed: installed));
      }
    }

    discovered.sort((a, b) {
      final byTime = a.installed.compareTo(b.installed);
      return byTime != 0 ? byTime : a.order.compareTo(b.order);
    });
    return [for (final item in discovered) item.sourceId];
  }

  /// 这个格式的插件能不能当「数据源的播放源」（自动发现 + 自动换源）。
  ///
  /// 落雪（lx）是纯解析播放地址；澜音（cr）虽然自带搜索 / 歌单，但导出的是
  /// 同样的 `musicUrl(source, musicInfo, quality)` 契约，用户明确要求数据源
  /// 能借用它来播放，所以一并放行。MusicFree（mf）暂不放行。
  bool isPlaybackSourcePluginFormat(String pluginId) {
    final type = _pluginService.pluginTypeOf(pluginId);
    return type == 'lx' || type == 'cr';
  }

  /// 数据源插件声明的平台 id 集合。
  Set<String> _platformsOfDataSource(String pluginId) {
    for (final host in _pluginService.enabledPlugins) {
      if (_pluginService.getPluginIdForHost(host) != pluginId) continue;
      final result = <String>{};
      for (final source in host.sources) {
        final id = SourceIdMapping.deriveId(source.name);
        if (id.isNotEmpty) result.add(id);
      }
      for (final key in host.sourceActions.keys) {
        final id = SourceIdMapping.deriveId(key);
        if (id.isNotEmpty) result.add(id);
      }
      return result;
    }
    return const {};
  }

  /// 插件 id 是否还对得上一个已启用的插件（卸载 / 重装会换新 id）。
  bool isPluginAlive(String pluginId) => _isPluginIdLive(pluginId);

  /// 播放源是否还能用：插件活着，且这个源的 action 里有 musicUrl。
  bool isPlaybackSourceUsable(String sourceId) {
    final (baseId, pluginId) = splitSourceId(sourceId.trim());
    if (baseId.isEmpty || pluginId == null) return false;
    if (!_isPluginIdLive(pluginId)) return false;
    return _pluginSourceCanResolveUrls(sourceId);
  }

  /// 能不能进「数据源播放源列表」（自动发现 + 手动排序 + 自动换源）。
  ///
  /// 在 [isPlaybackSourceUsable] 之上多一条格式限制：放行落雪（lx）与
  /// 澜音（cr）。历史配置里混进来的 MusicFree 源会被它过滤掉，用户重排时
  /// 也会被剔出列表（见插件管理页的 `_reorderDataSourcePlaybackSources`）。
  bool isAutoSwitchEligible(String sourceId) {
    if (!isPlaybackSourceUsable(sourceId)) return false;
    final (_, pluginId) = splitSourceId(sourceId.trim());
    if (pluginId == null) return false;
    return isPlaybackSourcePluginFormat(pluginId);
  }

  /// 把一个音源 id 落成「能真正解析播放地址」的具体插件音源。
  ///
  /// 收藏歌曲 / 歌单 / 专辑 / 作者时用它记下「以后优先用哪个插件播放」：
  /// 搜索结果（尤其是聚合搜索）里的歌往往只带平台 id（`wy`），直接存进收藏
  /// 的话，以后播放只能临时靠「优先音源」或回退去猜，容易失败。
  ///
  /// * 数据源（只提供元数据）→ 原样返回，收藏继续绑定数据源插件；
  /// * 已经带插件（`平台id@插件id`）且插件仍可用 → 原样返回；
  /// * 否则先看该平台的「优先音源」，再取第一个能解析地址的插件；
  /// * 一个插件都没有 → 原样返回（播放时提示安装对应音源）。
  String concretePlaybackSource(
    String sourceId, {
    Map<String, String>? preferredSources,
  }) {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty || trimmed == 'local') return sourceId;
    final (baseId, pluginId) = splitSourceId(trimmed);
    if (baseId.isEmpty) return sourceId;
    // 数据源只提供元数据：不能改写成别的插件，否则收藏就丢了「数据源绑定」。
    if (pluginId != null && isDataSourcePlugin(pluginId)) return trimmed;
    // 已经指定了插件：插件还支持解析地址就保持不变。
    if (pluginId != null && _pluginSourceCanResolveUrls(trimmed)) {
      return trimmed;
    }

    final preferred =
        (preferredSources ?? _preferredSources)[baseId]?.trim() ?? '';
    if (preferred.isNotEmpty && _pluginSourceCanResolveUrls(preferred)) {
      return preferred;
    }

    for (final host in _findPluginHostsForSource(baseId)) {
      final pluginSourceId = _getSourceIdForHost(host, baseId);
      if (pluginSourceId == null) continue;
      final appId = _pluginSourceAppId(host, pluginSourceId);
      if (!_pluginSourceCanResolveUrls(appId)) continue;
      return appId;
    }
    // 没有可用插件：保留原 id，播放时会提示安装对应音源。
    return sourceId;
  }

  /// 专辑 / 作者详情该用哪个音源去查。
  ///
  /// 正常调用方传的是 `song.metadataSourceId`（歌曲原本归属：数据源插件，
  /// 非数据源歌曲就是它自己的插件）。只有在那个插件压根没实现
  /// `getAlbumInfo` / `getArtistWorks` 时才往下兜底——例如数据源歌曲的
  /// `metadataSource` 缺失（老队列数据）、或者歌曲本来就来自只解析地址的
  /// 落雪插件（拿它查详情就是「该音源没有提供专辑详情接口」）。
  ///
  /// 兜底顺序：同平台里「数据源优先 → 安装时间次之」的能查插件；
  /// 一个都没有就原样返回，让上层照旧报错。
  String collectionDetailSourceFor(String sourceId, {required bool forArtist}) {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty || trimmed == 'local') return trimmed;
    final (baseId, pluginId) = splitSourceId(trimmed);
    if (baseId.isEmpty) return trimmed;
    // 当前这个源就能查：别多此一举。
    if (pluginId != null && _hostSupportsCollectionDetail(trimmed, forArtist)) {
      return trimmed;
    }

    ({String id, int rank, DateTime installed})? best;
    for (final host in _pluginService.enabledPlugins) {
      final hostPluginId = _pluginService.getPluginIdForHost(host);
      if (hostPluginId == null || hostPluginId.isEmpty) continue;
      final pluginSourceId = _getSourceIdForHost(host, baseId);
      if (pluginSourceId == null) continue;
      final appId = _pluginSourceAppId(host, pluginSourceId);
      if (!_hostSupportsCollectionDetail(appId, forArtist)) continue;
      final candidate = (
        id: appId,
        // 数据源优先：歌曲元数据本来就是它给的，专辑 / 作者的 raw 结构一致。
        rank: host.isDataSource ? 0 : 1,
        installed:
            _pluginService.installTimeOf(hostPluginId) ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );
      final current = best;
      if (current == null ||
          candidate.rank < current.rank ||
          (candidate.rank == current.rank &&
              candidate.installed.isBefore(current.installed))) {
        best = candidate;
      }
    }
    return best?.id ?? trimmed;
  }

  /// 该音源背后的插件是否实现了专辑 / 作者详情接口。
  bool _hostSupportsCollectionDetail(String sourceId, bool forArtist) {
    for (final host in _findPluginHostsForSource(sourceId)) {
      return forArtist ? host.supportsArtistWorks : host.supportsAlbumInfo;
    }
    return false;
  }

  /// 这个插件 id 是否还对得上一个已启用的插件。
  ///
  /// 插件 id 是安装时间戳：卸载 / 重装（哪怕文件只改了名字）就会换一个新的，
  /// 老的 id 从此不存在。
  bool _isPluginIdLive(String pluginId) {
    if (pluginId.isEmpty) return false;
    for (final host in _pluginService.enabledPlugins) {
      if (_pluginService.getPluginIdForHost(host) == pluginId) return true;
    }
    return false;
  }

  /// 清理音源 id 里已经失效的插件后缀。
  ///
  /// 歌曲（尤其是收藏 / 播放队列里存下来的老歌）会记住 `平台id@插件id`，
  /// 插件卸载重装换了 id 之后，直接按这个 id 找插件会一个都找不到，
  /// 表现为「该音源不可用（插件未启用或已卸载）」。这里退回平台 id，
  /// 让解析走「任意可用插件」。
  String _liveSourceId(String sourceId) {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty) return trimmed;
    final (baseId, pluginId) = splitSourceId(trimmed);
    if (pluginId == null || baseId.isEmpty) return trimmed;
    return _isPluginIdLive(pluginId) ? trimmed : baseId;
  }

  /// 解析播放地址时使用的 host 顺序：优先插件排在最前面。
  ///
  /// 优先级（从高到低）：
  /// 1. [preferredPlugin] ——「这首歌自己记住的插件」（收藏时记下的绑定）；
  /// 2. 设置里每个平台的「优先音源」。
  ///
  /// 只影响「取播放地址」，不影响搜索结果的顺序。
  List<PluginHost> _orderedHostsForSource(
    String sourceId, {
    String? preferredPlugin,
  }) {
    final hosts = _findPluginHostsForSource(sourceId);
    if (hosts.length <= 1) return hosts;
    final (baseId, pluginId) = splitSourceId(sourceId);
    // 已经指定了具体插件（`平台id@插件id`）时不需要再排序。
    if (pluginId != null) return hosts;

    String? preferred;
    for (final candidate in [
      preferredPlugin?.trim() ?? '',
      _preferredSources[baseId] ?? '',
    ]) {
      if (candidate.isNotEmpty) {
        preferred = candidate;
        break;
      }
    }
    if (preferred == null) return hosts;
    final (preferredBase, preferredPluginId) = splitSourceId(preferred);

    bool matches(PluginHost host) {
      final hostPluginId = _pluginService.getPluginIdForHost(host);
      if (preferredPluginId != null) return hostPluginId == preferredPluginId;
      return _getSourceIdForHost(host, preferredBase) != null;
    }

    final preferredHosts = hosts.where(matches).toList(growable: false);
    if (preferredHosts.isEmpty) return hosts;
    return <PluginHost>[
      ...preferredHosts,
      ...hosts.where((host) => !matches(host)),
    ];
  }

  List<PluginHost> _findPluginHostsForSource(String sourceId) {
    final (baseId, pluginId) = splitSourceId(sourceId);
    final hosts = <PluginHost>[];
    for (final host in _pluginService.enabledPlugins) {
      // 指定了插件（同名同平台的变体）时只使用该插件提供的音源。
      final hostPluginId = _pluginService.getPluginIdForHost(host);
      if (pluginId != null && hostPluginId != pluginId) {
        continue;
      }
      final pluginSourceId = _getSourceIdForHost(host, baseId);
      if (pluginSourceId == null) continue;
      // 用户在插件管理页关掉的音源不再参与解析。
      final sourceKey = _pluginSourceKey(host, pluginSourceId);
      if (!isPluginSourceEnabled(hostPluginId, sourceKey)) {
        continue;
      }
      hosts.add(host);
    }
    // 存下来的音源 id 带着**另一台设备**的插件 id（同步过来的收藏 / 歌单 /
    // 关注记录），或者本机插件卸载重装换了 id：按插件找必然一个都没有。
    // 这里退回平台 id，让解析落到本机装的同平台插件上——「插件本机解析」。
    if (hosts.isEmpty && pluginId != null && baseId != sourceId.trim()) {
      return _findPluginHostsForSource(baseId);
    }
    return hosts;
  }

  /// 插件音源开关使用的键。
  ///
  /// 统一按音源的展示名推导（与 [getPluginSupportedSources] 一致），
  /// 这样插件管理页的开关与运行时解析用的是同一个键。
  String _pluginSourceKey(PluginHost host, String pluginSourceId) {
    for (final source in host.sources) {
      if (source.id == pluginSourceId) {
        return SourceIdMapping.deriveId(source.name);
      }
    }
    return SourceIdMapping.deriveId(pluginSourceId);
  }

  String? _getSourceIdForHost(PluginHost host, String sourceId) {
    // 变体 id（'wy@插件id'）按平台部分匹配。
    final (baseId, _) = splitSourceId(sourceId);
    _log(() => '[MusicSourceManager] _getSourceIdForHost: 查找 sourceId=$baseId');
    _log(
      () =>
          '[MusicSourceManager] sourceActions keys: ${host.sourceActions.keys.toList()}',
    );

    if (host.sourceActions.containsKey(baseId)) {
      _log(() => '[MusicSourceManager] 直接匹配: $baseId');
      return baseId;
    }

    for (final entry in host.sourceActions.entries) {
      final pluginSourceId = entry.key;
      final knownId = SourceIdMapping.knownId(pluginSourceId);
      if (knownId == baseId) {
        _log(() => '[MusicSourceManager] 通过名称映射匹配: $pluginSourceId -> $baseId');
        return pluginSourceId;
      }

      final normalizedName = pluginSourceId.toLowerCase().replaceAll(
        RegExp(r'[^a-z0-9]'),
        '',
      );
      if (normalizedName == baseId) {
        _log(
          () =>
              '[MusicSourceManager] 通过规范化匹配: $pluginSourceId -> $normalizedName',
        );
        return pluginSourceId;
      }
    }

    for (final source in host.sources) {
      final knownId = SourceIdMapping.knownId(source.name);
      if (knownId == baseId) {
        _log(
          () => '[MusicSourceManager] 通过sources匹配: ${source.name} -> $baseId',
        );
        return baseId;
      }
    }

    _log(() => '[MusicSourceManager] 未找到匹配');
    return null;
  }

  /// 拆分音源 id：'平台id' / '平台id@插件id'。
  ///
  /// 同名同平台（不同作者）的插件会得到带插件 id 的变体 id，
  /// 这样它们可以同时出现在音源列表里并被分别选中。
  static (String baseId, String? pluginId) splitSourceId(String sourceId) {
    return SourceIdMapping.split(sourceId);
  }

  String _resolvePluginSourceId(String sourceId) {
    return sourceId;
  }

  Future<List<Song>> search(
    String query, {
    String sourceId = 'wy',
    int page = 1,
    int limit = 30,
  }) async {
    return (await searchPage(
      query,
      sourceId: sourceId,
      page: page,
      limit: limit,
    )).items;
  }

  Future<PageResult<Song>> searchPage(
    String query, {
    String sourceId = 'wy',
    int page = 1,
    int limit = 30,
  }) async {
    if (query.isEmpty) return const PageResult(total: 0, isEnd: true);

    // 记录最后一次失败原因：全部音源都失败时抛给上层，
    // 让「加载下一页」能区分「确实没有更多」和「这次请求失败了」。
    Object? lastError;

    final effectiveSourceId = _canonicalSourceId(sourceId);
    final cacheKey = '$effectiveSourceId:$query:$page:$limit';
    final cached = _searchPageCache[cacheKey];
    if (cached != null && cached.isValid) return cached.data;

    final hosts = _findPluginHostsForSource(effectiveSourceId);
    for (final host in hosts) {
      final pluginSourceId = _getSourceIdForHost(host, effectiveSourceId);
      if (pluginSourceId != null) {
        final resolvedSourceId = _resolvePluginSourceId(pluginSourceId);

        if (host.supportsSearch(resolvedSourceId)) {
          try {
            _log(
              () =>
                  '[MusicSourceManager] 尝试插件搜索: source=$sourceId, query=$query',
            );
            final resultJson = await host.search(
              resolvedSourceId,
              query,
              page: page,
              limit: limit,
            );
            if (resultJson != null && resultJson.isNotEmpty) {
              final results = _parsePluginSearchPage(
                resultJson,
                effectiveSourceId,
              );
              if (results != null) {
                _searchPageCache[cacheKey] = _CacheEntry(
                  results,
                  _searchResultsTTL,
                );
                return results;
              }
            }
          } catch (e) {
            _log(
              () =>
                  '[MusicSourceManager] Plugin search failed for $sourceId: $e',
            );
            lastError = e;
          }

          try {
            final resultJson = await host.searchWithHandler(
              resolvedSourceId,
              query,
              page: page,
              limit: limit,
            );
            if (resultJson != null && resultJson.isNotEmpty) {
              final results = _parsePluginSearchPage(
                resultJson,
                effectiveSourceId,
              );
              if (results != null) {
                _searchPageCache[cacheKey] = _CacheEntry(
                  results,
                  _searchResultsTTL,
                );
                return results;
              }
            }
          } catch (e) {
            _log(
              () =>
                  '[MusicSourceManager] Plugin searchWithHandler failed for $sourceId: $e',
            );
            lastError = e;
          }
        }
      }
    }

    if (lastError != null) {
      // 有音源尝试过但都失败了：抛出真实原因，界面据此显示「加载失败 + 重试」。
      throw lastError;
    }
    _log(() => '[MusicSourceManager] 没有找到可用的搜索源: $sourceId');
    return const PageResult();
  }

  PageResult<Song>? _parsePluginSearchPage(String raw, String sourceId) {
    final decoded = _decodePluginPage(raw);
    final total = _pluginTotalOf(decoded);
    final isEnd = decoded is Map && decoded['isEnd'] is bool
        ? decoded['isEnd'] as bool
        : null;
    final items = _parsePluginSearchResult(raw, sourceId);
    if (items.isEmpty && total != 0 && isEnd != true) return null;
    return PageResult(items: items, total: total, isEnd: isEnd);
  }

  static int? _nonNegativeInt(dynamic value) {
    if (value is num &&
        value.isFinite &&
        value >= 0 &&
        value == value.truncateToDouble()) {
      return value.toInt();
    }
    return null;
  }

  static int? _pluginTotalOf(dynamic decoded) =>
      decoded is Map ? _nonNegativeInt(decoded['total']) : null;

  static dynamic _decodePluginPage(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      throw const FormatException('音源返回了空数据，请稍后重试');
    }
    var decoded = jsonDecode(raw);
    if (decoded is String) decoded = jsonDecode(decoded);
    if (decoded is! Map && decoded is! List) {
      throw const FormatException('音源返回结构不是列表或对象');
    }
    if (decoded is Map) {
      final error = decoded['error'];
      if (error != null && error != false && '$error'.trim().isNotEmpty) {
        throw Exception('$error');
      }
    }
    return decoded;
  }

  Future<Map<String, List<Song>>> aggregateSearch(
    String query, {
    List<String>? sourceIds,
    int page = 1,
    int limit = 20,
  }) async {
    if (query.isEmpty) return {};

    final ids =
        sourceIds ?? getSearchSupportedSources().map((s) => s.id).toList();
    final cacheKey = 'all:${ids.join(",")}:$query:$page:$limit';
    final cached = _searchResultsCache[cacheKey];
    if (cached != null && cached.isValid) {
      _log(() => '[MusicSourceManager] 搜索结果缓存命中: $cacheKey');
      return cached.data;
    }

    final requestId = ++_searchRequestId;

    final results = <String, List<Song>>{};
    final remainingIds = List<String>.from(ids);
    final sourceOrder = ['wy', 'kg', 'tx', 'kw', 'mg'];
    remainingIds.sort((a, b) {
      final ai = sourceOrder.indexOf(a);
      final bi = sourceOrder.indexOf(b);
      if (ai == -1 && bi == -1) return 0;
      if (ai == -1) return 1;
      if (bi == -1) return -1;
      return ai.compareTo(bi);
    });

    while (remainingIds.isNotEmpty) {
      if (requestId != _searchRequestId) {
        _log(() => '[MusicSourceManager] 搜索查询已变更，取消聚合搜索');
        return results;
      }

      final batch = remainingIds.take(_maxConcurrentSources).toList();
      remainingIds.removeRange(0, batch.length);

      final futures = batch.map((id) async {
        try {
          final songs = await search(
            query,
            sourceId: id,
            page: page,
            limit: limit,
          ).timeout(_perSourceTimeout);
          if (requestId == _searchRequestId) {
            results[id] = songs;
          }
        } catch (e) {
          _log(() => '[MusicSourceManager] 聚合搜索超时或失败: $id, $e');
          if (requestId == _searchRequestId) {
            results[id] = [];
          }
        }
      });

      await Future.wait(futures);
    }

    _searchResultsCache[cacheKey] = _CacheEntry(results, _searchResultsTTL);
    return results;
  }

  Future<List<String>> getSearchSuggestions(
    String query, {
    String sourceId = 'wy',
  }) async {
    if (query.isEmpty) return [];

    final cacheKey = '$sourceId:$query';
    final cached = _searchSuggestionsCache[cacheKey];
    if (cached != null && cached.isValid) {
      _log(() => '[MusicSourceManager] 搜索建议缓存命中: $cacheKey');
      return cached.data;
    }

    final requestId = ++_suggestRequestId;

    final result = await _getSearchSuggestionsInternal(
      query,
      sourceId: sourceId,
      requestId: requestId,
    );
    _searchSuggestionsCache[cacheKey] = _CacheEntry(
      result,
      _searchSuggestionsTTL,
    );
    return result;
  }

  Future<List<String>> _getSearchSuggestionsInternal(
    String query, {
    String sourceId = 'wy',
    int requestId = 0,
  }) async {
    if (sourceId == 'all') {
      final suggestions = <String>[];
      final seen = <String>{};

      void addSuggestion(String item) {
        final normalized = item.trim();
        if (normalized.isEmpty || seen.contains(normalized)) return;
        seen.add(normalized);
        suggestions.add(normalized);
      }

      final sources = getSearchSupportedSources()
          .where((s) => s.id != 'all')
          .toList();
      final futures = sources.map((source) async {
        if (requestId != _suggestRequestId) return;
        try {
          final sourceSuggestions = await _getSearchSuggestionsForSource(
            query,
            sourceId: source.id,
          );
          if (requestId != _suggestRequestId) return;
          for (final item in sourceSuggestions) {
            addSuggestion(item);
            if (suggestions.length >= 10) return;
          }
        } catch (_) {}
      });

      await Future.wait(futures);

      if (suggestions.isEmpty && requestId == _suggestRequestId) {
        try {
          final aggregated = await aggregateSearch(query, limit: 5);
          for (final songs in aggregated.values) {
            for (final song in songs) {
              addSuggestion('${song.title} - ${song.artist}');
              if (suggestions.length >= 10) break;
            }
            if (suggestions.length >= 10) break;
          }
        } catch (_) {}
      }

      return suggestions;
    }

    return _getSearchSuggestionsForSource(query, sourceId: sourceId);
  }

  Future<List<String>> _getSearchSuggestionsForSource(
    String query, {
    String sourceId = 'wy',
  }) async {
    final effectiveSourceId = _canonicalSourceId(sourceId);
    final hosts = _findPluginHostsForSource(effectiveSourceId);
    for (final host in hosts) {
      final pluginSourceId =
          _getSourceIdForHost(host, effectiveSourceId) ?? effectiveSourceId;
      try {
        final hasMethod = host.hasMethod('search');
        if (hasMethod) {
          final result = await host.search(
            pluginSourceId,
            query,
            page: 1,
            limit: 8,
          );
          if (result != null) {
            final songs = _parsePluginSearchResult(result, effectiveSourceId);
            final suggestions = songs
                .map((s) => '${s.title} - ${s.artist}')
                .where((s) => s.trim().isNotEmpty)
                .toList();
            if (suggestions.isNotEmpty) return suggestions;
          }
        }
      } catch (_) {}

      try {
        final result = await host.searchWithHandler(
          pluginSourceId,
          query,
          page: 1,
          limit: 8,
        );
        if (result != null && result.isNotEmpty) {
          final songs = _parsePluginSearchResult(result, effectiveSourceId);
          final suggestions = songs
              .map((s) => '${s.title} - ${s.artist}')
              .where((s) => s.trim().isNotEmpty)
              .toList();
          if (suggestions.isNotEmpty) return suggestions;
        }
      } catch (_) {}
    }

    // 插件没有独立联想接口时，用普通搜索的前几条结果当联想。
    try {
      final songs = await search(
        query,
        sourceId: effectiveSourceId,
        page: 1,
        limit: 8,
      );
      final suggestions = songs
          .map((s) => '${s.title} - ${s.artist}')
          .where((s) => s.trim().isNotEmpty)
          .toList();
      if (suggestions.isNotEmpty) return suggestions;
    } catch (_) {}

    return [];
  }

  Future<List<String>> getHotSearchTags({String sourceId = 'wy'}) async {
    final effective = _canonicalSourceId(sourceId);
    final host = _findPluginForSource(effective);
    if (host == null) return const <String>[];
    try {
      final raw = await host.getHotSearchTags();
      final tags = _pluginHotSearchTags(raw);
      if (tags.isNotEmpty) return tags;
    } catch (e) {
      _log(() => '[MusicSourceManager] 插件热门搜索获取失败 source=$sourceId: $e');
    }
    return const <String>[];
  }

  /// 解析插件返回的热门搜索词。
  ///
  /// 兼容 `["晴天", ...]`、`[{name:"晴天"}]`、`{tags:[...]}` 三种写法。
  List<String> _pluginHotSearchTags(String? raw) {
    final decoded = _decodePluginJson(raw);
    final list = decoded is List
        ? decoded
        : (decoded is Map
              ? (decoded['tags'] ?? decoded['data'] ?? decoded['list'])
              : null);
    if (list is! List) return const <String>[];
    final tags = <String>[];
    for (final item in list) {
      String? text;
      if (item is String) {
        text = _nonEmptyText(item);
      } else if (item is Map) {
        text = _nonEmptyText(
          item['name'] ?? item['keyword'] ?? item['query'] ?? item['word'],
        );
      }
      if (text == null) continue;
      if (tags.contains(text)) continue;
      tags.add(text);
      if (tags.length >= 12) break;
    }
    return tags;
  }

  List<Song> _parsePluginSearchResult(String resultJson, String sourceId) {
    // 变体 id（'wy@插件id'）只用于路由到具体插件，歌曲的 source 仍记平台 id，
    // 这样播放 / 歌词等逻辑依旧按平台处理。
    final (baseSourceId, _) = splitSourceId(sourceId);
    try {
      var decoded = jsonDecode(resultJson);

      if (decoded is String) {
        try {
          decoded = jsonDecode(decoded);
        } catch (_) {}
      }

      List<dynamic> findItems(dynamic value, int depth) {
        if (depth > 4 || value == null) return const [];
        if (value is String) {
          try {
            return findItems(jsonDecode(value), depth + 1);
          } catch (_) {
            return const [];
          }
        }
        if (value is List) return value;
        if (value is! Map) return const [];

        // Different LX/CeruMusic adapters wrap the same list under different
        // names. Read the common envelopes before treating the result as
        // unsupported. `list` remains first because it is the canonical form.
        for (final key in const [
          'list',
          'songs',
          'items',
          'records',
          'data',
          'result',
          'body',
        ]) {
          final nested = findItems(value[key], depth + 1);
          if (nested.isNotEmpty) return nested;
        }
        return const [];
      }

      final items = findItems(decoded, 0)
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
      if (items.isNotEmpty) {
        // 变体 id（插件音源）记到 preferredSource：播放时优先用「歌曲来源的
        // 那个插件」解析——没有这层绑定的话，多平台插件（或播放页手动选的
        // 音源）会把这些歌曲劫走，表现为「插件-酷我歌单的歌用插件-qq 播放」。
        // source 仍记平台 id，跨插件兜底 / 歌词等逻辑保持原样。
        final boundPlugin = sourceId.contains('@') ? sourceId : null;
        final songs = items.map((item) {
          final song = _musicInfoToSong(item, baseSourceId);
          return boundPlugin == null
              ? song
              : song.copyWith(preferredSource: boundPlugin);
        }).toList();
        // 「隐藏B站会员专属歌曲」开启时，插件列表里的会员专属歌曲直接过滤
        // （搜索 / 专辑 / 作者 / 榜单详情都走这里；已收藏的歌单由收藏详情页
        // 按同一开关过滤展示）。
        //
        // 这个开关**只针对 B 站**：QQ / 网易 / 酷我 / 酷狗 的会员歌曲用的是
        // `SongAccess` 标签（能试听、换音源也可能放得出来），不该被它吃掉。
        if (hideVipExclusiveSongs) {
          return songs
              .where((song) => !(song.isVipExclusive && song.isBilibiliSource))
              .toList();
        }
        return songs;
      }

      _log(() => '[MusicSourceManager] 无法识别的搜索结果格式: ${decoded.runtimeType}');
      return [];
    } catch (e) {
      _log(
        () => '[MusicSourceManager] Failed to parse plugin search result: $e',
      );
      return [];
    }
  }

  /// 从展平的插件 musicItem 里取专辑 id。
  ///
  /// 优先读顶层字段；拿不到再翻 `extra.musicItem`（适配器把插件原始
  /// musicItem 原样放在这里）。酷狗等插件的搜索结果带 albumId，
  /// 「取歌曲发行年份」就靠它查专辑详情，丢了就永远拿不到年份。
  static String? _albumIdOf(Map<String, dynamic> info) {
    String? pick(dynamic value) {
      if (value == null) return null;
      final text = value.toString().trim();
      return text.isEmpty ? null : text;
    }

    final direct = pick(info['albumId']) ?? pick(info['albumid']);
    if (direct != null) return direct;
    final extra = info['extra'];
    if (extra is Map) {
      final item = extra['musicItem'];
      if (item is Map) {
        return pick(item['albumId']) ?? pick(item['albumid']);
      }
    }
    return null;
  }

  Song _musicInfoToSong(Map<String, dynamic> info, String sourceId) {
    String? songId;
    final pluginSongId = info['songId'] ?? info['songid'];
    if (info['songmid'] != null) {
      songId = info['songmid'].toString();
    } else if (info['hash'] != null) {
      songId = info['hash'].toString();
    } else if (info['id'] != null) {
      songId = info['id'].toString();
    } else if (info['songId'] != null) {
      songId = info['songId'].toString();
    }

    String? artist;
    if (info['singer'] != null) {
      artist = info['singer'].toString();
    } else if (info['artist'] != null) {
      if (info['artist'] is List) {
        artist = (info['artist'] as List).map((e) => e.toString()).join('/');
      } else {
        artist = info['artist'].toString();
      }
    } else if (info['artists'] != null) {
      if (info['artists'] is List) {
        artist = (info['artists'] as List)
            .map((e) {
              if (e is Map) return e['name']?.toString() ?? e.toString();
              return e.toString();
            })
            .join('/');
      } else {
        artist = info['artists'].toString();
      }
    }

    String? album;
    if (info['albumName'] != null) {
      album = info['albumName'].toString();
    } else if (info['album'] != null) {
      if (info['album'] is Map) {
        album = info['album']['name']?.toString();
      } else {
        album = info['album'].toString();
      }
    } else if (info['album_name'] != null) {
      album = info['album_name'].toString();
    }

    String? coverUrl;
    // MusicFree 适配器总会输出 artwork / picUrl / img 等字段（插件没给
    // 封面时是**空字符串**而不是缺失），必须按「非空文本」取值，后面的
    // 兜底分支（酷我 songmid 封面直链等）才有机会生效——否则酷我插件的
    // 歌曲会封面为空，列表首次进入靠逐首 getPic 兜底（慢 / 易被风控），
    // 播放页则完全不显示封面。
    for (final key in const [
      'artwork',
      'picUrl',
      'pic',
      'cover',
      'img',
      'albumImg',
    ]) {
      coverUrl = _nonEmptyText(info[key]);
      if (coverUrl != null) break;
    }
    if (coverUrl == null && info['album'] != null && info['album'] is Map) {
      final album = info['album'] as Map;
      coverUrl =
          _nonEmptyText(album['picUrl']) ??
          _nonEmptyText(album['pic']) ??
          _nonEmptyText(album['artwork']);
    }
    if (coverUrl == null && info['al'] != null && info['al'] is Map) {
      final al = info['al'] as Map;
      coverUrl = _nonEmptyText(al['picUrl']) ?? _nonEmptyText(al['artwork']);
    }
    if (coverUrl == null && info['pic_id'] != null) {
      final picId = info['pic_id'].toString();
      if (sourceId == 'wy') {
        coverUrl = 'https://p3.music.126.net/$picId/${picId}_300x300.jpg';
      }
    }
    if (coverUrl == null && info['img3'] != null) {
      coverUrl = info['img3'].toString();
      if (!coverUrl.startsWith('http')) {
        coverUrl = 'http://d.musicapp.migu.cn$coverUrl';
      }
    }
    if (coverUrl == null && info['img2'] != null) {
      coverUrl = info['img2'].toString();
      if (!coverUrl.startsWith('http')) {
        coverUrl = 'http://d.musicapp.migu.cn$coverUrl';
      }
    }
    if (coverUrl == null && info['img1'] != null) {
      coverUrl = info['img1'].toString();
      if (!coverUrl.startsWith('http')) {
        coverUrl = 'http://d.musicapp.migu.cn$coverUrl';
      }
    }
    // 没有 artwork 时保持 coverUrl 为空，交给插件 getPic 去取图。

    String? title;
    if (info['name'] != null) {
      title = info['name'].toString();
    } else if (info['songname'] != null) {
      title = info['songname'].toString();
    } else if (info['title'] != null) {
      title = info['title'].toString();
    } else if (info['songName'] != null) {
      title = info['songName'].toString();
    }

    final lxMeta = Map<String, dynamic>.from(info);
    lxMeta.addAll({
      'songmid': info['songmid']?.toString() ?? songId,
      'songId': pluginSongId,
      'songid': pluginSongId,
      'hash': info['hash']?.toString(),
      'albumName': album ?? '',
      'albumId': _albumIdOf(info),
      'img': coverUrl,
      'name': title ?? '',
      'singer': artist ?? '',
      'source': sourceId,
    });

    return Song(
      id: songId ?? '${DateTime.now().millisecondsSinceEpoch}',
      title: title ?? '未知歌曲',
      artist: artist ?? '未知艺术家',
      album: album ?? '',
      coverUrl: coverUrl,
      source: sourceId,
      lyricUrl: sourceId == 'tx' ? pluginSongId?.toString() : null,
      duration: info['duration'] != null
          ? _parseDurationSeconds(info['duration'])
          : 0,
      hash: info['hash']?.toString(),
      year: parseSongYear(
        info['year'] ?? info['publishTime'] ?? info['pubtime'],
      ),
      lx: lxMeta,
      isVipExclusive: info['vipExclusive'] == true,
      partsCount: info['parts'] is num ? (info['parts'] as num).toInt() : 0,
      // 付费 / 版权状态：数据源插件（QQ、网易、酷我、酷狗）用 `access` 声明，
      // 只在列表里显示标签，不参与过滤。
      access: SongAccess.fromRaw(
        (info['access'] ?? info['vipType'])?.toString(),
      ),
    );
  }

  int _parseDurationSeconds(dynamic value) {
    if (value == null) return 0;
    if (value is num) return value.round();
    final text = value.toString();
    final direct = int.tryParse(text);
    if (direct != null) return direct;
    final parts = text.split(':').map((e) => int.tryParse(e) ?? 0).toList();
    if (parts.length == 2) return parts[0] * 60 + parts[1];
    if (parts.length == 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
    return 0;
  }

  Future<List<Song>> resolveSongUrls(List<Song> songs) async {
    // Remote LX URLs are short-lived and some plugins use one JS request
    // context. Keep explicit eager resolution sequential; normal playback
    // resolves only the current song.
    final resolved = <Song>[];
    for (final song in songs) {
      if (song.source == null ||
          song.source == 'local' ||
          song.sourceUrl != null) {
        resolved.add(song);
        continue;
      }

      try {
        final result = await getMusicUrlResult(song);
        resolved.add(
          result == null
              ? song.copyWith(sourceUrl: '')
              : _applyMusicUrlResult(song, result),
        );
      } catch (_) {
        resolved.add(song.copyWith(sourceUrl: ''));
      }
    }
    return resolved;
  }

  Future<Song> resolveSingleSongUrl(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
    void Function(String message)? onResolveError,
  }) async {
    if (song.source == null || song.source == 'local') return song;
    final result = await getMusicUrlResult(
      song,
      quality: quality,
      excludedUrls: excludedUrls,
      onResolveError: onResolveError,
    );
    if (result != null && result.url.isNotEmpty) {
      return _applyMusicUrlResult(song, result, requestedQuality: quality);
    }
    return song;
  }

  Song _applyMusicUrlResult(
    Song song,
    PluginMusicUrlResult result, {
    String? requestedQuality,
  }) {
    final quality = result.quality.isEmpty ? requestedQuality : result.quality;
    return song.copyWith(
      sourceUrl: result.url,
      sourceHeaders: result.headers.isEmpty ? null : result.headers,
      sourceQuality: quality,
      clearSourceHeaders: result.headers.isEmpty,
      clearSourceQuality: quality == null || quality.isEmpty,
    );
  }

  Future<List<String>> getMusicUrlCandidates(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
  }) async {
    final results = await getMusicUrlResultCandidates(
      song,
      quality: quality,
      excludedUrls: excludedUrls,
    );
    return results.map((result) => result.url).toList();
  }

  /// 解析一首歌在指定音质下的播放链接候选（与真实播放完全一致的路径）。
  ///
  /// 播放链接由插件解析。
  /// [pluginHosts] 供插件测试传入被测宿主（隔离或共享），缺省时使用当前
  /// 已启用的插件宿主，保证测试结果与实际播放一致。
  ///
  /// [allowQualityDowngrade]：插件返回的音质低于请求音质时是否接受。
  ///
  /// * `false`（默认，插件测试 / 下载用）：视为失败，抛「音质不匹配」，
  ///   这样测试报告和下载记录里的音质才是真的；
  /// * `true`（播放用）：接受服务器实际给的音质，返回值里的 `quality` 就是
  ///   **实际音质**，由播放器同步到界面（自动降级，见 `PlaybackController`）。
  Future<List<PluginMusicUrlResult>> getMusicUrlResultCandidates(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
    List<PluginHost>? pluginHosts,
    void Function(String message)? onResolveError,
    bool allowMultiHost = false,
    bool allowQualityDowngrade = false,
  }) async {
    // 插件重装后 id 会变：歌曲里存的旧插件 id 直接丢掉，退回平台 id，
    // 否则会被判成「该音源不可用（插件未启用或已卸载）」。
    final sourceId = _liveSourceId(song.source ?? '');
    if (sourceId.isEmpty) return const <PluginMusicUrlResult>[];

    // 数据源（只提供元数据）的歌曲：播放地址交给用户为它指定的播放源解析。
    final dataSourcePluginId = dataSourcePluginIdForSong(song);
    if (dataSourcePluginId != null) {
      return _resolveViaDataSourcePlayback(
        song,
        dataSourcePluginId: dataSourcePluginId,
        quality: quality,
        excludedUrls: excludedUrls,
        onResolveError: onResolveError,
        allowQualityDowngrade: allowQualityDowngrade,
      );
    }

    final musicInfo = _buildPluginMusicInfo(song, sourceId);
    final results = <PluginMusicUrlResult>[];

    // An enabled LX plugin is the authoritative resolver because it receives
    // the provider-specific song metadata and requested quality. In
    // particular, Kuwo's legacy endpoint can return HTTP 200 for its
    // free-listening permission prompt instead of the requested song.
    //
    // 数据源插件没有 musicUrl，取地址时必须排除：否则会拿「musicUrl 不是函数」
    // 这类无关错误盖掉真正的原因（只装了数据源时尤其明显）。
    // 自动换源只属于数据源：非数据源歌曲只用「歌曲绑定的那个插件」，
    // 不再按平台把同平台的其它插件依次试一遍（结果不可预期）。
    //
    // 唯一保留的容错：插件被卸载 / 重装换了 id 时，`_liveSourceId` 已经退回
    // 平台 id，这里取到的第一个 host 是同平台的存活插件——那是「原插件找不到」，
    // 不是换源。
    var hosts =
        (pluginHosts ??
                _orderedHostsForSource(
                  sourceId,
                  preferredPlugin: song.preferredSource,
                ))
            .where((host) => !host.isDataSource)
            .toList(growable: false);
    if (!allowMultiHost && hosts.length > 1) {
      hosts = hosts.take(1).toList(growable: false);
    }
    for (final host in hosts) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId == null) continue;

      try {
        final fetched = await _fetchMusicUrlWithQualityFallback(
          host,
          pluginSourceId,
          musicInfo,
          quality,
          allowQualityDowngrade: allowQualityDowngrade,
        );
        final result = fetched.result;
        // 服务器实际给的音质（可能低于请求：网易云要 lossless 会给 exhigh）。
        final actualQuality = _effectiveQuality(
          requested: fetched.requested,
          reported: result.quality,
          allowDowngrade: allowQualityDowngrade,
        );
        final url = result.url.trim();
        final normalized = PluginMusicUrlResult(
          url: url,
          quality: actualQuality,
          headers: result.headers,
          // 记录实际提供地址的音源（插件），界面上据此显示当前使用的音源。
          source: _pluginSourceAppId(host, pluginSourceId),
        );
        _log(
          () =>
              '[MusicSourceManager] LX URL candidate: source=$sourceId '
              'requested=$quality reported=${result.quality} host=${_urlHost(url)}',
        );
        // 拒绝酷我提示音 / 加密格式 URL
        if (musicInfo.source == 'kw' && _isKuwoPromptUrl(url)) {
          _log(() => '[MusicSourceManager] 拒绝酷我无效 URL: $url');
          continue;
        }
        if (url.isNotEmpty &&
            _isValidAudioUrl(url) &&
            !excludedUrls.contains(url) &&
            !results.any((item) => item.url == url)) {
          results.add(normalized);
          // 取地址成功 → 这个音源不再是「失败 / 超时」状态（没有标记时是 no-op）。
          final appId = normalized.source;
          if (appId != null && appId.isNotEmpty) {
            unawaited(SourceHealthStore.clear(appId));
          }
        }
      } catch (e) {
        _log(
          () =>
              '[MusicSourceManager] LX URL failed: '
              'source=$sourceId quality=$quality error=$e',
        );
        // 接口的具体错误（如 HTTP 412 风控）带回调用方，用于播放失败提示。
        onResolveError?.call(
          e.toString().replaceFirst(RegExp(r'^Exception:\s*'), ''),
        );
      }
    }

    return results;
  }

  // ---------------------------------------------------------------------
  // 数据源歌曲：多播放源自动切换（需求 4）
  // ---------------------------------------------------------------------

  /// 数据源歌曲按播放源列表逐个取地址；全部失败才抛异常。
  ///
  /// 行为约定（与用户确认过的规则一致）：
  /// * **串行**尝试，不并发：同时打多个插件既浪费，也容易把地址串台；
  /// * 每个源 [perSourceTimeout]（默认 10 秒）整体预算，跨平台换源时
  ///   「搜索 + 取地址」共用这个预算；
  /// * 某个源失败只记 [DataSourceAttempt]，继续下一个；
  /// * [excludedSources] 里的是本次播放已经确认失败的源，直接跳过，
  ///   避免「失败 → 切下一个 → 又切回失败的」来回打转；
  /// * 全部失败 → 抛 [DataSourcePlaybackException]，消息里带最多 3 条明细。
  Future<DataSourceResolveOutcome> resolveViaDataSource(
    Song song, {
    required String quality,
    Set<String> excludedUrls = const <String>{},
    Set<String> excludedSources = const <String>{},
    Duration perSourceTimeout = const Duration(seconds: 10),
    void Function(DataSourceAttempt attempt)? onAttempt,
    void Function(String message)? onResolveError,
    bool allowQualityDowngrade = false,
  }) async {
    final dataSourcePluginId = dataSourcePluginIdForSong(song);
    if (dataSourcePluginId == null) {
      const message = '这首歌没有绑定数据源音源，无法解析播放地址。';
      onResolveError?.call(message);
      throw const DataSourcePlaybackException(message);
    }
    final dataSourceName = dataSourceDisplayName(dataSourcePluginId);

    var candidates = dataSourcePlaybackSourcesFor(dataSourcePluginId);
    if (candidates.isEmpty) {
      // 配置项全失效（刚装 / 刚启用插件）：即时再发现一次。
      candidates = autoDiscoverPlaybackSourcesFor(dataSourcePluginId);
    }
    final usable = [
      for (final id in candidates)
        if (!excludedSources.contains(id)) id,
    ];

    if (usable.isEmpty) {
      // 走到这里说明候选源本次都已经失败过（被 excludedSources 挡掉）：
      // 把这些源上次的真实原因一起带出来，而不是只说一句「都已失败」。
      final details = <String>[
        for (final id in candidates)
          if ((_lastPlaybackFailure[id] ?? '').trim().isNotEmpty)
            '${sourceDisplayName(id)}：${_lastPlaybackFailure[id]!.trim()}',
      ];
      final buffer = StringBuffer(
        candidates.isEmpty
            ? '此$dataSourceName没有可用的播放源，请在插件管理中安装或启用能播放的音源插件。'
            : '此$dataSourceName的播放源本次都已失败'
                  '（共 ${candidates.length} 个）',
      );
      if (candidates.isNotEmpty) {
        if (details.isEmpty) {
          buffer.write('，已停止播放。');
        } else {
          buffer.write('：');
          for (final line in details.take(3)) {
            buffer.write('\n · $line');
          }
          if (details.length > 3) {
            buffer.write('\n · 等 ${details.length - 3} 个');
          }
        }
      }
      final message = buffer.toString();
      onResolveError?.call(message);
      throw DataSourcePlaybackException(message);
    }

    final attempts = <DataSourceAttempt>[];
    for (final playbackSourceId in usable) {
      final name = sourceDisplayName(playbackSourceId);
      final watch = Stopwatch()..start();
      var requestQuality = quality;
      try {
        PluginMusicUrlResult result;
        try {
          result = await _resolveWithPlaybackSource(
            song,
            playbackSourceId: playbackSourceId,
            quality: requestQuality,
            excludedUrls: excludedUrls,
            allowQualityDowngrade: allowQualityDowngrade,
          ).timeout(perSourceTimeout);
        } catch (error) {
          // 插件说「这个音质没有，只给得出更低档」：同一首歌在同一平台上
          // 换个音质就行，换播放源只会多搜一遍。单独再给一次超时预算，
          // 避免第一次请求已用掉大半、重试刚开始就被判超时。
          final fallback = allowQualityDowngrade
              ? qualityFallbackFromError(_shortError(error), requestQuality)
              : null;
          if (fallback == null) rethrow;
          _log(
            () =>
                '[MusicSourceManager] 播放源 $playbackSourceId 音质不可用，'
                '改用 $fallback 重试',
          );
          requestQuality = fallback;
          try {
            result = await _resolveWithPlaybackSource(
              song,
              playbackSourceId: playbackSourceId,
              quality: fallback,
              excludedUrls: excludedUrls,
              allowQualityDowngrade: allowQualityDowngrade,
            ).timeout(perSourceTimeout);
          } catch (retryError) {
            // 重试仍失败：带回原始错误，它包含插件对各接口的完整说明。
            // 重试失败原因单独打日志：插件不认这个档位（如只声明 128k/320k
            // 却报「最高只给到 100k」）时，靠它才能看出为什么没换成功。
            _log(
              () =>
                  '[MusicSourceManager] 播放源 $playbackSourceId 改用 $fallback '
                  '重试仍失败: $retryError',
            );
            throw error;
          }
        }
        watch.stop();
        final attempt = DataSourceAttempt(
          sourceId: playbackSourceId,
          sourceName: name,
          success: true,
          elapsed: watch.elapsed,
        );
        attempts.add(attempt);
        onAttempt?.call(attempt);
        // 这个源真的解析出了地址：清掉它之前留下的「失败 / 超时」标记。
        unawaited(SourceHealthStore.clear(playbackSourceId));
        _lastPlaybackFailure.remove(playbackSourceId);
        return DataSourceResolveOutcome(
          result: result,
          playbackSourceId: playbackSourceId,
          attempts: List<DataSourceAttempt>.unmodifiable(attempts),
        );
      } on TimeoutException {
        watch.stop();
        final attempt = DataSourceAttempt(
          sourceId: playbackSourceId,
          sourceName: name,
          success: false,
          elapsed: watch.elapsed,
          error: '请求超时（${perSourceTimeout.inSeconds} 秒）',
        );
        attempts.add(attempt);
        onAttempt?.call(attempt);
        _lastPlaybackFailure[playbackSourceId] = attempt.error!;
        // 打红标：插件管理页的插件卡片上会显示「超时」，播放成功 / 测试通过 /
        // 用户手动清除后消失。
        unawaited(
          SourceHealthStore.markFailed(
            playbackSourceId,
            status: SourceHealthStatus.timeout,
            reason: attempt.error,
          ),
        );
      } catch (e) {
        watch.stop();
        final attempt = DataSourceAttempt(
          sourceId: playbackSourceId,
          sourceName: name,
          success: false,
          elapsed: watch.elapsed,
          error: _shortError(e),
        );
        attempts.add(attempt);
        onAttempt?.call(attempt);
        _lastPlaybackFailure[playbackSourceId] = attempt.error!;
        unawaited(
          SourceHealthStore.markFailed(
            playbackSourceId,
            status: SourceHealthStatus.failed,
            reason: attempt.error,
          ),
        );
      }
    }

    final message = _summarizeDataSourceFailure(dataSourceName, attempts);
    onResolveError?.call(message);
    throw DataSourcePlaybackException(message);
  }

  /// 用指定的**一个**播放源解析地址（不跨插件兜底、不重试）。
  ///
  /// 同平台歌曲直接用歌曲自己的标识；跨平台歌曲先搜一次再按歌名 / 歌手
  /// 匹配（搜索失败也算该源失败）。
  Future<PluginMusicUrlResult> _resolveWithPlaybackSource(
    Song song, {
    required String playbackSourceId,
    required String quality,
    required Set<String> excludedUrls,
    bool allowQualityDowngrade = false,
  }) async {
    if (isDataSourceSource(playbackSourceId)) {
      throw Exception('该播放源本身也是数据源，无法解析播放地址');
    }
    final (_, playbackPluginId) = splitSourceId(playbackSourceId);
    if (playbackPluginId == null ||
        !isPlaybackSourcePluginFormat(playbackPluginId)) {
      // 兜底：手动配置里混进来的 MusicFree 源不参与自动换源。
      throw Exception('该音源不是落雪 / 澜音格式，不能作为数据源的播放源');
    }
    final playbackName = sourceDisplayName(playbackSourceId);

    final hosts = _findPluginHostsForSource(playbackSourceId);
    if (hosts.isEmpty) {
      throw Exception('该音源不可用（插件未启用或已卸载）');
    }
    // 只认这一个插件：同平台还有别的插件也不自动换（换源只属于数据源）。
    final host = hosts.first;
    final pluginSourceId = _getSourceIdForHost(host, playbackSourceId);
    if (pluginSourceId == null) {
      throw Exception('该音源不提供这个平台');
    }

    final (dataBaseId, _) = splitSourceId(song.source ?? '');
    final (playbackBaseId, _) = splitSourceId(playbackSourceId);
    late final Song matched;
    if (dataBaseId.isNotEmpty && dataBaseId == playbackBaseId) {
      if (song.id.trim().isEmpty) {
        throw Exception('歌曲缺少同平台解析所需的标识');
      }
      // 清掉数据源绑定，避免解析时又递归回数据源委托；原歌曲仍保留绑定。
      matched = song.copyWith(
        source: playbackSourceId,
        clearPreferredSource: true,
      );
    } else {
      final keyword = '${song.title} ${song.artist}'.trim();
      final candidates = await search(
        keyword,
        sourceId: playbackSourceId,
        page: 1,
        limit: 20,
      );
      Song? found;
      for (final item in candidates) {
        if (_isSameSong(song, item)) {
          found = item;
          break;
        }
      }
      found ??= _bestTitleMatch(song, candidates);
      if (found == null) {
        throw Exception('在$playbackName里没有搜到这首歌');
      }
      matched = found.copyWith(
        source: playbackSourceId,
        clearPreferredSource: true,
      );
    }

    final musicInfo = _buildPluginMusicInfo(matched, playbackSourceId);
    final result = await host.getMusicUrlResult(
      pluginSourceId,
      musicInfo,
      quality,
    );

    final actualQuality = _effectiveQuality(
      requested: quality,
      reported: result.quality,
      allowDowngrade: allowQualityDowngrade,
    );
    final url = result.url.trim();
    if (url.isEmpty || !_isValidAudioUrl(url)) {
      throw Exception('插件未返回可用的播放地址');
    }
    // 酷我免费曲会返回「试听提示音」，不是真正的歌曲音频。
    if (musicInfo.source == 'kw' && _isKuwoPromptUrl(url)) {
      throw Exception('音源返回的是试听提示音');
    }
    if (excludedUrls.contains(url)) {
      throw Exception('返回的地址本次已经失败过');
    }

    return PluginMusicUrlResult(
      url: url,
      quality: actualQuality,
      headers: result.headers,
      source: playbackSourceId,
    );
  }

  /// 取一次播放地址；插件明确表示「这个音质没有、只给得出更低档」时，
  /// 按它自己提到的档位重试**同一个源**。
  ///
  /// 这类错误（如酷我的「没有 128k mp3 版本，所有接口最高只给到 100k aac」）
  /// 不是音源坏了：换下一个播放源还要重新搜索，结果也未必更好。播放允许
  /// 降级时直接用 100k 再取一次，界面随后显示实际音质。下载 / 插件测试不
  /// 允许替换音质，保持原样失败。
  ///
  /// 返回的 `requested` 是最终请求的档位，调用方用它归一化插件回报的音质。
  Future<({PluginMusicUrlResult result, String requested})>
  _fetchMusicUrlWithQualityFallback(
    PluginHost host,
    String pluginSourceId,
    MusicInfoForPlugin musicInfo,
    String quality, {
    required bool allowQualityDowngrade,
  }) async {
    try {
      final result = await host.getMusicUrlResult(
        pluginSourceId,
        musicInfo,
        quality,
      );
      return (result: result, requested: quality);
    } catch (error) {
      if (!allowQualityDowngrade) rethrow;
      final fallback = qualityFallbackFromError(_shortError(error), quality);
      if (fallback == null) rethrow;
      _log(
        () =>
            '[MusicSourceManager] 请求音质不可用，改用插件给出的档位重试: '
            '$quality -> $fallback',
      );
      try {
        final result = await host.getMusicUrlResult(
          pluginSourceId,
          musicInfo,
          fallback,
        );
        return (result: result, requested: fallback);
      } catch (retryError) {
        // 重试也失败时保留原始错误：它包含插件对各接口的完整说明。
        _log(
          () =>
              '[MusicSourceManager] 改用插件给出的档位 $fallback 重试仍失败: '
              '$retryError',
        );
        throw error;
      }
    }
  }

  /// 归一化插件回报的音质，并决定「降级」是否可接受。
  ///
  /// * 插件没回报音质 → 用请求音质（老插件不返回 quality 字段，不能因此判失败）；
  /// * 与请求一致 → 用请求音质（统一大小写 / 别名写法）；
  /// * 无法比较（插件自造标签，如网易的 `exhigh`）→ 仍用请求音质，否则界面
  ///   上会显示一个用户看不懂、菜单里也没有的档位；
  /// * 低于请求（服务器降级）→ [allowDowngrade] 为 true 时返回**实际音质**，
  ///   否则抛「音质不匹配」（插件测试 / 下载走这条，结果才真实）；
  /// * 高于请求 → 用实际音质（服务器给了更好的，没理由拒绝）。
  String _effectiveQuality({
    required String requested,
    required String reported,
    required bool allowDowngrade,
  }) {
    final text = reported.trim();
    if (text.isEmpty) return requested;
    if (musicQualityKey(text) == musicQualityKey(requested)) return requested;
    final reportedRank = musicQualityRankOf(text);
    final requestedRank = musicQualityRankOf(requested);
    if (reportedRank == 0 || requestedRank == 0) return requested;
    if (reportedRank < requestedRank && !allowDowngrade) {
      throw Exception('音质不匹配：请求 $requested，插件返回 $text，已拒绝替换音质');
    }
    return text;
  }

  /// 错误摘要：去掉 Exception 前缀、压成一行。
  ///
  /// 不截断：插件接口返回的 `msg` 可能很长（含排队 / 鉴权提示），截掉后半段
  /// 会让用户看不到真正原因，也违反「错误码必须带 msg」的约定。
  String _shortError(Object error) {
    var text = '$error'.replaceFirst(RegExp(r'^Exception:\s*'), '');
    text = text.replaceAll('"', "'").replaceAll('\n', ' ').trim();
    return text.isEmpty ? '未知错误' : text;
  }

  /// 全部播放源失败时的汇总文案（最多 3 条明细 + 「等 N 个」）。
  String _summarizeDataSourceFailure(
    String dataSourceName,
    List<DataSourceAttempt> attempts,
  ) {
    final buffer = StringBuffer(
      '此$dataSourceName没有可用的播放源（已尝试 ${attempts.length} 个）：',
    );
    for (final attempt in attempts.take(3)) {
      buffer.write('\n · ${attempt.sourceName}：${attempt.error ?? '未知错误'}');
    }
    if (attempts.length > 3) {
      buffer.write('\n · 等 ${attempts.length - 3} 个');
    }
    buffer.write('\n请在插件管理中检查播放源顺序或凭据。');
    return buffer.toString();
  }

  /// 旧调用路径（`getMusicUrlResultCandidates` 的数据源分支）。
  ///
  /// 复用多源自动切换，只取第一个成功结果；不写 `source` 字段，让歌曲继续
  /// 归属数据源插件（收藏 / 队列绑定不变）。
  Future<List<PluginMusicUrlResult>> _resolveViaDataSourcePlayback(
    Song song, {
    required String dataSourcePluginId,
    required String quality,
    required Set<String> excludedUrls,
    void Function(String message)? onResolveError,
    bool allowQualityDowngrade = false,
  }) async {
    final outcome = await resolveViaDataSource(
      song,
      quality: quality,
      excludedUrls: excludedUrls,
      onResolveError: onResolveError,
      allowQualityDowngrade: allowQualityDowngrade,
    );
    return [
      PluginMusicUrlResult(
        url: outcome.result.url,
        quality: outcome.result.quality,
        headers: outcome.result.headers,
      ),
    ];
  }

  /// 歌名完全一致（忽略大小写 / 空白）的候选中取第一个；没有则返回 null。
  ///
  /// 只按歌名放宽（允许歌手写法不同，例如「A、B」与「A/B」），不做模糊匹配，
  /// 避免把别的歌的地址用到当前歌曲上。
  static Song? _bestTitleMatch(Song target, List<Song> candidates) {
    String norm(String value) =>
        value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final title = norm(target.title);
    if (title.isEmpty) return null;
    for (final item in candidates) {
      if (norm(item.title) == title) return item;
    }
    return null;
  }

  String _urlHost(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return 'invalid';
    return uri.host;
  }

  Future<PluginMusicUrlResult?> getMusicUrlResult(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
    void Function(String message)? onResolveError,
    bool allowQualityDowngrade = false,
  }) async {
    final candidates = await getMusicUrlResultCandidates(
      song,
      quality: quality,
      excludedUrls: excludedUrls,
      onResolveError: onResolveError,
      allowQualityDowngrade: allowQualityDowngrade,
    );
    return candidates.isEmpty ? null : candidates.first;
  }

  Future<String?> getMusicUrl(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
  }) async {
    final candidates = await getMusicUrlCandidates(
      song,
      quality: quality,
      excludedUrls: excludedUrls,
    );
    return candidates.isEmpty ? null : candidates.first;
  }

  String _stripSourcePrefix(String songId, String sourceId) {
    final prefix = '${sourceId}_';
    if (songId.startsWith(prefix)) {
      return songId.substring(prefix.length);
    }
    return songId;
  }

  MusicInfoForPlugin _buildPluginMusicInfo(Song song, String sourceId) {
    final (baseSourceId, _) = splitSourceId(sourceId);
    final cleanId = _stripSourcePrefix(song.id, baseSourceId);
    final lx = song.lx ?? const <String, dynamic>{};

    dynamic read(List<String> keys) {
      for (final key in keys) {
        final value = lx[key];
        if (value != null && value.toString().isNotEmpty) return value;
      }
      return null;
    }

    String? readString(List<String> keys) {
      final value = read(keys);
      return value == null ? null : value.toString();
    }

    Map<String, dynamic>? readMap(String key) {
      final value = lx[key];
      return value is Map ? Map<String, dynamic>.from(value) : null;
    }

    List<dynamic>? readList(String key) {
      final value = lx[key];
      return value is List ? List<dynamic>.from(value) : null;
    }

    final songId =
        read(['songId', 'songid', 'copyrightId']) ??
        (baseSourceId == 'tx' ? song.lyricUrl : null);
    final songmid = readString(['songmid', 'mid']) ?? cleanId;
    final interval = readString(['interval']) ?? _formatInterval(song.duration);

    return MusicInfoForPlugin(
      songmid: songmid,
      songId: songId,
      hash: readString(['hash']) ?? song.hash ?? cleanId,
      name: readString(['name', 'songName', 'title']) ?? song.title,
      singer: readString(['singer', 'artist']) ?? song.artist,
      albumName: readString(['albumName', 'album_name']) ?? song.album,
      mixSongId: readString(['mixSongId', 'mixsongid']),
      albumId: read(['albumId', 'albumid']),
      albumMid: read(['albumMid', 'albummid']),
      strMediaMid: read(['strMediaMid']),
      copyrightId:
          readString(['copyrightId']) ??
          // 咪咕的 copyrightId 就是歌曲 id（插件搜索结果里没有 lx 元数据）。
          (baseSourceId == 'mg' ? cleanId : null),
      source: baseSourceId,
      interval: interval,
      img: readString(['img', 'pic', 'picUrl', 'cover']) ?? song.coverUrl,
      lrc: song.lrc,
      lrcUrl: readString(['lrcUrl']),
      mrcUrl: readString(['mrcUrl']),
      trcUrl: readString(['trcUrl']),
      types: readList('types'),
      typeMap: readMap('_types'),
      typeUrl: readMap('typeUrl') ?? <String, dynamic>{},
      // MusicFree 插件解析播放地址 / 歌词时需要原始 musicItem，这里原样回传。
      extra: readMap('extra'),
    );
  }

  String _formatInterval(int durationSeconds) {
    if (durationSeconds <= 0) return '';
    final minutes = durationSeconds ~/ 60;
    final seconds = durationSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  /// 取纯文本歌词。
  ///
  /// [keepKrcLanguage] 为 true 时保留酷狗 KRC 头部的 `[language:<base64>]`
  /// 原样返回，交给 [normalizeKrcLanguage] 解翻译；默认剥掉，避免一大坨
  /// base64 被当成歌词写进文件。
  Future<String?> getLyric(Song song, {bool keepKrcLanguage = false}) async {
    // 歌词跟随「当前使用的音源」：插件变体（含歌曲绑定的优先插件）直接
    // 找那个插件取词，换音源后不会拿到别的音源的歌词。
    final sourceId = song.lyricSourceId;
    if (sourceId.isEmpty) {
      _log(() => '[MusicSourceManager] getLyric: source is empty');
      return null;
    }

    _log(
      () =>
          '[MusicSourceManager] getLyric: source=$sourceId, songId=${song.id}, title=${song.title}',
    );

    // 对齐 CeruMusic：插件优先
    final host = _findPluginForSource(sourceId);
    if (host != null) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId != null) {
        final musicInfo = _buildPluginMusicInfo(song, sourceId);
        try {
          _log(() => '[MusicSourceManager] getLyric: calling plugin getLyric');
          final result = await host.getLyric(pluginSourceId, musicInfo);
          _log(
            () =>
                '[MusicSourceManager] getLyric: plugin result: ${result != null ? "has ${result.length} chars" : "null"}',
          );
          if (result != null && result.isNotEmpty) {
            // 旧版酷狗插件会把 KRC 里的 `[language:<base64>]` 原样留在文本
            // 里：默认剥掉，别让一大坨 base64 被当成歌词显示 / 写进文件
            // （新版插件已经解成 tlyric，走 getLyricResult 那条路）。
            if (keepKrcLanguage || !result.contains('[language:'))
              return result;
            return splitKrcLanguage(result).lyric;
          }
        } catch (e) {
          _log(() => '[MusicSourceManager] getLyric: plugin error: $e');
        }
      }
    }

    _log(() => '[MusicSourceManager] getLyric: no source available');
    // 只认「当前音源自己」的歌词接口：以前这里会拿歌名+歌手去其它已安装
    // 插件里搜一遍，B 站视频 / 纯音乐几乎必然搜不到，却每次换歌都白跑 4 个
    // 平台的搜索（实测每小时 45 次）。现在拿不到就返回 null，由界面提示
    // 「无法获取歌词」并让用户手动搜索。
    return null;
  }

  /// 评论跟随「当前使用的音源」，找不到时用同平台的数据源插件兜底。
  ///
  /// 播放源可能只实现 `musicUrl`（落雪插件之类），评论仍由同平台的数据源
  /// 插件提供；两处都找不到就说明这个音源没有评论能力。
  ({PluginHost host, String sourceId})? _commentHostForSong(Song song) {
    final sourceId = song.lyricSourceId;
    if (sourceId.isEmpty) return null;

    for (final host in _findPluginHostsForSource(sourceId)) {
      if (!host.supportsComments) continue;
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId != null) {
        return (host: host, sourceId: pluginSourceId);
      }
    }

    final (baseId, _) = splitSourceId(sourceId);
    for (final host in _pluginService.enabledPlugins) {
      if (!host.supportsComments) continue;
      final pluginSourceId = _getSourceIdForHost(host, baseId);
      if (pluginSourceId != null) {
        return (host: host, sourceId: pluginSourceId);
      }
    }
    return null;
  }

  /// 当前歌曲所属音源支持的评论排序（界面据此生成下拉框）。
  CommentCapabilities commentCapabilitiesFor(Song song) {
    if (song.isLocal) return CommentCapabilities.none;
    return _commentHostForSong(song)?.host.commentCapabilities ??
        CommentCapabilities.none;
  }

  /// 插件抛出的异常 → 评论面板可读的错误文案。
  ///
  /// JS 插件 reject 的消息会被引擎原样包进 `Exception: <消息>`，剥掉包装
  /// 直接透传（如「bilibili 评论接口 -352: 风控校验失败」），面板显示真实
  /// 原因，而不是笼统的「加载失败」。
  String _commentErrorText(Object error) {
    var text = error.toString();
    const prefixes = ['Exception: ', 'FormatException: '];
    for (final prefix in prefixes) {
      if (text.startsWith(prefix)) {
        text = text.substring(prefix.length);
        break;
      }
    }
    text = text.trim();
    return text.isEmpty ? '评论加载失败，请稍后重试' : text;
  }

  /// 拉取一页歌曲评论。
  Future<CommentPage> getComments(
    Song song, {
    String sort = 'hot',
    int page = 1,
  }) async {
    if (song.isLocal) {
      throw const CommentException('本地歌曲没有评论');
    }
    final resolved = _commentHostForSong(song);
    if (resolved == null) {
      throw const CommentException('当前音源没有提供评论');
    }

    final capabilities = resolved.host.commentCapabilities;
    final effectiveSort = capabilities.sorts.contains(sort)
        ? sort
        : capabilities.defaultSort;
    final musicInfo = _buildPluginMusicInfo(song, song.lyricSourceId);
    String? raw;
    try {
      raw = await resolved.host.getMusicComments(
        resolved.sourceId,
        musicInfo.toJson(),
        page: page,
        sort: effectiveSort,
      );
    } on CommentException {
      rethrow;
    } catch (error) {
      // 插件接口报错（风控 / 评论区关闭等）：透传真实原因给界面
      throw CommentException(_commentErrorText(error));
    }
    if (raw == null || raw.trim().isEmpty) {
      throw const CommentException('当前音源没有返回评论');
    }

    try {
      dynamic decoded = jsonDecode(raw);
      if (decoded is String) decoded = jsonDecode(decoded);
      if (decoded is! Map) throw const FormatException('评论数据格式异常');
      return CommentPage.fromJson(
        decoded.map((key, value) => MapEntry('$key', value)),
      );
    } on CommentException {
      rethrow;
    } catch (_) {
      throw const CommentException('评论数据解析失败');
    }
  }

  /// 拉取一条评论下的二级回复。
  Future<CommentPage> getCommentReplies(
    Song song,
    CommentItem comment, {
    int page = 1,
  }) async {
    if (song.isLocal) {
      throw const CommentException('本地歌曲没有评论');
    }
    final resolved = _commentHostForSong(song);
    if (resolved == null || !resolved.host.commentCapabilities.replies) {
      throw const CommentException('当前音源不支持查看回复');
    }

    final musicInfo = _buildPluginMusicInfo(song, song.lyricSourceId);
    String? raw;
    try {
      raw = await resolved.host.getMusicCommentReplies(
        resolved.sourceId,
        musicInfo.toJson(),
        {'id': comment.id, 'extra': comment.extra},
        page: page,
      );
    } on CommentException {
      rethrow;
    } catch (error) {
      // 插件接口报错：透传真实原因给界面
      throw CommentException(_commentErrorText(error));
    }
    if (raw == null || raw.trim().isEmpty) {
      throw const CommentException('当前音源不支持查看回复');
    }

    try {
      dynamic decoded = jsonDecode(raw);
      if (decoded is String) decoded = jsonDecode(decoded);
      if (decoded is! Map) throw const FormatException('回复数据格式异常');
      return CommentPage.fromJson(
        decoded.map((key, value) => MapEntry('$key', value)),
      );
    } on CommentException {
      rethrow;
    } catch (_) {
      throw const CommentException('回复数据解析失败');
    }
  }

  /// 在指定音源里找与 [song] 完全匹配的歌（用于换源 / 换歌词）。
  ///
  /// 只保留歌名与歌手都一致的结果，避免把别的歌的地址 / 歌词用过来。
  Future<List<Song>> matchSongsInSources(
    Song song,
    List<String> sourceIds,
  ) async {
    final keyword = '${song.title} ${song.artist}'.trim();
    final matched = <Song>[];
    for (final sourceId in sourceIds) {
      try {
        final songs = await search(
          keyword,
          sourceId: sourceId,
          page: 1,
          limit: 15,
        );
        for (final item in songs) {
          if (_isSameSong(song, item)) matched.add(item);
        }
      } catch (e) {
        _log(() => '[MusicSourceManager] 匹配歌曲失败 source=$sourceId: $e');
      }
    }
    return matched;
  }

  /// 两首歌是否完全一致（歌名 + 歌手，忽略大小写与空白）。
  static bool _isSameSong(Song a, Song b) {
    String norm(String value) =>
        value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
    return norm(a.title) == norm(b.title) && norm(a.artist) == norm(b.artist);
  }

  /// 解析下载用的播放地址。
  ///
  /// 平台歌曲没有安装任何可用的插件音源：保留原 id，下载时同样由插件解析。
  ///
  /// 返回值带上 [PluginMusicUrlResult.headers]：下载器要原样发给 CDN。
  /// 播放侧一直带着这份头（所以能出声），下载侧以前只取了 url，遇到 B 站
  /// 这种校验 Referer 的 CDN 就是「能播不能下」。
  /// [onResolveError] 收插件报错原因，用于下载列表显示具体失败原因。
  Future<({String url, String source, Map<String, String> headers})?>
  getMusicUrlForDownload(
    Song song, {
    String quality = '320k',
    void Function(String message)? onResolveError,
  }) async {
    String? resolveError;
    final candidates = await getMusicUrlResultCandidates(
      song,
      quality: quality,
      onResolveError: (message) {
        resolveError = message;
        onResolveError?.call(message);
      },
    );
    for (final candidate in candidates) {
      if (candidate.url.isEmpty) continue;
      return (
        url: candidate.url,
        source: candidate.source ?? song.source ?? '',
        headers: candidate.headers,
      );
    }

    // 鉴权 / 限流 / 明确的 4xx 换源也一样，直接保留服务器返回的 code+msg。
    if (isNonRetryableResolveError(resolveError ?? '')) return null;

    final source = song.source;
    if (source == null || source.isEmpty) return null;
    final others = playbackFallbackSourceIds(source);
    if (others.isEmpty) return null;

    for (final candidate in await matchSongsInSources(song, others)) {
      final urls = await getMusicUrlResultCandidates(
        candidate,
        quality: quality,
        onResolveError: onResolveError,
      );
      for (final url in urls) {
        if (url.url.isEmpty) continue;
        return (
          url: url.url,
          source: url.source ?? candidate.source ?? '',
          headers: url.headers,
        );
      }
    }
    return null;
  }

  /// 播放失败 / 需要换源时要尝试的插件音源 id（按优先级排列）。
  ///
  /// * 同平台优先：`酷狗1 → 酷狗2 → …`；
  /// * 其它平台：按插件音源列表顺序；
  /// * **只含用户安装的插件音源**：所有插件都失败即停止换源。
  List<String> playbackFallbackSourceIds(String currentSource) {
    final current = currentSource.trim();
    if (current.isEmpty) return const <String>[];
    final (baseId, _) = splitSourceId(current);
    final result = <String>[];
    final seen = <String>{current};

    void add(String id) {
      if (id.isEmpty || !seen.add(id)) return;
      result.add(id);
    }

    // 1. 同平台的其它插件音源。
    for (final id in pluginSourceIds) {
      if (splitSourceId(id).$1 == baseId) add(id);
    }
    // 2. 其它平台的插件音源。
    for (final id in pluginSourceIds) {
      if (splitSourceId(id).$1 == baseId) continue;
      add(id);
    }
    return result;
  }

  // ---------------------------------------------------------------- 专辑 / 作者

  /// 某个音源是否支持搜索专辑 / 作者。
  bool sourceSupportsCollectionSearch(String sourceId, CollectionType type) {
    if (sourceId.isEmpty) return false;
    final effective = _canonicalSourceId(sourceId);
    final wantAlbum = type == CollectionType.album;
    for (final host in _findPluginHostsForSource(effective)) {
      if (wantAlbum ? host.supportsAlbumSearch : host.supportsArtistSearch) {
        return true;
      }
    }
    return false;
  }

  /// 搜索专辑 / 作者（支持分页）。
  ///
  /// 插件明确返回 `isEnd: false` 才认为还有下一页；抛出的异常（网络 / 插件
  /// 报错）原样传给上层，界面据此显示「加载失败 + 重试」。
  Future<CollectionSearchPage> searchCollections(
    String keyword, {
    required String sourceId,
    required CollectionType type,
    int page = 1,
    int limit = 30,
  }) async {
    final query = keyword.trim();
    if (query.isEmpty) return const CollectionSearchPage();

    final effective = _canonicalSourceId(sourceId);

    final wantAlbum = type == CollectionType.album;
    final results = <SearchCollection>[];
    final seen = <String>{};
    var isEnd = true;
    var successfulHosts = 0;
    int? total;
    Object? lastError;
    for (final host in _findPluginHostsForSource(effective)) {
      if (!(wantAlbum ? host.supportsAlbumSearch : host.supportsArtistSearch)) {
        continue;
      }
      final pluginSourceId = _getSourceIdForHost(host, effective);
      if (pluginSourceId == null) continue;
      try {
        final raw = await host.searchTyped(
          _resolvePluginSourceId(pluginSourceId),
          query,
          page: page,
          type: type.id,
          limit: limit,
        );
        final resultSource = _pluginSourceAppId(host, pluginSourceId);
        final parsed = _parseCollectionList(raw, resultSource, type);
        successfulHosts++;
        total = parsed.total;
        if (!parsed.isEnd) isEnd = false;
        for (final item in parsed.items) {
          if (seen.add('${item.source}:${item.id}')) results.add(item);
        }
      } catch (e) {
        lastError = e;
      }
    }
    if (lastError != null) throw lastError;
    return CollectionSearchPage(
      items: results,
      isEnd: isEnd,
      total: successfulHosts == 1 ? total : null,
    );
  }

  /// 解析 `{list, isEnd, total}` 形式的专辑 / 作者搜索结果。
  CollectionSearchPage _parseCollectionList(
    String? rawJson,
    String sourceId,
    CollectionType type,
  ) {
    final decoded = _decodePluginPage(rawJson);
    final list = decoded is List ? decoded : decoded['list'] ?? decoded['data'];
    if (list is! List) {
      throw const FormatException('音源没有返回专辑 / 作者列表');
    }
    final items = <SearchCollection>[];
    for (final entry in list) {
      if (entry is! Map) continue;
      final json = entry.map((k, v) => MapEntry('$k', v));
      final item = SearchCollection.fromJson(
        json,
        source: sourceId,
        type: type,
      );
      if (item.id.isEmpty || item.title.isEmpty) continue;
      items.add(item);
    }
    return CollectionSearchPage(
      items: items,
      isEnd: _pluginResultIsEnd(decoded),
      total: _pluginTotalOf(decoded),
    );
  }

  /// 专辑 / 作者详情（含歌曲列表），支持分页。
  ///
  /// 失败时抛 [CollectionDetailException]：调用方需要区分「这次加载失败了」
  /// 和「这个专辑 / 作者确实没有作品」，前者要显示重试按钮。
  Future<CollectionDetail> getCollectionDetail(
    SearchCollection item, {
    int page = 1,
    // 默认「时间倒序」；用字面量是因为常量表达式里不能读枚举字段。
    String order = 'time',
  }) async {
    final effective = _canonicalSourceId(item.source);
    final hosts = _findPluginHostsForSource(effective);
    if (hosts.isEmpty) {
      throw CollectionDetailException(
        '没有找到提供该${item.type.label}的音源，请在插件管理里检查是否已启用',
      );
    }
    final host = hosts.first;
    final pluginSourceId = _getSourceIdForHost(host, effective) ?? effective;

    String? raw;
    try {
      raw = item.type == CollectionType.album
          ? await host.getAlbumInfo(
              _resolvePluginSourceId(pluginSourceId),
              item.raw,
              page: page,
            )
          : await host.getArtistWorks(
              _resolvePluginSourceId(pluginSourceId),
              item.raw,
              page: page,
              order: order,
            );
    } catch (e) {
      throw CollectionDetailException('音源返回异常：$e');
    }

    if (raw == null) {
      throw CollectionDetailException('该音源没有提供${item.type.label}详情接口');
    }
    if (raw.isEmpty) {
      throw CollectionDetailException('音源返回了空数据，请稍后重试');
    }

    Map<String, dynamic> map;
    try {
      var decoded = jsonDecode(raw);
      if (decoded is String) {
        try {
          decoded = jsonDecode(decoded);
        } catch (_) {}
      }
      if (decoded is! Map) {
        throw const FormatException('返回结构不是对象');
      }
      map = decoded.map((k, v) => MapEntry('$k', v));
    } catch (e) {
      throw CollectionDetailException('解析${item.type.label}详情失败：$e');
    }

    final pluginError = map['error'];
    if (pluginError is String && pluginError.trim().isNotEmpty) {
      throw CollectionDetailException(pluginError.trim());
    }

    // MusicFree 的专辑 / 歌单详情用 musicList，作者作品用 data / list，
    // 以前只读 list / data，导致 musicList 的专辑详情永远是「没有获取到歌曲」。
    final list = map['musicList'] ?? map['list'] ?? map['data'];
    final songs = list is List
        ? _parsePluginSearchResult(jsonEncode({'list': list}), effective)
        : const <Song>[];

    var merged = item;
    final detailItem =
        map['albumItem'] ?? map['artistItem'] ?? map['sheetItem'];
    if (detailItem is Map) {
      final json = detailItem.map((k, v) => MapEntry('$k', v));
      final parsed = SearchCollection.fromJson(
        json,
        source: effective,
        type: item.type,
      );
      merged = SearchCollection(
        id: parsed.id.isEmpty ? item.id : parsed.id,
        title: parsed.title.isEmpty ? item.title : parsed.title,
        type: item.type,
        source: effective,
        coverUrl: (parsed.coverUrl?.isNotEmpty ?? false)
            ? parsed.coverUrl
            : item.coverUrl,
        artist: parsed.artist ?? item.artist,
        worksNum: parsed.worksNum > 0 ? parsed.worksNum : item.worksNum,
        date: (parsed.date?.isNotEmpty ?? false) ? parsed.date : item.date,
        description: (parsed.description?.isNotEmpty ?? false)
            ? parsed.description
            : item.description,
        raw: item.raw,
      );
    }
    return CollectionDetail(
      item: merged,
      songs: songs,
      isEnd: map['isEnd'] != false,
      total: _pluginTotalOf(map),
    );
  }

  /// 某个音源对「作者详情」的能力声明（排序 / 专辑列表 / 介绍）。
  ///
  /// 找不到插件时返回 [ArtistCapabilities.none]，界面据此把按钮置灰。
  ArtistCapabilities artistCapabilitiesOf(SearchCollection item) {
    final effective = _canonicalSourceId(item.source);
    final hosts = _findPluginHostsForSource(effective);
    if (hosts.isEmpty) return ArtistCapabilities.none;
    return hosts.first.artistCapabilities;
  }

  /// 作者的全部专辑（分页）。
  ///
  /// [order]：`time` 按发行时间倒序、`hot` 按平台热门序。不支持排序的音源
  /// 会忽略它（[ArtistCapabilities.albumSort] 为 false，界面置灰排序按钮）。
  Future<ArtistAlbumPage> getArtistAlbums(
    SearchCollection item, {
    int page = 1,
    // 默认「时间倒序」；用字面量是因为常量表达式里不能读枚举字段。
    String order = 'time',
  }) async {
    final effective = _canonicalSourceId(item.source);
    final hosts = _findPluginHostsForSource(effective);
    if (hosts.isEmpty) {
      throw const CollectionDetailException('没有找到提供该音源插件的作者专辑接口');
    }
    final host = hosts.first;
    final pluginSourceId = _getSourceIdForHost(host, effective) ?? effective;

    String? raw;
    try {
      raw = await host.getArtistAlbums(
        _resolvePluginSourceId(pluginSourceId),
        item.raw,
        page: page,
        order: order,
      );
    } catch (e) {
      throw CollectionDetailException('音源返回异常：$e');
    }
    if (raw == null) {
      throw const CollectionDetailException('该音源没有提供作者专辑列表接口');
    }
    if (raw.isEmpty) {
      throw const CollectionDetailException('音源返回了空数据，请稍后重试');
    }

    final map = _decodePluginObject(raw, '作者专辑列表');
    final pluginError = map['error'];
    if (pluginError is String && pluginError.trim().isNotEmpty) {
      throw CollectionDetailException(pluginError.trim());
    }
    final list =
        map['albumList'] ?? map['albums'] ?? map['list'] ?? map['data'];
    final albums = <SearchCollection>[];
    if (list is List) {
      for (final rawItem in list) {
        if (rawItem is! Map) continue;
        final json = rawItem.map((key, value) => MapEntry('$key', value));
        final album = SearchCollection.fromJson(
          json,
          source: effective,
          type: CollectionType.album,
        );
        if (album.id.isNotEmpty) albums.add(album);
      }
    }
    return ArtistAlbumPage(
      items: albums,
      isEnd: map['isEnd'] != false,
      total: _pluginTotalOf(map),
    );
  }

  /// 作者介绍。插件不支持时返回 null（界面把按钮置灰）。
  Future<ArtistIntro?> getArtistInfo(SearchCollection item) async {
    final effective = _canonicalSourceId(item.source);
    final hosts = _findPluginHostsForSource(effective);
    if (hosts.isEmpty) return null;
    final host = hosts.first;
    if (!host.artistCapabilities.info) return null;
    final pluginSourceId = _getSourceIdForHost(host, effective) ?? effective;
    String? raw;
    try {
      raw = await host.getArtistInfo(
        _resolvePluginSourceId(pluginSourceId),
        item.raw,
      );
    } catch (e) {
      throw CollectionDetailException('获取作者介绍失败：$e');
    }
    if (raw == null || raw.isEmpty) return null;
    final map = _decodePluginObject(raw, '作者介绍');
    return ArtistIntro.fromJson(map);
  }

  /// 插件返回的 JSON 对象（可能是「JSON 字符串套 JSON 字符串」两层）。
  Map<String, dynamic> _decodePluginObject(String raw, String label) {
    try {
      var decoded = jsonDecode(raw);
      if (decoded is String) {
        try {
          decoded = jsonDecode(decoded);
        } catch (_) {}
      }
      if (decoded is! Map) {
        throw const FormatException('返回结构不是对象');
      }
      return decoded.map((key, value) => MapEntry('$key', value));
    } catch (e) {
      throw CollectionDetailException('解析$label失败：$e');
    }
  }

  /// 专辑发行年份缓存：`音源|专辑id → 年份`。
  ///
  /// 「歌曲信息对比」会随着切换候选反复问年份，同一张专辑只查一次。
  /// 用带条数上限的 LRU（含负缓存：查不到年份也记下来，避免反复打网络）。
  static final _LruCache<String, int?> _albumYearCache = _LruCache(200);

  /// 取一首歌的发行年份。
  ///
  /// * 歌曲自带年份（插件搜索里给了）直接用；
  /// * 否则用插件给的专辑 id 拉一次专辑详情，从发行日期里取年份（有缓存）；
  /// * 拿不到（没有专辑 id / 请求超时 / 插件不支持专辑详情）返回 null。
  Future<int?> resolveSongYear(Song song) async {
    final own = song.year;
    if (own != null && own > 0) return own;
    final albumId = (song.lx?['albumId'] ?? '').toString().trim();
    final sourceId = (song.displaySource ?? song.source ?? '').trim();
    if (albumId.isEmpty || sourceId.isEmpty) return null;
    final key = '$sourceId|$albumId';
    if (_albumYearCache.containsKey(key)) return _albumYearCache[key];
    try {
      final detail = await getCollectionDetail(
        SearchCollection(
          id: albumId,
          title: song.album,
          type: CollectionType.album,
          source: sourceId,
          artist: song.artist,
          raw: {
            'id': albumId,
            'albumid': albumId,
            'albumMID': albumId,
            'mid': albumId,
            'title': song.album,
            'artist': song.artist,
          },
        ),
      ).timeout(const Duration(seconds: 6));
      final year = yearFromDateText(detail.item.date);
      // 请求成功但解析不到年份也写 null（负缓存）：粉丝歌 / 无日期的专辑
      // 切候选时不再反复打网络。网络失败仍不缓存，恢复后还能再问一次。
      _albumYearCache[key] = year;
      return year;
    } catch (e) {
      // 失败不缓存：网络恢复后再问一次还能拿到。
      _log(() => '[MusicSourceManager] 取专辑年份失败（$key）: $e');
      return null;
    }
  }

  Future<LyricResult?> getLyricResult(Song song) async {
    // 与歌词缓存键使用同一个音源身份（见 [Song.lyricSourceId]）。
    final sourceId = song.lyricSourceId;
    if (sourceId.isEmpty) return null;

    // 插件优先（逐字歌词只有插件可能提供）。
    final host = _findPluginForSource(sourceId);
    if (host != null) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId != null) {
        final musicInfo = _buildPluginMusicInfo(song, sourceId);
        try {
          final result = await host.getLyricResult(pluginSourceId, musicInfo);
          // 酷狗把翻译塞在 KRC 头部的 [language:<base64>] 里：新版插件已经
          // 解过一次，这里兜住「插件旧版 / 别的酷狗插件」的情况（见
          // splitKrcLanguage）。
          if (result != null && _hasLyric(result)) {
            return normalizeKrcLanguage(result);
          }
        } catch (e) {
          _log(() => '[MusicSourceManager] getLyricResult: plugin error: $e');
        }
      }
    }

    // 只认当前音源自己的歌词：不再跨插件搜索（见 [getLyric]）。

    // 纯文本回退
    final rawLyric = await getLyric(song, keepKrcLanguage: true);
    if (rawLyric == null || rawLyric.isEmpty) return null;
    // 回退也可能拿到带 [language:] 的 KRC（插件只实现了 getLyric）：
    // 这里解出翻译，否则酷狗的翻译在这条路上会整份丢掉。
    return normalizeKrcLanguage(LyricResult(lrc: rawLyric));
  }

  bool _hasLyric(LyricResult? result) {
    return (result?.lrc?.trim().isNotEmpty ?? false) ||
        (result?.crlyric?.trim().isNotEmpty ?? false);
  }

  Future<String?> getPic(
    Song song, {
    Set<String> excludedUrls = const <String>{},
    bool refresh = false,
  }) async {
    final sourceId = song.source;
    if (sourceId == null) return null;

    final cacheKey = '$sourceId:${song.id}';
    final cached = _coverCache[cacheKey];
    // refresh 用于「上一次只是插件 / 网络抖动」的重试：绕过缓存的空结果，
    // 否则重试会直接拿到 null，列表里的封面就再也补不上了。
    if (!refresh &&
        cached != null &&
        cached.isValid &&
        (cached.data == null || !excludedUrls.contains(cached.data))) {
      return cached.data;
    }

    final host = _findPluginForSource(sourceId);
    if (host != null) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId != null) {
        final musicInfo = _buildPluginMusicInfo(song, sourceId);
        try {
          final result = await host.getPic(pluginSourceId, musicInfo);
          if (result != null &&
              result.isNotEmpty &&
              !excludedUrls.contains(result)) {
            _coverCache[cacheKey] = _CacheEntry(result, _searchResultsTTL);
            return result;
          }
        } catch (_) {}
      }
    }

    _coverCache[cacheKey] = _CacheEntry(null, _searchResultsTTL);
    return null;
  }

  /* ------------------------------------------------------------------ *
   * 发现页：插件（MusicFree）榜单与推荐歌单
   *
   * MusicFree 插件只按「歌单/榜单的原始 id」工作，而本项目的歌单详情页只有一
   * 个路由参数，所以插件来源的歌单 id 需要带上音源前缀：
   *   mf:sheet:<sourceId>:<encoded rawId>
   *   mf:board:<sourceId>:<encoded rawId>
   * ------------------------------------------------------------------ */

  static const String _pluginSheetIdPrefix = 'mf:sheet:';
  static const String _pluginBoardIdPrefix = 'mf:board:';

  static String pluginSheetId(String sourceId, String rawId) =>
      '$_pluginSheetIdPrefix$sourceId:${Uri.encodeComponent(rawId)}';

  static String pluginBoardId(String sourceId, String rawId) =>
      '$_pluginBoardIdPrefix$sourceId:${Uri.encodeComponent(rawId)}';

  static bool isPluginSheetId(String id) => id.startsWith(_pluginSheetIdPrefix);

  static bool isPluginBoardId(String id) => id.startsWith(_pluginBoardIdPrefix);

  /// 解析插件来源的歌单/榜单 id（非插件 id 返回 null）。
  static ({String sourceId, String rawId})? parsePluginDiscoveryId(String id) {
    for (final prefix in const [_pluginSheetIdPrefix, _pluginBoardIdPrefix]) {
      if (!id.startsWith(prefix)) continue;
      final rest = id.substring(prefix.length);
      final index = rest.indexOf(':');
      if (index <= 0) return null;
      final sourceId = rest.substring(0, index);
      final encoded = rest.substring(index + 1);
      if (sourceId.isEmpty || encoded.isEmpty) return null;
      String rawId;
      try {
        rawId = Uri.decodeComponent(encoded);
      } catch (_) {
        rawId = encoded;
      }
      return (sourceId: sourceId, rawId: rawId);
    }
    return null;
  }

  /// 发现 id 归一化：把音源部分换成平台 id。
  ///
  /// `mf:board:bilibili@插件id:foo` → `mf:board:bilibili:foo`。收藏榜单 / 歌单
  /// 时存进 `meta['discoverId']` 用它：插件 id 换设备就变，存平台才认得出
  /// 「这个榜单已经收藏过」。非插件 id 原样返回。
  static String platformDiscoveryId(String id) {
    final parsed = parsePluginDiscoveryId(id);
    if (parsed == null) return id;
    final baseId = SourceIdMapping.baseIdOf(parsed.sourceId);
    final prefix = id.startsWith(_pluginBoardIdPrefix)
        ? _pluginBoardIdPrefix
        : _pluginSheetIdPrefix;
    return '$prefix$baseId:${Uri.encodeComponent(parsed.rawId)}';
  }

  /// 找到能处理 [sourceId] 且具备所需发现能力的插件宿主。
  ///
  /// 插件变体 id（`平台id@插件id`）直接用；裸平台 id（收藏下来的榜单 / 歌单
  /// 只存平台）落到本机装了发现能力的同平台插件上。
  PluginHost? _findDiscoverHost(
    String sourceId, {
    bool needTopList = false,
    bool needSheets = false,
    bool needSheetDetail = false,
  }) {
    final (baseId, pluginId) = splitSourceId(sourceId);
    if (pluginId == null) {
      final local = localSourceIdForPlatform(baseId);
      if (local == null || local == sourceId) return null;
      return _findDiscoverHost(
        local,
        needTopList: needTopList,
        needSheets: needSheets,
        needSheetDetail: needSheetDetail,
      );
    }
    for (final host in _findPluginHostsForSource(sourceId)) {
      if (!host.supportsDiscover) continue;
      if (needTopList && !host.supportsTopLists) continue;
      if (needSheets && !host.supportsRecommendSheets) continue;
      if (needSheetDetail && !host.supportsSheetDetail) continue;
      return host;
    }
    return null;
  }

  dynamic _decodePluginJson(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      return jsonDecode(raw.trim());
    } catch (_) {
      return null;
    }
  }

  String? _nonEmptyText(dynamic value) {
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  List<Playlist> _pluginPlaylistsFromJson(String sourceId, dynamic decoded) {
    final playlists = <Playlist>[];
    final list = decoded is List
        ? decoded
        : (decoded is Map ? decoded['playlists'] : null);
    if (list is! List) return playlists;

    for (final entry in list) {
      if (entry is! Map) continue;
      final rawId = _nonEmptyText(entry['id']);
      if (rawId == null) continue;
      playlists.add(
        Playlist(
          id: pluginSheetId(sourceId, rawId),
          title: _nonEmptyText(entry['title']) ?? rawId,
          description: _nonEmptyText(entry['description']) ?? '',
          coverUrl: _nonEmptyText(entry['coverUrl']),
          songCount: int.tryParse('${entry['songCount']}') ?? 0,
          playCount: _nonEmptyText(entry['playCount']),
          author: _nonEmptyText(entry['author']),
          source: sourceId,
        ),
      );
    }
    return playlists;
  }

  List<Leaderboard> _pluginLeaderboardsFromJson(
    String sourceId,
    dynamic decoded,
  ) {
    final boards = <Leaderboard>[];
    if (decoded is! List) return boards;

    for (final entry in decoded) {
      if (entry is! Map) continue;
      final rawId = _nonEmptyText(entry['id']);
      if (rawId == null) continue;
      final name = _nonEmptyText(entry['name']) ?? rawId;
      boards.add(
        Leaderboard(
          id: pluginBoardId(sourceId, rawId),
          name: name,
          // 榜单分类（巅峰榜/地区榜/特色榜/全球榜…），无分组为 null
          group: _nonEmptyText(entry['group']),
          coverUrl: _nonEmptyText(entry['coverUrl']),
          // 榜单卡片的播放量与更新时间（由插件给出已格式化的文本，
          // 例如「65.2亿」「刚刚更新」「每周四更新」「更新20首」）。
          playCount: _nonEmptyText(entry['playCount']),
          updateFrequency: _nonEmptyText(entry['updateFrequency']),
          source: sourceId,
        ),
      );
    }
    return boards;
  }

  /// 插件返回的热门标签：`[{id,name}]` 或 `{tags:[{id,name}]}`。
  List<PlaylistTag> _pluginHotTagsFromJson(String sourceId, dynamic decoded) {
    final tags = <PlaylistTag>[];
    final list = decoded is List
        ? decoded
        : (decoded is Map ? decoded['tags'] : null);
    if (list is! List) return tags;
    for (final entry in list) {
      if (entry is! Map) continue;
      final id = _nonEmptyText(entry['id']);
      if (id == null) continue;
      tags.add(
        PlaylistTag(
          id: id,
          name: _nonEmptyText(entry['name']) ?? id,
          source: sourceId,
        ),
      );
    }
    return tags;
  }

  List<PlaylistTagGroup> _pluginTagGroupsFromJson(
    String sourceId,
    dynamic decoded,
  ) {
    final groups = <PlaylistTagGroup>[];
    if (decoded is! List) return groups;

    for (final entry in decoded) {
      if (entry is! Map) continue;
      final tags = <PlaylistTag>[];
      final rawTags = entry['tags'];
      if (rawTags is List) {
        for (final tag in rawTags) {
          if (tag is! Map) continue;
          final id = _nonEmptyText(tag['id']);
          if (id == null) continue;
          tags.add(
            PlaylistTag(
              id: id,
              name: _nonEmptyText(tag['name']) ?? id,
              source: sourceId,
            ),
          );
        }
      }
      if (tags.isEmpty) continue;
      groups.add(
        PlaylistTagGroup(
          name: _nonEmptyText(entry['name']) ?? '分类',
          tags: tags,
        ),
      );
    }
    return groups;
  }

  /// 用插件推荐歌单的第一页数据充当「热门歌单」。
  Future<List<Playlist>> _getPluginHotPlaylists(String sourceId) async {
    final host = _findDiscoverHost(sourceId, needSheets: true);
    if (host == null) return const [];

    try {
      final groups = _pluginTagGroupsFromJson(
        sourceId,
        _decodePluginJson(await host.getRecommendSheetTags()),
      );
      final candidates = <String>[''];
      for (final group in groups) {
        for (final tag in group.tags) {
          if (!candidates.contains(tag.id)) candidates.add(tag.id);
        }
        if (candidates.length >= 3) break;
      }

      for (final tagId in candidates) {
        final playlists = _pluginPlaylistsFromJson(
          sourceId,
          _decodePluginJson(await host.getRecommendSheetsByTag(tagId)),
        );
        if (playlists.isNotEmpty) return playlists;
      }
    } catch (e) {
      _log(() => '[MusicSourceManager] 插件热门歌单获取失败 source=$sourceId: $e');
    }
    return const [];
  }

  /// 插件来源的歌单/榜单详情（单页）。
  Future<PlaylistPage> _getPluginDiscoveryDetail(
    String appId,
    String sourceId,
    String rawId, {
    required bool isBoard,
    int page = 1,
  }) async {
    final host = isBoard
        ? _findDiscoverHost(sourceId, needTopList: true)
        : _findDiscoverHost(sourceId, needSheetDetail: true);
    if (host == null) return const PlaylistPage();

    try {
      final raw = isBoard
          ? await host.getTopListDetail(rawId, page: page)
          : await host.getMusicSheetInfo(rawId, page: page);
      final decoded = _decodePluginPage(raw);
      final songs = _parsePluginSearchResult(raw!, sourceId);
      final sheetValue = decoded is Map ? decoded['sheet'] : null;
      final meta = sheetValue is Map ? sheetValue : const <String, dynamic>{};
      final total = _pluginTotalOf(decoded);
      final songCount = _nonNegativeInt(meta['songCount']);
      final isEnd = _pluginResultIsEnd(decoded);

      return PlaylistPage(
        playlist: Playlist(
          id: appId,
          title: _nonEmptyText(meta['title']) ?? '',
          description: _nonEmptyText(meta['description']) ?? '',
          coverUrl: _nonEmptyText(meta['coverUrl']),
          songCount: songCount ?? total ?? 0,
          songs: songs,
          author: _nonEmptyText(meta['author']),
          source: sourceId,
        ),
        isEnd: isEnd,
        total: total,
      );
    } catch (e) {
      _log(() => '[MusicSourceManager] 插件发现详情获取失败 id=$appId: $e');
      rethrow;
    }
  }

  Future<List<Playlist>> getHotPlaylists({String sourceId = 'wy'}) async {
    final cached = _hotPlaylistsCache[sourceId];
    if (cached != null && cached.isValid) {
      _log(() => '[MusicSourceManager] 热门歌单缓存命中: $sourceId');
      return cached.data;
    }

    // 插件（MusicFree）音源：用推荐歌单第一页数据充当热门歌单。
    final pluginHot = await _getPluginHotPlaylists(sourceId);
    if (pluginHot.isNotEmpty) {
      _hotPlaylistsCache[sourceId] = _CacheEntry(pluginHot, _hotPlaylistsTTL);
    }
    return pluginHot;
  }

  Future<List<PlaylistTagGroup>> getPlaylistTags({
    String sourceId = 'wy',
  }) async {
    // 分类由插件提供（例如网易云插件的「推荐」歌单）。
    final host = _findDiscoverHost(sourceId, needSheets: true);
    if (host != null) {
      try {
        final groups = _pluginTagGroupsFromJson(
          sourceId,
          _decodePluginJson(await host.getRecommendSheetTags()),
        );
        if (groups.isNotEmpty) return groups;
      } catch (e) {
        _log(() => '[MusicSourceManager] 插件歌单分类获取失败 source=$sourceId: $e');
      }
    }

    return [];
  }

  Future<List<PlaylistTag>> getHotPlaylistTags({String sourceId = 'wy'}) async {
    // 用插件的推荐分类当标签栏。
    final host = _findDiscoverHost(sourceId, needSheets: true);
    if (host != null) {
      // 插件可选地单独提供「热门标签」：这样顶部标签栏是 热门/华语/流行/摇滚…，
      // 而不是把「语种」分类的标签拿来顶替。
      try {
        final hot = _pluginHotTagsFromJson(
          sourceId,
          _decodePluginJson(await host.getHotPlaylistTags()),
        );
        if (hot.isNotEmpty) return hot;
      } catch (e) {
        _log(() => '[MusicSourceManager] 插件热门标签获取失败 source=$sourceId: $e');
      }
      try {
        final groups = _pluginTagGroupsFromJson(
          sourceId,
          _decodePluginJson(await host.getRecommendSheetTags()),
        );
        if (groups.isNotEmpty) {
          return groups.expand((group) => group.tags).take(8).toList();
        }
      } catch (e) {
        _log(() => '[MusicSourceManager] 插件歌单分类获取失败 source=$sourceId: $e');
      }
    }

    return [];
  }

  /// 分类歌单分页。
  ///
  /// 保留插件的页大小和结束标记，由调用方缓冲并切分 UI 页。
  Future<PageResult<Playlist>> getCategoryPlaylists({
    required String sortId,
    required String tagId,
    required int page,
    required int limit,
    String sourceId = 'wy',
  }) async {
    final host = _findDiscoverHost(sourceId, needSheets: true);
    if (host == null) return const PageResult(isEnd: true);
    final raw = await host.getRecommendSheetsByTag(tagId, page: page);
    return _parsePluginPlaylistPage(raw, sourceId);
  }

  PageResult<Playlist> _parsePluginPlaylistPage(String? raw, String sourceId) {
    final decoded = _decodePluginPage(raw);
    if (decoded is! List && decoded['playlists'] is! List) {
      throw const FormatException('音源没有返回歌单列表');
    }
    return PageResult(
      items: _pluginPlaylistsFromJson(sourceId, decoded),
      isEnd: _pluginResultIsEnd(decoded),
      total: _pluginTotalOf(decoded),
    );
  }

  /// 插件返回结果里的结束标记（缺省视为已到底）。
  static bool _pluginResultIsEnd(dynamic decoded) {
    if (decoded is Map) {
      final value = decoded['isEnd'];
      if (value is bool) return value;
    }
    return true;
  }

  Future<List<Leaderboard>> getLeaderboards({String sourceId = 'wy'}) async {
    // 插件（MusicFree）音源：getTopLists 的扁平化结果。
    final host = _findDiscoverHost(sourceId, needTopList: true);
    if (host != null) {
      try {
        return _pluginLeaderboardsFromJson(
          sourceId,
          _decodePluginJson(await host.getTopLists()),
        );
      } catch (e) {
        _log(() => '[MusicSourceManager] 插件榜单获取失败 source=$sourceId: $e');
      }
    }
    return [];
  }

  /// 歌单 / 榜单详情分页。
  ///
  /// - 插件（MusicFree）源：首屏结果进缓存，第 2 页起每次实时请求
  ///   `getMusicSheetInfo` / `getTopListDetail`，由插件的 `isEnd` 决定是否到底。
  Future<PlaylistPage> getPlaylistDetailPage(
    String playlistId, {
    int page = 1,
    String sourceId = 'wy',
  }) async {
    final pluginTarget = parsePluginDiscoveryId(playlistId);
    if (pluginTarget != null) {
      final result = await _getPluginDiscoveryDetail(
        playlistId,
        pluginTarget.sourceId,
        pluginTarget.rawId,
        isBoard: isPluginBoardId(playlistId),
        page: page,
      );
      if (page <= 1 && result.playlist != null) {
        _playlistDetailCache[playlistId] = _CacheEntry(
          result.playlist,
          _playlistDetailTTL,
        );
      }
      return result;
    }

    if (page > 1) return const PlaylistPage();

    final detail = await getPlaylistDetail(playlistId, sourceId: sourceId);
    return PlaylistPage(playlist: detail, isEnd: true);
  }

  Future<Playlist?> getPlaylistDetail(
    String playlistId, {
    String sourceId = 'wy',
  }) async {
    final cached = _playlistDetailCache[playlistId];
    if (cached != null && cached.isValid) {
      _log(() => '[MusicSourceManager] 歌单详情缓存命中: $playlistId');
      return cached.data;
    }

    // 插件（MusicFree）来源的歌单 / 榜单：id 自带音源前缀，直接路由到插件。
    final pluginTarget = parsePluginDiscoveryId(playlistId);
    if (pluginTarget != null) {
      final pluginPage = await getPlaylistDetailPage(playlistId, page: 1);
      return pluginPage.playlist;
    }

    return null;
  }

  Future<Playlist?> getLeaderboardDetail(
    String boardId, {
    int page = 1,
    String sourceId = 'wy',
  }) async {
    final pluginTarget = parsePluginDiscoveryId(boardId);
    if (pluginTarget != null) {
      final result = await _getPluginDiscoveryDetail(
        boardId,
        pluginTarget.sourceId,
        pluginTarget.rawId,
        isBoard: true,
        page: page,
      );
      return result.playlist;
    }
    return null;
  }

  /// 该音源是否支持「自定义歌单」。
  ///
  /// 插件声明 `customSheets: true` 后，App 可以自己建歌单（封面 / 名称 /
  /// 搜索关键字），歌单内容用插件自己的搜索接口按关键字分页获取；
  /// 插件本身不需要实现任何歌单接口。
  bool sourceSupportsCustomSheets(String sourceId) {
    final (baseId, _) = splitSourceId(sourceId);
    if (baseId.isEmpty) return false;
    for (final host in _findPluginHostsForSource(sourceId)) {
      if (!host.supportsCustomSheets) continue;
      if (_getSourceIdForHost(host, baseId) == null) continue;
      return true;
    }
    return false;
  }

  /// 该音源是否提供歌单 / 榜单内容。
  ///
  /// 插件只提供搜索与播放地址（落雪脚本就是这样）时没有浏览内容，发现页会
  /// 给出「该音源不提供歌单和榜单」的提示。
  bool sourceHasDiscoverContent(String sourceId) {
    return _findDiscoverHost(sourceId) != null;
  }

  /// 该音源是否提供「推荐歌单」（电台按随机分类取歌依赖它）。
  ///
  /// 只有搜索 / 播放接口的脚本（例如 LX 源）也会出现在音源切换列表里，
  /// 但不能用于电台：它们没有任何歌单分类可取。
  bool sourceSupportsRecommendSheets(String sourceId) {
    return _findDiscoverHost(sourceId, needSheets: true) != null;
  }

  /// 该音源是否是可用于电台随机取歌的「数据源」。
  ///
  /// 只认声明了 `isDataSource` 的插件（网易 / QQ / 酷狗 / 酷我等元数据源）；
  /// bilibili、LX 这类插件源不参与电台的自动随机音源。
  bool isRadioDataSource(String sourceId) {
    final (baseId, _) = splitSourceId(sourceId);
    if (baseId.isEmpty) return false;
    for (final host in _findPluginHostsForSource(sourceId)) {
      if (!host.isDataSource || !host.supportsDiscover) continue;
      if (!host.supportsRecommendSheets) continue;
      if (_getSourceIdForHost(host, baseId) == null) continue;
      return true;
    }
    return false;
  }

  List<SourceInfo> getDiscoverSupportedSources() {
    final sources = <SourceInfo>[];
    final seenIds = <String>{};

    // 插件没有浏览接口（榜单 / 推荐歌单）时，发现页的榜单 / 歌单会是空的，
    // 但这个音源依然可以用于搜索与播放，所以要出现在切换音源列表里，
    // 否则用户在主页就选不到它。
    for (final source in getPluginSupportedSources()) {
      if (seenIds.contains(source.id)) continue;
      seenIds.add(source.id);
      sources.add(source);
    }

    return sources;
  }

  /// 搜索歌单：通过指定音源的 searchPlaylist API 获取真实的歌单搜索结果。
  ///
  /// 搜索页只使用单个音源（默认是发现页正在用的那个），因此这里不再支持
  /// 聚合多个音源的模式。
  Future<List<Playlist>> searchPlaylists(
    String query, {
    required String sourceId,
    int page = 1,
    int limit = 30,
  }) async {
    return (await searchPlaylistsPage(
      query,
      sourceId: sourceId,
      page: page,
      limit: limit,
    )).items;
  }

  Future<PageResult<Playlist>> searchPlaylistsPage(
    String query, {
    required String sourceId,
    int page = 1,
    int limit = 30,
  }) async {
    if (query.isEmpty) return const PageResult(total: 0, isEnd: true);
    return _searchPlaylistsFromPlugins(
      query,
      _canonicalSourceId(sourceId),
      page: page,
      limit: limit,
    );
  }

  /// 插件音源的歌单搜索。
  ///
  /// 参考 [searchCollections] 的插件链路：按音源找到宿主、调用适配器的
  /// `searchPlaylists`、复用推荐歌单的解析（`{isEnd, playlists}` 结构）。
  ///
  /// 插件自己的页大小和 App 的每页条数（[limit]）不一定相同，直接把
  /// 「插件第 N 页」当「App 第 N 页」会在插件页偏小时提前判成没有下一页
  /// （表现为「歌单搜索只有第一页」）。这里按 (sourceId, query) 聚合插件的
  /// 多页结果，保证取满 `page * limit` 条（或插件已到底）再切片，与每页
  /// 固定条数的行为一致。
  Future<PageResult<Playlist>> _searchPlaylistsFromPlugins(
    String query,
    String sourceId, {
    int page = 1,
    int limit = 30,
  }) async {
    final cache = _playlistSearchCache;
    if (cache == null || cache.sourceId != sourceId || cache.query != query) {
      _playlistSearchCache = _PluginPlaylistSearchCache(sourceId, query);
    }
    final c = _playlistSearchCache!;
    final hosts = _findPluginHostsForSource(
      sourceId,
    ).where((host) => host.supportsPlaylistSearch).toList();

    while (!c.isEnd && c.items.length < page * limit) {
      final pageResults = <Playlist>[];
      var anyHostReportedMore = false;
      int? total;
      for (final host in hosts) {
        final pluginSourceId = _getSourceIdForHost(host, sourceId)!;
        final raw = await host
            .searchPlaylists(query, page: c.pluginPage + 1)
            .timeout(const Duration(seconds: 20));
        final appId = _pluginSourceAppId(host, pluginSourceId);
        final result = _parsePluginPlaylistPage(raw, appId);
        pageResults.addAll(result.items);
        total = result.total;
        if (result.isEnd == false) anyHostReportedMore = true;
      }
      // 整轮成功后再推进页码，失败重试仍请求同一插件页。
      c.pluginPage++;
      c.total = hosts.length == 1 ? total ?? c.total : null;
      final before = c.items.length;
      for (final p in pageResults) {
        c.add(p);
      }
      // 终止条件：所有宿主都没报告还有下一页，或这一轮没有新增（接口忽略
      // offset 反复返回同一页 / 真的没数据了）。
      if (!anyHostReportedMore || c.items.length == before) {
        c.isEnd = true;
      }
    }

    final start = (page - 1) * limit;
    final end = c.items.length < page * limit ? c.items.length : page * limit;
    return PageResult(
      items: start >= c.items.length ? const [] : c.items.sublist(start, end),
      total: c.total,
      isEnd: c.isEnd && end >= c.items.length,
    );
  }

  /// 插件歌单搜索的分页聚合缓存（只保留最近一次搜索的）。
  _PluginPlaylistSearchCache? _playlistSearchCache;

  /// 歌单搜索单页直取：只请求插件的第 [page] 页，不做多页聚合。
  ///
  /// 搜索页跳页直达用——点第 N 页只发一次请求，即使插件页比界面页小、
  /// 返回不满一页也接受，绝不把中间页逐页拉一遍。
  Future<PageResult<Playlist>> searchPlaylistsSinglePage(
    String query, {
    required String sourceId,
    int page = 1,
    int limit = 30,
  }) async {
    if (query.isEmpty) return const PageResult(total: 0, isEnd: true);
    final effective = _canonicalSourceId(sourceId);
    final hosts = _findPluginHostsForSource(
      effective,
    ).where((host) => host.supportsPlaylistSearch).toList();

    final items = <Playlist>[];
    final seen = <String>{};
    var isEnd = true;
    int? total;
    Object? lastError;
    for (final host in hosts) {
      final pluginSourceId = _getSourceIdForHost(host, effective);
      if (pluginSourceId == null) continue;
      try {
        final raw = await host
            .searchPlaylists(query, page: page)
            .timeout(const Duration(seconds: 20));
        final appId = _pluginSourceAppId(host, pluginSourceId);
        final result = _parsePluginPlaylistPage(raw, appId);
        for (final p in result.items) {
          if (seen.add(p.id)) items.add(p);
        }
        total = result.total;
        if (result.isEnd == false) isEnd = false;
      } catch (e) {
        lastError = e;
      }
    }
    if (lastError != null && items.isEmpty) throw lastError;
    return PageResult(
      items: items,
      // 插件页不足一页且没报告还有更多时才算到底
      isEnd: isEnd && items.length < limit,
      total: hosts.length == 1 ? total : null,
    );
  }
}

/// 按 (音源, 关键词) 聚合插件歌单搜索的多页结果。
class _PluginPlaylistSearchCache {
  _PluginPlaylistSearchCache(this.sourceId, this.query);

  final String sourceId;
  final String query;

  /// 聚合后的歌单（按 id 去重，保持顺序）。
  final List<Playlist> items = [];
  final Set<String> _ids = <String>{};

  /// 已经取到插件的第几页。
  int pluginPage = 0;

  /// 插件侧是否已经没有更多。
  bool isEnd = false;
  int? total;

  void add(Playlist playlist) {
    if (_ids.add(playlist.id)) items.add(playlist);
  }
}
