import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show ImageStreamCompleter;

import 'app_image_cache.dart';
import 'cover_decoded_retainer.dart';
import 'cover_fetcher.dart';
import 'cover_image_key.dart';
import 'cover_load_scheduler.dart';

/// 封面加载失败（下载不到 / 字节为空 / 最近刚失败过）。
class CoverLoadFailed implements Exception {
  const CoverLoadFailed(this.url, this.reason);

  final String url;
  final String reason;

  @override
  String toString() => 'CoverLoadFailed($url: $reason)';
}

typedef CoverUrlLoader = Future<Uint8List?> Function(String url);
typedef CoverDecodedEvictor = void Function(CoverImageKey key);

/// 统一的封面内存缓存（全 App 共用一份）。
///
/// * 长期常驻的是**压缩编码字节**（LRU，上限 [budgetBytes]，只按压缩字节计费）；
/// * 被淘汰的对象放进 `_gone` 弱引用表：还有视图/在途请求持有时可以原样复活，
///   没有强引用时由 GC 回收；
/// * 按「页」管理解码像素：登记每页用到的 `(url, decodeSide)`，窗口最多保留
///   [maxRetainedPages] 页；窗口内的分页页整页常驻（见 [CoverDecodedRetainer]），
///   窗口外的页 evict 解码图（压缩字节仍在 LRU 里，滚回来直接重解码）。
class CoverArtCache {
  CoverArtCache({
    this.budgetBytes = defaultBudgetBytes,
    this.maxRetainedPages = defaultMaxRetainedPages,
    CoverLoadScheduler? scheduler,
    CoverUrlLoader? urlLoader,
    CoverDecodedEvictor? evictDecoded,
    DateTime Function()? clock,
    this.failedTtl = const Duration(minutes: 5),
    this.maxFailedEntries = 128,
  }) : assert(budgetBytes > 0),
       assert(maxRetainedPages > 0),
       scheduler = scheduler ?? CoverLoadScheduler(),
       _urlLoader = urlLoader,
       _evictDecoded = evictDecoded,
       _clock = clock ?? DateTime.now;

  static const int defaultBudgetBytes = 50 << 20;
  static const int defaultMaxRetainedPages = 3;

  /// 单张封面允许的最小字节数（更小的基本是错误页 / 空响应）。
  static const int minBytes = 100;

  /// 由 `CoverImageProvider` 安装：把某张解码图从 Flutter ImageCache 里摘掉。
  static CoverDecodedEvictor? decodedEvictor;

  /// 全 App 共用的实例。
  static CoverArtCache instance = CoverArtCache();

  /// 压缩字节总预算（只累加压缩字节，不含解码像素）。
  final int budgetBytes;

  /// 解码像素最多保留多少页（默认当前页 / 上一页 / 下一页）。
  final int maxRetainedPages;

  final CoverLoadScheduler scheduler;
  final Duration failedTtl;
  final int maxFailedEntries;

  final CoverUrlLoader? _urlLoader;
  final CoverDecodedEvictor? _evictDecoded;
  final DateTime Function() _clock;

  /// 压缩字节 LRU（head 最旧）。
  final LinkedHashMap<String, CoverArtwork> _art =
      LinkedHashMap<String, CoverArtwork>();

  /// 被淘汰但可能仍被视图持有的对象（弱引用，可复活）。
  final Map<String, WeakReference<CoverArtwork>> _gone =
      <String, WeakReference<CoverArtwork>>{};

  /// 同 URL 在途请求合并。
  final Map<String, Future<CoverArtwork>> _busy =
      <String, Future<CoverArtwork>>{};

  /// 最近失败的地址（5 分钟 TTL）。
  final LinkedHashMap<String, DateTime> _failed = LinkedHashMap<String, DateTime>();

  /// 页台账：scopeId('owner#page') → 该页用到的所有 (url, decodeSide)。
  final LinkedHashMap<String, _PageLedger> _pageScopes =
      LinkedHashMap<String, _PageLedger>();

  /// 每张图请求过哪些解码边长（只用于 invalidate 时从 ImageCache 里摘干净）。
  final Map<String, Set<int>> _decodedSides = <String, Set<int>>{};

