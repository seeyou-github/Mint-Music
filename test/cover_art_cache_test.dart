import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/shared/services/cover_art_cache.dart';
import 'package:mintmusic/shared/services/cover_image_key.dart';
import 'package:mintmusic/shared/widgets/cover_page_scope.dart';

Uint8List _bytes(int length, [int fill = 7]) =>
    Uint8List(length)..fillRange(0, length, fill);

CoverArtCache _cache({
  int budget = 1000,
  int maxRetainedPages = 3,
  Future<Uint8List?> Function(String url)? loader,
  void Function(CoverImageKey key)? evict,
  DateTime Function()? clock,
}) => CoverArtCache(
  budgetBytes: budget,
  maxRetainedPages: maxRetainedPages,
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
    test('窗口只保留 当前页/上一页/下一页，最多三页', () {
      final evicted = <CoverImageKey>[];
      final cache = _cache(evict: evicted.add);
      const k1 = CoverImageKey('https://cdn/p1.jpg', 300);
      const k2 = CoverImageKey('https://cdn/p2.jpg', 300);
      const k3 = CoverImageKey('https://cdn/p3.jpg', 300);

      cache.setPageWindow('discover', 1);
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 1), k1);
      cache.setPageWindow('discover', 2);
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 2), k2);
      expect(cache.pageCount, 3);
      expect(evicted, isEmpty);

      // 切到第 3 页：窗口 {2,3,4}，第 1 页被释放。
      cache.setPageWindow('discover', 3);
      expect(evicted, [k1]);
      expect(cache.pageCount, 3);

      // 再切到第 4 页：窗口 {3,4,5}，第 2 页被释放。
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 3), k3);
      cache.setPageWindow('discover', 4);
      expect(evicted, containsAll([k1, k2]));
      expect(cache.pageCount, 3);
    });

    test('全局最多三页：其它页面进来时挤出最旧的页', () {
      final evicted = <CoverImageKey>[];
      final cache = _cache(evict: evicted.add);
      const k1 = CoverImageKey('https://cdn/d1.jpg', 300);

      cache.setPageWindow('discover', 1);
      cache.registerKey(const CoverScopeInfo(owner: 'discover', page: 1), k1);

      // 另一个页面（搜索结果）占走窗口：discover 的三页全部被挤出。
      cache.setPageWindow('search.songs', 1);
      expect(evicted, contains(k1));
      expect(cache.pageCount, 3);
    });

    test('分页窗口内整页解码像素常驻，滚出视口不释放，离开窗口才释放', () async {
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

      // 即使 widget 滚出视口 / 监听者归零、ImageCache 的 LRU 把缓存条目挤掉，
      // retainer 仍然持有同一个 completer（不重解码）。
      expect(cache.lookupRetained(key), same(completer));
      expect(cache.isRetained(key), isTrue);
      expect(cache.retainedCount, 1);
      expect(cache.keysInScope('discover', 2), 1);

      // 页仍在 3 页窗口内（当前页 3，窗口 {2,3,4}）：不释放。
      cache.setPageWindow('discover', 3);
      expect(cache.lookupRetained(key), same(completer));
      expect(evicted, isEmpty);

      // 离开窗口（当前页 4，窗口 {3,4,5}）：整页才释放。
      cache.setPageWindow('discover', 4);
      expect(cache.lookupRetained(key), isNull);
      expect(evicted, contains(key));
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

    test('releaseOwner 释放页面名下所有页', () {
      final evicted = <CoverImageKey>[];
      final cache = _cache(evict: evicted.add);
      const k1 = CoverImageKey('https://cdn/a.jpg', 300);
      cache.setPageWindow('search.playlists', 1);
      cache.registerKey(
        const CoverScopeInfo(owner: 'search.playlists', page: 1),
        k1,
      );
      expect(cache.pageCount, 3);

      cache.releaseOwner('search.playlists');
      expect(cache.pageCount, 0);
      expect(evicted, contains(k1));
    });
  });

  group('解码尺寸', () {
    test('卡片宽 × dpr，夹在 [64, 300]', () {
      expect(coverDecodeSideFor(316, 1), 300);
      expect(coverDecodeSideFor(316, 2), 300);
      expect(coverDecodeSideFor(111, 1), 111);
      expect(coverDecodeSideFor(111, 2), 222);
      expect(coverDecodeSideFor(111, 3), 300);
      expect(coverDecodeSideFor(44, 1), 64);
      expect(coverDecodeSideFor(44, 2), 88);
      expect(coverDecodeSideFor(44, 3), 132);
      expect(coverDecodeSideFor(0, 2), 300);
    });
  });
}