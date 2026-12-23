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

/// 封面等待被取消（卡片已销毁 / 所在页离开窗口）。
///
/// 不是加载失败：调用方静默放弃即可，不要记成坏地址。
class CoverLoadCancelled implements Exception {
  const CoverLoadCancelled();

  @override
  String toString() => 'CoverLoadCancelled';
}

/// 一次封面等待的取消句柄。
///
/// 组件销毁或所在页离开窗口时调用 [cancel]：还在等队列、等重试的请求会
/// 立刻带着 [CoverLoadCancelled] 结束，不再在后台反复重新排队。
class CoverWaitToken {
  bool _cancelled = false;
  final Set<void Function()> _callbacks = <void Function()>{};

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final callbacks = _callbacks.toList();
    _callbacks.clear();
    for (final callback in callbacks) {
      callback();
    }
  }

  void addListener(void Function() callback) {
    if (_cancelled) {
      callback();
      return;
    }
    _callbacks.add(callback);
  }

  void removeListener(void Function() callback) {
    _callbacks.remove(callback);
  }
}

/// 统一的封面内存缓存（全 App 共用一份）。
///
/// * 长期常驻的是**压缩编码字节**（LRU，上限 [budgetBytes]，只按压缩字节计费）；
/// * 被淘汰的对象放进 `_gone` 弱引用表：还有视图/在途请求持有时可以原样复活，
///   没有强引用时由 GC 回收；
/// * 按「页」管理解码像素：登记每页用到的 `(url, decodeSide)`，每个页面
///   （owner）最多保留 [maxRetainedPages] 页，所有页面合计最多
///   [maxTotalRetainedPages] 页；窗口内的分页页整页常驻（见
///   [CoverDecodedRetainer]），窗口外的页 evict 解码图（压缩字节仍在 LRU 里，
///   滚回来直接重解码）。
class CoverArtCache {
  CoverArtCache({
    this.budgetBytes = defaultBudgetBytes,
    this.maxRetainedPages = defaultMaxRetainedPages,
    this.maxTotalRetainedPages = defaultMaxTotalRetainedPages,
    CoverLoadScheduler? scheduler,
    CoverUrlLoader? urlLoader,
    CoverDecodedEvictor? evictDecoded,
    DateTime Function()? clock,
    this.failedTtl = const Duration(minutes: 5),
    this.maxFailedEntries = 128,
  }) : assert(budgetBytes > 0),
       assert(maxRetainedPages > 0),
       assert(maxTotalRetainedPages >= maxRetainedPages),
       scheduler = scheduler ?? CoverLoadScheduler(),
       _urlLoader = urlLoader,
       _evictDecoded = evictDecoded,
       _clock = clock ?? DateTime.now;

  static const int defaultBudgetBytes = 50 << 20;
  static const int defaultMaxRetainedPages = 3;
  static const int defaultMaxTotalRetainedPages = 9;

  /// 单张封面允许的最小字节数（更小的基本是错误页 / 空响应）。
  static const int minBytes = 100;

  /// 由 `CoverImageProvider` 安装：把某张解码图从 Flutter ImageCache 里摘掉。
  static CoverDecodedEvictor? decodedEvictor;

  /// `local:<songId>` 字节的兜底加载器（由 `CoverCacheService` 安装）：
  /// 内存 LRU 淘汰后还能从磁盘缓存 / MediaStore 重新取回来。
  static Future<Uint8List?> Function(String songId)? localLoader;

  /// 全 App 共用的实例。
  static CoverArtCache instance = CoverArtCache();

  /// 压缩字节总预算（只累加压缩字节，不含解码像素）。
  final int budgetBytes;

  /// 每个页面（owner）保留多少页（默认当前页 / 上一页 / 下一页）。
  final int maxRetainedPages;

  /// 所有页面合计最多保留多少页（多个页面同时存活时的全局兜底）。
  final int maxTotalRetainedPages;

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

  static final RegExp _windowsDrivePath = RegExp(r'^[A-Za-z]:[\\/]');

  /// 本地文件路径：POSIX 绝对路径、UNC、file:// 以及 Windows 盘符路径（`C:\...`）。
  static bool isLocalPath(String path) =>
      path.startsWith('/') ||
      path.startsWith('\\\\') ||
      path.startsWith('file://') ||
      _windowsDrivePath.hasMatch(path);

  // ------------------------------------------------------------------ 取字节

  /// 取封面压缩字节：LRU → gone 复活 → 在途合并 → 入 scheduler 队加载。
  ///
  /// [cancel] 取消后立即以 [CoverLoadCancelled] 结束（包括正在等队列 / 等重试
  /// 的场景），不再占用下载池名额。
  Future<CoverArtwork> obtain(
    String url, {
    CoverScopeInfo? scope,
    bool force = false,
    CoverWaitToken? cancel,
  }) async {
    final key = normalizeUrl(url);
    if (key.isEmpty) throw CoverLoadFailed(key, 'empty url');
    if (cancel?.isCancelled ?? false) throw const CoverLoadCancelled();
    if (force) {
      _failed.remove(key);
      _busy.remove(key);
    }
    while (true) {
      if (cancel?.isCancelled ?? false) throw const CoverLoadCancelled();
      final existing = _peekLive(key);
      if (existing != null) return existing;
      if (_isRecentlyFailed(key)) throw CoverLoadFailed(key, 'recently failed');
      final busy = _busy[key] ?? _startLoad(key);
      try {
        return await _raceCancel(busy, cancel);
      } on CoverLoadDropped {
        // 队列满被挤掉：等一会儿重新排队（还在显示的卡片迟早会拿到）；
        // 等待者已经取消的话这里直接结束，不在后台空转。
        await _waitBeforeRetry(cancel);
      }
    }
  }

