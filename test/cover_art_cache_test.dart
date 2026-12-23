import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/shared/services/cover_art_cache.dart';
import 'package:mintmusic/shared/services/cover_image_key.dart';
import 'package:mintmusic/shared/services/cover_load_scheduler.dart';
import 'package:mintmusic/shared/widgets/cover_page_scope.dart';

Uint8List _bytes(int length, [int fill = 7]) =>
    Uint8List(length)..fillRange(0, length, fill);

CoverArtCache _cache({
  int budget = 1000,
  int maxRetainedPages = 1,
  int maxTotalRetainedPages = 1,
  Future<Uint8List?> Function(String url)? loader,
  void Function(CoverImageKey key)? evict,
  DateTime Function()? clock,
}) => CoverArtCache(
  budgetBytes: budget,
  maxRetainedPages: maxRetainedPages,
  maxTotalRetainedPages: maxTotalRetainedPages,
  urlLoader: loader,
  evictDecoded: evict ?? (_) {},
  clock: clock,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('normalizeUrl 压掉多余斜杠', () {
    expect(
      CoverArtCache.normalizeUrl(' https:////host/a.jpg '),
      'https://host/a.jpg',
    );
    expect(CoverArtCache.normalizeUrl('http:///host/a.jpg'), 'http://host/a.jpg');
    expect(CoverArtCache.normalizeUrl('/tmp/a.jpg'), '/tmp/a.jpg');
  });

  test('内存命中时不再调用加载器', () async {
    var calls = 0;
    final cache = _cache(
      loader: (_) async {
        calls++;
        return _bytes(120, 3);
      },
    );
    final put = cache.putEncoded('https://cdn/a.jpg', _bytes(120, 1));
    final hit = await cache.obtain('https://cdn/a.jpg');
    expect(calls, 0);
    expect(identical(hit, put), isTrue);
    expect(hit.encoded[0], 1);
  });

  test('预算只按压缩字节计费，LRU 淘汰到 3/4 水位', () {
    final cache = _cache(budget: 400);
    cache.putEncoded('https://cdn/1.jpg', _bytes(120));
    cache.putEncoded('https://cdn/2.jpg', _bytes(120));
    cache.putEncoded('https://cdn/3.jpg', _bytes(120));
    cache.putEncoded('https://cdn/4.jpg', _bytes(120));
    // 480 > 400：淘汰最旧的直到 <= 300（3/4）。
    expect(cache.byteSize, 240);
    expect(cache.length, 2);
    expect(cache.peekEncoded('https://cdn/1.jpg'), isNull);
    expect(cache.peekEncoded('https://cdn/2.jpg'), isNull);
    expect(cache.peekEncoded('https://cdn/3.jpg'), isNotNull);
    expect(cache.peekEncoded('https://cdn/4.jpg'), isNotNull);
  });

  test('被淘汰的对象有强引用时可以从 gone 表复活', () async {
    var loaderCalls = 0;
    final cache = _cache(
      budget: 240,
      loader: (_) async {
        loaderCalls++;
        return null;
      },
    );
    final a = cache.putEncoded('https://cdn/a.jpg', _bytes(120));
    cache.putEncoded('https://cdn/b.jpg', _bytes(120));
    cache.putEncoded('https://cdn/c.jpg', _bytes(120));
    // 360 > 240 → 淘汰 a、b，只剩 c（120 <= 180）。
    expect(cache.peekEncoded('https://cdn/a.jpg'), isNull);

    // 调用方还持有 a（模拟屏上 widget 仍引用）：不重新加载，原样复活。
    final revived = await cache.obtain('https://cdn/a.jpg');
    expect(loaderCalls, 0);
    expect(identical(revived, a), isTrue);
    expect(cache.peekEncoded('https://cdn/a.jpg'), isNotNull);
  });

  test('同 URL 并发请求只加载一次', () async {
    var calls = 0;
    final cache = _cache(
      loader: (_) async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return _bytes(128, 5);
      },
    );
    final results = await Future.wait([
      cache.obtain('https://cdn/same.jpg'),
      cache.obtain('https://cdn/same.jpg'),
      cache.obtain('https://cdn/same.jpg'),
    ]);
    expect(calls, 1);
    expect(results[1], same(results[0]));
    expect(results[2], same(results[0]));
  });

  test('失败后 5 分钟内不重试，过期后重新加载', () async {
    var now = DateTime(2026, 1, 1);
    var calls = 0;
    final cache = _cache(
      clock: () => now,
      loader: (_) async {
        calls++;
        return null;
      },
    );
    await expectLater(
      cache.obtain('https://cdn/bad.jpg'),
      throwsA(isA<CoverLoadFailed>()),
    );
    expect(calls, 1);
    await expectLater(
      cache.obtain('https://cdn/bad.jpg'),
      throwsA(isA<CoverLoadFailed>()),
    );
    expect(calls, 1);

    now = now.add(const Duration(minutes: 6));
    await expectLater(
      cache.obtain('https://cdn/bad.jpg'),
      throwsA(isA<CoverLoadFailed>()),
    );
    expect(calls, 2);
  });

  test('本地封面 key 不受 100 字节限制', () async {
    final cache = _cache(loader: (_) async => null);
    cache.putEncoded('local:song-1', _bytes(10));
    final art = await cache.obtain('local:song-1');
    expect(art.encoded.length, 10);
  });

  test('invalidate 清掉字节与解码图', () async {
    final evicted = <CoverImageKey>[];
    final cache = _cache(evict: evicted.add);
    cache.putEncoded('local:s1', _bytes(20));
    cache.retainDecoded(
      scope: null,
      key: const CoverImageKey('local:s1', 88),
      completer: OneFrameImageStreamCompleter(
        Future.value(ImageInfo(image: await createTestImage(width: 2, height: 2))),
      ),
    );
    expect(cache.peekEncoded('local:s1'), isNotNull);

    cache.invalidate('local:s1');
    expect(cache.peekEncoded('local:s1'), isNull);
    expect(
      evicted,
      contains(const CoverImageKey('local:s1', 88)),
    );
  });

  group('按页保留 / 释放', () {
    test('只保留当前页，翻页立即释放上一页 / 下一页', () {
      final evicted = <CoverImageKey>[];
      final cache = _cache(evict: evicted.add);
      const k1 = CoverImageKey('https://cdn/p1.jpg', 300);
      const k2 = CoverImageKey('https://cdn/p2.jpg', 300);
      const k3 = CoverImageKey('https://cdn/p3.jpg', 300);

      cache.setPageWindow('discover', 1);
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 1), k1);
      expect(cache.pageCount, 1);
      expect(cache.keysInScope('discover', 1), 1);

      // 切到第 2 页：只保留第 2 页，第 1 页立即释放。
      cache.setPageWindow('discover', 2);
      expect(evicted, [k1]);
      expect(cache.pageCount, 1);
      expect(cache.keysInScope('discover', 1), 0);

      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 2), k2);
      // 再切到第 3 页：第 2 页立即释放，不保留上一页。
      cache.setPageWindow('discover', 3);
      expect(evicted, containsAll([k1, k2]));
      expect(cache.pageCount, 1);
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 3), k3);
      expect(cache.keysInScope('discover', 3), 1);
    });

    test('全局只保留 1 页：另一页面的当前页进来立即释放之前的页', () {
      final evicted = <CoverImageKey>[];
      final cache = _cache(evict: evicted.add);
      const k1 = CoverImageKey('https://cdn/d1.jpg', 300);
      const k2 = CoverImageKey('https://cdn/s1.jpg', 300);

      cache.setPageWindow('discover', 1);
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 1), k1);
      expect(cache.pageCount, 1);

      // 搜索结果页展示自己的当前页：全局上限 1 页，discover 的页被释放。
      cache.setPageWindow('search.songs', 1);
      expect(evicted, contains(k1));
      expect(cache.pageCount, 1);
      expect(cache.keysInScope('discover', 1), 0);
      cache.registerKey(const CoverScopeInfo(owner: 'search.songs', page: 1), k2);
      expect(cache.keysInScope('search.songs', 1), 1);
    });

    test('总上限兜底：超过 maxTotalRetainedPages 时释放最旧的页', () {
      final evicted = <CoverImageKey>[];
      final cache = _cache(
        evict: evicted.add,
        maxRetainedPages: 2,
        maxTotalRetainedPages: 2,
      );
      const kA0 = CoverImageKey('https://cdn/a0.jpg', 300);
      const kA1 = CoverImageKey('https://cdn/a1.jpg', 300);

      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 0), kA0);
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 1), kA1);
      expect(cache.pageCount, 2);

      // 另一个页面进来，总共 3 页 > 上限 2，释放最旧的 discover#0。
      cache.setPageWindow('search.songs', 1);
      expect(cache.pageCount, 2);
      expect(evicted, contains(kA0));
      expect(cache.keysInScope('discover', 0), 0);
      expect(cache.keysInScope('discover', 1), 1);
    });

    test('同一张图挂在两个页上：释放一页不摘另一页还在用的图', () {
      final evicted = <CoverImageKey>[];
      final cache = _cache(
        evict: evicted.add,
        maxRetainedPages: 2,
        maxTotalRetainedPages: 2,
      );
      const shared = CoverImageKey('https://cdn/shared.jpg', 300);

      cache.setPageWindow('discover', 0);
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 0), shared);
      cache.setPageWindow('search.playlists', 0);
      cache.registerKey(
        const CoverScopeInfo(owner: 'search.playlists', page: 0),
        shared,
      );

      cache.releaseOwner('discover');
      expect(evicted, isNot(contains(shared)));

      cache.releaseOwner('search.playlists');
      expect(evicted, contains(shared));
    });

    test('当前页整页解码像素常驻，翻页或页面关闭立即释放', () async {
      final evicted = <CoverImageKey>[];
      final cache = _cache(evict: evicted.add);
      final image = await createTestImage(width: 4, height: 4);
      final completer = OneFrameImageStreamCompleter(
        Future.value(ImageInfo(image: image)),
      );
      const scope = CoverScopeInfo(owner: 'discover', page: 2, paginated: true);
      const key = CoverImageKey('https://cdn/cover.jpg', 300);

      cache.setPageWindow('discover', 2);
      cache.retainDecoded(scope: scope, key: key, completer: completer);
      await Future<void>.delayed(Duration.zero);

      // 当前页：即使 widget 滚出视口 / 监听者归零、ImageCache 的 LRU 把缓存
      // 条目挤掉，retainer 仍然持有同一个 completer（不重解码）。
      expect(cache.lookupRetained(key), same(completer));
      expect(cache.isRetained(key), isTrue);
      expect(cache.retainedCount, 1);
      expect(cache.keysInScope('discover', 2), 1);

      // 同一页再次同步（滚动 / rebuild）：不释放。
      cache.setPageWindow('discover', 2);
      expect(cache.lookupRetained(key), same(completer));
      expect(evicted, isEmpty);

      // 翻到下一页：不再保留上一页，当前页 2 立即释放。
      cache.setPageWindow('discover', 3);
      expect(cache.lookupRetained(key), isNull);
      expect(evicted, contains(key));
      expect(cache.retainedCount, 0);
      expect(cache.pageCount, 1);
    });

    test('非分页页面不启用整页常驻', () async {
      final cache = _cache();
      final image = await createTestImage(width: 4, height: 4);
      final completer = OneFrameImageStreamCompleter(
        Future.value(ImageInfo(image: image)),
      );
      const scope = CoverScopeInfo(owner: 'search.songs', page: 0, paginated: false);
      const key = CoverImageKey('https://cdn/song.jpg', 88);

      cache.setPageWindow('search.songs', 0, paginated: false);
      cache.retainDecoded(scope: scope, key: key, completer: completer);
      await Future<void>.delayed(Duration.zero);

      expect(cache.lookupRetained(key), isNull);
      expect(cache.keysInScope('search.songs', 0), 1);
    });

    test('releaseOwner 释放当前页（页面关闭立即释放解码像素）', () {
      final evicted = <CoverImageKey>[];
      final cache = _cache(evict: evicted.add);
      const k1 = CoverImageKey('https://cdn/a.jpg', 300);
      cache.setPageWindow('search.playlists', 1);
      cache.registerKey(
        const CoverScopeInfo(owner: 'search.playlists', page: 1),
        k1,
      );
      expect(cache.pageCount, 1);

      cache.releaseOwner('search.playlists');
      expect(cache.pageCount, 0);
      expect(evicted, contains(k1));
    });
  });

  group('解码尺寸', () {
    test('展示型大图默认上限 512，网格卡片显式 300', () {
      expect(coverDecodeSideFor(316, 1), 316);
      expect(coverDecodeSideFor(316, 1, maxSide: kCoverCardMaxSide), 300);
      expect(coverDecodeSideFor(316, 2, maxSide: kCoverCardMaxSide), 300);
      expect(coverDecodeSideFor(111, 1), 111);
      expect(coverDecodeSideFor(111, 2), 222);
      expect(coverDecodeSideFor(111, 3), 333);
      expect(coverDecodeSideFor(200, 3), 512);
      expect(coverDecodeSideFor(44, 1), 64);
      expect(coverDecodeSideFor(44, 2), 88);
      expect(coverDecodeSideFor(44, 3), 132);
      expect(coverDecodeSideFor(0, 2), 512);
    });
  });

  group('取消等待', () {
    test('等待在途加载时可取消：立即以 CoverLoadCancelled 结束', () async {
      final gate = Completer<Uint8List?>();
      var calls = 0;
      final cache = CoverArtCache(
        budgetBytes: 1000,
        urlLoader: (_) async {
          calls++;
          return gate.future;
        },
        evictDecoded: (_) {},
      );
      final token = CoverWaitToken();
      final future = cache.obtain('https://cdn/slow.jpg', cancel: token);
      expect(calls, 1);
      token.cancel();
      await expectLater(future, throwsA(isA<CoverLoadCancelled>()));
      // 迟到的失败结果被消化掉，不产生未处理异常。
      gate.complete(null);
      await Future<void>.delayed(Duration.zero);
    });

    test('已取消的 token 直接结束，不入队', () async {
      var calls = 0;
      final cache = CoverArtCache(
        budgetBytes: 1000,
        urlLoader: (_) async {
          calls++;
          return _bytes(120);
        },
        evictDecoded: (_) {},
      );
      final token = CoverWaitToken()..cancel();
      await expectLater(
        cache.obtain('https://cdn/a.jpg', cancel: token),
        throwsA(isA<CoverLoadCancelled>()),
      );
      expect(calls, 0);
    });

    test('被队列挤掉后在等待重试期间取消：立刻结束，不再循环', () async {
      final cache = CoverArtCache(
        budgetBytes: 1000,
        scheduler: CoverLoadScheduler(maxWorkers: 1, maxQueue: 0),
        urlLoader: (_) async => _bytes(120),
        evictDecoded: (_) {},
      );
      final token = CoverWaitToken();
      final future = cache.obtain('https://cdn/x.jpg', cancel: token);
      token.cancel();
      await expectLater(
        future.timeout(const Duration(seconds: 2)),
        throwsA(isA<CoverLoadCancelled>()),
      );
    });
  });

  test('local: 字节不在内存里时由兜底加载器重新取回', () async {
    CoverArtCache.localLoader = (songId) async =>
        songId == 's9' ? _bytes(10) : null;
    addTearDown(() => CoverArtCache.localLoader = null);
    // 不传 urlLoader：走默认加载器（local: 分支用 localLoader 兜底）。
    final cache = CoverArtCache(budgetBytes: 1000, evictDecoded: (_) {});
    final art = await cache.obtain('local:s9');
    expect(art.encoded.length, 10);
    await expectLater(
      cache.obtain('local:missing'),
      throwsA(isA<CoverLoadFailed>()),
    );
  });

  test('force 刷新不会让旧任务删掉新任务的在途登记', () async {
    final gate = Completer<Uint8List?>();
    var calls = 0;
    final cache = CoverArtCache(
      budgetBytes: 1000,
      urlLoader: (_) async {
        calls++;
        if (calls == 1) return gate.future;
        return _bytes(120, 9);
      },
      evictDecoded: (_) {},
    );
    final first = cache.obtain('https://cdn/a.jpg');
    final second = cache.obtain('https://cdn/a.jpg', force: true);
    final third = cache.obtain('https://cdn/a.jpg');
    // 第二次拿到了新结果；第三次应复用第二次的在途任务，不再开第三次下载。
    final results = await Future.wait([second, third]);
    expect(results[1], same(results[0]));
    expect(calls, 2);
    gate.complete(_bytes(120, 1));
    await first;
  });
}