  final CoverDecodedRetainer _retainer = CoverDecodedRetainer();

  int _bytes = 0;
  int _tick = 0;

  // ------------------------------------------------------------------ 状态

  int get byteSize => _bytes;
  int get length => _art.length;
  int get goneCount => _gone.length;
  int get failedCount => _failed.length;
  int get pageCount => _pageScopes.length;
  int get retainedCount => _retainer.length;
  int get busyCount => _busy.length;

  /// 某页台账里登记了多少个封面 key（测试与调试用）。
  int keysInScope(String owner, int page) =>
      _pageScopes[_scopeId(owner, page)]?.keys.length ?? 0;

  bool isRetained(CoverImageKey key) => _retainer.contains(key);

  // ------------------------------------------------------------------ URL

  /// 规范化图片地址：去掉首尾空白、压掉插件拼出的多余斜杠（`https:////host/x.jpg`）。
  static String normalizeUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed.replaceFirstMapped(
        RegExp(r'^(https?:)/+'),
        (match) => '${match[1]}//',
      );
    }
    return trimmed;
  }

  static bool isLocalKey(String key) => key.startsWith('local:');

  static bool isLocalPath(String path) =>
      path.startsWith('/') ||
      path.startsWith('\\\\') ||
      path.startsWith('file://');

  // ------------------------------------------------------------------ 取字节

  /// 取封面压缩字节：LRU → gone 复活 → 在途合并 → 入 scheduler 队加载。
  Future<CoverArtwork> obtain(
    String url, {
    CoverScopeInfo? scope,
    bool force = false,
  }) async {
    final key = normalizeUrl(url);
    if (key.isEmpty) throw CoverLoadFailed(key, 'empty url');
    if (force) {
      _failed.remove(key);
      _busy.remove(key);
    }
    while (true) {
      final existing = _peekLive(key);
      if (existing != null) return existing;
      if (_isRecentlyFailed(key)) throw CoverLoadFailed(key, 'recently failed');
      var busy = _busy[key];
      if (busy == null) {
        busy = _loadOnce(key);
        _busy[key] = busy;
      }
      try {
        return await busy;
      } on CoverLoadDropped {
        // 队列满被挤掉：等一会儿重新排队（还在显示的卡片迟早会拿到）。
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
    }
  }

  /// 直接写入压缩字节（本地封面 / 已拿到的字节）。
  CoverArtwork putEncoded(String url, Uint8List bytes) =>
      _insert(normalizeUrl(url), bytes);

  /// 只查看内存 LRU 里有没有这张图的压缩字节（不触发加载、不复活 gone 表）。
  Uint8List? peekEncoded(String url) => _art[normalizeUrl(url)]?.encoded;

  /// 只移除内存里的压缩字节（不碰磁盘缓存、不碰解码图）。
  void removeEncoded(String url) {
    final key = normalizeUrl(url);
    final old = _art.remove(key);
    if (old != null) _bytes -= old.billedSize;
    _gone.remove(key);
    _failed.remove(key);
    for (final ledger in _pageScopes.values) {
      ledger.keys.removeWhere((k) => k.url == key);
    }
  }

  /// 清掉所有本地封面（`local:<songId>`）的内存字节与解码图。
  void invalidateLocalKeys() {
    final urls = <String>{
      ..._art.keys.where(isLocalKey),
      ..._decodedSides.keys.where(isLocalKey),
      for (final ledger in _pageScopes.values)
        for (final key in ledger.keys)
          if (isLocalKey(key.url)) key.url,
    };
    for (final url in urls) {
      invalidate(url);
    }
  }

  /// 封面内容变了（编辑标签上传 / 删除封面）：清掉字节 + 压掉的解码图。
  void invalidate(String url) {
    final key = normalizeUrl(url);
    removeEncoded(key);
    final sides = _decodedSides.remove(key);
    if (sides == null) return;
    for (final side in sides) {
      final imageKey = CoverImageKey(key, side);
      _retainer.releaseKey(imageKey);
      _evictDecodedKey(imageKey);
    }
  }

  Future<CoverArtwork> _loadOnce(String key) async {
    try {
      final bytes = await scheduler.schedule(key, () => _loadBytes(key));
      if (bytes == null || bytes.isEmpty) {
        throw CoverLoadFailed(key, 'empty bytes');
      }
      if (!isLocalKey(key) && bytes.length < minBytes) {
        throw CoverLoadFailed(key, 'too small');
      }
      return _insert(key, bytes);
    } on CoverLoadDropped {
      rethrow;
    } catch (e) {
      _recordFailure(key);
      rethrow;
    } finally {
      _busy.remove(key);
    }
  }

  Future<Uint8List?> _loadBytes(String key) {
    final loader = _urlLoader ?? _defaultUrlLoader;
    return loader(key);
  }

  static Future<Uint8List?> _defaultUrlLoader(String url) async {
    if (isLocalKey(url)) return null; // local: 由 CoverCacheService 预填
    if (isLocalPath(url)) {
      try {
        var path = url;
        if (path.startsWith('file://')) path = path.substring(7);
        final file = File(path);
        if (!await file.exists()) return null;
        final bytes = await file.readAsBytes();
        return bytes.isEmpty ? null : bytes;
      } catch (e) {
        debugPrint('[CoverArtCache] 本地文件读取失败: $url - $e');
        return null;
      }
    }

    final cached = await AppImageCache.read(url);
    if (cached != null && cached.length >= minBytes) return cached;

    var bytes = await CoverFetcher.fetch(url);
    // 有些封面接口返回的不是图片，而是一行纯文本的图片地址。
    bytes ??= await CoverFetcher.fetchFollowingTextUrl(url);
    if (bytes == null || bytes.length < minBytes) return null;
    unawaited(AppImageCache.write(url, bytes));
    return bytes;
  }

  CoverArtwork _insert(String url, Uint8List bytes) {
    final old = _art.remove(url);
    if (old != null) _bytes -= old.billedSize;
    _gone.remove(url);
    _failed.remove(url);
    final art = CoverArtwork(url, bytes, ++_tick);
    _art[url] = art;
    _bytes += art.billedSize;
    _trim();
    return art;
  }

  CoverArtwork? _peekLive(String url) {
    final hit = _art.remove(url);
    if (hit != null) {
      hit.used = ++_tick;
      _art[url] = hit;
      return hit;
    }
    final weak = _gone.remove(url);
    if (weak == null) return null;
    final revived = weak.target;
    if (revived == null) return null;
    revived.used = ++_tick;
    _art[url] = revived;
    _bytes += revived.billedSize;
    _trim();
    return revived;
  }

  void _trim() {
    _cleanupGone();
    if (_bytes <= budgetBytes) return;
    // 留 25% 余量，避免每插一张就淘汰一张。
    final floor = budgetBytes * 3 ~/ 4;
    while (_art.isNotEmpty && _bytes > floor) {
      final key = _art.keys.first;
      final art = _art.remove(key)!;
      _bytes -= art.billedSize;
      _gone[key] = WeakReference<CoverArtwork>(art);
    }
  }

  void _cleanupGone() {
    _gone.removeWhere((_, weak) => weak.target == null);
  }

  bool _isRecentlyFailed(String url) {
    final at = _failed[url];
    if (at == null) return false;
    if (_clock().difference(at) >= failedTtl) {
      _failed.remove(url);
      return false;
    }
    return true;
  }

  void _recordFailure(String url) {
    _failed.remove(url);
    _failed[url] = _clock();
    while (_failed.length > maxFailedEntries) {
      _failed.remove(_failed.keys.first);
    }
  }

  // ------------------------------------------------------------------ 按页

  static String _scopeId(String owner, int page) => '$owner#$page';

  /// 切换分页时调用：只保留 `{page-1, page, page+1}`（全局最多
  /// [maxRetainedPages] 页），其余页立刻释放解码像素。
  void setPageWindow(String owner, int page, {bool paginated = true}) {
    final desired = <int>[if (page - 1 >= 0) page - 1, page, page + 1];

    final stale = <String>[];
    for (final entry in _pageScopes.entries) {
      if (entry.value.owner == owner && !desired.contains(entry.value.page)) {
        stale.add(entry.key);
      }
    }
    for (final id in stale) {
      _releaseScope(id);
    }

    // 让窗口内的页成为最近使用；当前页最后 touch（最不容易被挤出）。
    final touchOrder = <int>[
      ...desired.where((p) => p != page),
      page,
    ];
    for (final p in touchOrder) {
      final id = _scopeId(owner, p);
      final ledger =
          _pageScopes.remove(id) ?? _PageLedger(owner, p, paginated);
      ledger.paginated = paginated;
      _pageScopes[id] = ledger;
    }
    _trimScopes();
  }

  /// 释放某个页面（整屏销毁 / 换分类 / 换搜索词）名下的所有页。
  void releaseOwner(String owner) {
    final ids = <String>[];
    for (final entry in _pageScopes.entries) {
      if (entry.value.owner == owner) ids.add(entry.key);
    }
    for (final id in ids) {
      _releaseScope(id);
    }
  }

  /// 同 [releaseOwner]，语义上用于「内容整批换了」。
  void resetOwner(String owner) => releaseOwner(owner);

  /// 某个封面组件取图时登记它属于哪一页。
  void registerKey(CoverScopeInfo scope, CoverImageKey key) {
    final id = scope.id;
    final ledger =
        _pageScopes.remove(id) ?? _PageLedger(scope.owner, scope.page, scope.paginated);
    ledger.paginated = scope.paginated;
    ledger.keys.add(key);
    _pageScopes[id] = ledger;
    _trimScopes();
  }

  /// 解码出了新图：记录边（供 invalidate 用）；分页窗口内的页常驻整页解码像素。
  void retainDecoded({
    required CoverScopeInfo? scope,
    required CoverImageKey key,
    required ImageStreamCompleter completer,
  }) {
    final sides = _decodedSides.putIfAbsent(key.url, () => <int>{});
    sides.add(key.decodeSide);
    if (_decodedSides.length > 2048) {
      final first = _decodedSides.keys.first;
      if (first != key.url) _decodedSides.remove(first);
    }
    if (scope == null) return;
    registerKey(scope, key);
    final ledger = _pageScopes[scope.id];
    if (ledger != null && ledger.paginated) {
      _retainer.retain(key, completer);
    }
  }

  ImageStreamCompleter? lookupRetained(CoverImageKey key) =>
      _retainer.lookup(key);

  void releaseRetained(CoverImageKey key) => _retainer.releaseKey(key);

  void _trimScopes() {
    while (_pageScopes.length > maxRetainedPages) {
      _releaseScope(_pageScopes.keys.first);
    }
  }

  void _releaseScope(String id) {
    final ledger = _pageScopes.remove(id);
    if (ledger == null) return;
    final keys = ledger.keys.toList();
    _retainer.release(keys);
    for (final key in keys) {
      _evictDecodedKey(key);
    }
  }

  void _evictDecodedKey(CoverImageKey key) {
    final evictor = _evictDecoded ?? decodedEvictor;
    evictor?.call(key);
  }

  /// 清空内存缓存与所有页台账（设置里「清除缓存」等场景）。
  void clear() {
    final ids = _pageScopes.keys.toList();
    for (final id in ids) {
      _releaseScope(id);
    }
    _art.clear();
    _gone.clear();
    _failed.clear();
    _decodedSides.clear();
    _retainer.clear();
    _bytes = 0;
  }
}

/// 压缩编码字节的缓存项。
class CoverArtwork {
  CoverArtwork(this.url, this.encoded, this.used);

  final String url;

  /// 压缩编码字节（JPEG/PNG/WebP…），缓存预算只按它计费。
  final Uint8List encoded;

  /// LRU 访问序号。
  int used;

  int get billedSize => encoded.length;
}

class _PageLedger {
  _PageLedger(this.owner, this.page, this.paginated);

  final String owner;
  final int page;
  bool paginated;
  final Set<CoverImageKey> keys = <CoverImageKey>{};
}