  /// 登记一次同 URL 合并的在途加载；结束时只删自己登记的条目
  /// （强制刷新会先移除旧条目再登记新条目，旧任务不能把新条目删掉）。
  Future<CoverArtwork> _startLoad(String key) {
    late final Future<CoverArtwork> future;
    future = _loadOnce(key).whenComplete(() {
      if (identical(_busy[key], future)) _busy.remove(key);
    });
    _busy[key] = future;
    return future;
  }

  /// 等待 [future]，期间 [cancel] 被取消就立刻带着 [CoverLoadCancelled] 返回。
  Future<T> _raceCancel<T>(Future<T> future, CoverWaitToken? cancel) {
    if (cancel == null) return future;
    if (cancel.isCancelled) return Future<T>.error(const CoverLoadCancelled());
    final completer = Completer<T>();
    void onCancel() {
      if (!completer.isCompleted) {
        completer.completeError(const CoverLoadCancelled());
      }
    }

    cancel.addListener(onCancel);
    future.then(
      (value) {
        cancel.removeListener(onCancel);
        if (!completer.isCompleted) completer.complete(value);
      },
      onError: (Object e, StackTrace st) {
        cancel.removeListener(onCancel);
        if (!completer.isCompleted) completer.completeError(e, st);
      },
    );
    return completer.future;
  }

  /// 被挤掉后等一会儿再重新排队；等待者可取消。
  Future<void> _waitBeforeRetry(CoverWaitToken? cancel) async {
    const delay = Duration(milliseconds: 120);
    if (cancel == null) {
      await Future<void>.delayed(delay);
      return;
    }
    if (cancel.isCancelled) throw const CoverLoadCancelled();
    final done = Completer<void>();
    void wake() {
      if (!done.isCompleted) done.complete();
    }

    cancel.addListener(wake);
    final timer = Timer(delay, wake);
    await done.future;
    timer.cancel();
    cancel.removeListener(wake);
    if (cancel.isCancelled) throw const CoverLoadCancelled();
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
    }
  }

  Future<Uint8List?> _loadBytes(String key) {
    final loader = _urlLoader ?? _defaultUrlLoader;
    return loader(key);
  }

  static Future<Uint8List?> _defaultUrlLoader(String url) async {
    if (isLocalKey(url)) {
      // 正常由 CoverCacheService 预填；万一被 LRU 淘汰，用它安装的兜底加载器
      // 从磁盘缓存 / MediaStore 重新取回来，避免封面变成加载失败。
      final loader = localLoader;
      if (loader == null) return null;
      try {
        final bytes = await loader(url.substring(6));
        return (bytes == null || bytes.isEmpty) ? null : bytes;
      } catch (e) {
        debugPrint('[CoverArtCache] 本地封面兜底读取失败: $url - $e');
        return null;
      }
    }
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

    // 单次请求取图：响应是图片直接用，是一行图片地址就跟随（不再重复下载一遍）。
    final bytes = await CoverFetcher.fetchCover(url);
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

  /// 切换分页时调用：只保留 `{page-1, page, page+1}`（每个页面最多
/// [maxRetainedPages] 页），其余页立刻释放解码像素。其它页面（owner）的
/// 窗口不受影响，只有超过全局上限 [maxTotalRetainedPages] 时才释放最旧的页。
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
  ///
  /// [onRelease] 在整页离开窗口 / 被释放时调用（用来取消还没完成的加载）。
  void retainDecoded({
    required CoverScopeInfo? scope,
    required CoverImageKey key,
    required ImageStreamCompleter completer,
    void Function()? onRelease,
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
      _retainer.retain(key, completer, onRelease: onRelease);
    }
  }

  ImageStreamCompleter? lookupRetained(CoverImageKey key) =>
      _retainer.lookup(key);

  void releaseRetained(CoverImageKey key) => _retainer.releaseKey(key);

  /// 先按页面（owner）各自限 [maxRetainedPages] 页，再用总上限
  /// [maxTotalRetainedPages] 兜底（超出时按登记顺序释放最旧的页）。
  void _trimScopes() {
    final perOwner = <String, int>{};
    final toRelease = <String>{};
    for (final entry in _pageScopes.entries) {
      final count = (perOwner[entry.value.owner] ?? 0) + 1;
      perOwner[entry.value.owner] = count;
      if (count > maxRetainedPages) toRelease.add(entry.key);
    }
    var remaining = _pageScopes.length - toRelease.length;
    for (final id in _pageScopes.keys) {
      if (remaining <= maxTotalRetainedPages) break;
      if (toRelease.add(id)) remaining--;
    }
    for (final id in toRelease) {
      _releaseScope(id);
    }
  }

  void _releaseScope(String id) {
    final ledger = _pageScopes.remove(id);
    if (ledger == null) return;
    // 同一张图可能同时挂在别的页上（比如同一条结果出现在两个列表）：
    // 还有活着的页在用它就先留着，否则那一页要整张重新解码。
    final stillUsed = <CoverImageKey>{};
    for (final other in _pageScopes.values) {
      stillUsed.addAll(other.keys);
    }
    for (final key in ledger.keys) {
      if (stillUsed.contains(key)) continue;
      _retainer.releaseKey(key);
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
    _busy.clear();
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