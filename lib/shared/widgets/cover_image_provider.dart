import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../services/cover_art_cache.dart';
import '../services/cover_image_key.dart';

/// 封面图的 ImageProvider：
///
/// * `ImageCache` 的 key 以 **URL 为准**（`url + decodeSide`），不再用
///   `MemoryImage(bytes)` 的字节对象身份；
/// * 压缩字节统一从 [CoverArtCache] 取（共用缓存 + 5 worker / 队列 20 的
///   [CoverLoadScheduler]）；
/// * 分页窗口内的页通过 `CoverDecodedRetainer` 常驻整页解码像素：即使 widget
///   被回收、ImageCache 的全局 LRU 把缓存项挤掉，滚回来时 `loadImage` 直接返回
///   原来那个 completer，不重新解码；
/// * 每张图带一个 [CoverWaitToken]：使用这个 Provider 的组件销毁 / 换图时调用
///   [cancelWait]，所在页离开窗口时由 retainer 取消等待，被队列挤掉后不会在
///   后台无限重试。
class CoverImageProvider extends ImageProvider<CoverImageProvider> {
  CoverImageProvider(String url, {required this.decodeSide, this.scope})
    : url = CoverArtCache.normalizeUrl(url) {
    _installDecodedEvictor();
  }

  final String url;
  final int decodeSide;

  /// 封面所属页（只用于登记页台账 / 常驻解码像素，不参与 ==）。
  final CoverScopeInfo? scope;

  final CoverWaitToken _waitToken = CoverWaitToken();

  /// 组件销毁 / 换图时调用：取消还在排队或等重试的加载。
  void cancelWait() => _waitToken.cancel();

  static bool _evictorInstalled = false;

  static void _installDecodedEvictor() {
    if (_evictorInstalled) return;
    _evictorInstalled = true;
    CoverArtCache.decodedEvictor = (CoverImageKey key) {
      PaintingBinding.instance.imageCache.evict(
        CoverImageProvider(key.url, decodeSide: key.decodeSide),
        includeLive: false,
      );
    };
  }

  @override
  Future<CoverImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<CoverImageProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    CoverImageProvider key,
    ImageDecoderCallback decode,
  ) {
    final imageKey = CoverImageKey(key.url, key.decodeSide);
    final cache = CoverArtCache.instance;
    final retained = cache.lookupRetained(imageKey);
    if (retained != null) return retained;

    // 分页窗口内的页会整页常驻解码像素：滚出视口时不能取消加载，
    // 只有整页离开窗口（retainer 释放）才取消。
    final keptByPage = key.scope?.paginated ?? false;
    final completer = MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode, key._waitToken),
      scale: 1.0,
      debugLabel: key.url,
    );
    completer.addEphemeralErrorListener((Object error, StackTrace? stackTrace) {
      // 失败 / 被取消的条目不要留在 ImageCache 里：组件重建时重新发起加载。
      scheduleMicrotask(() {
        PaintingBinding.instance.imageCache.evict(this, includeLive: false);
      });
    });
    cache.retainDecoded(
      scope: key.scope,
      key: imageKey,
      completer: completer,
      onRelease: keptByPage ? key._waitToken.cancel : null,
    );
    return completer;
  }

  Future<ui.Codec> _loadAsync(
    CoverImageProvider key,
    ImageDecoderCallback decode,
    CoverWaitToken token,
  ) async {
    final imageKey = CoverImageKey(key.url, key.decodeSide);
    try {
      final art = await CoverArtCache.instance.obtain(
        key.url,
        scope: key.scope,
        cancel: token,
      );
      final buffer = await ui.ImmutableBuffer.fromUint8List(art.encoded);
      final side = key.decodeSide;
      return await decode(
        buffer,
        getTargetSize: (int intrinsicWidth, int intrinsicHeight) {
          final targetWidth = side > intrinsicWidth ? intrinsicWidth : side;
          final targetHeight = side > intrinsicHeight ? intrinsicHeight : side;
          return ui.TargetImageSize(width: targetWidth, height: targetHeight);
        },
      );
    } catch (_) {
      // 解码失败 / 等待被取消：不要继续常驻这个可能不完整的 completer。
      CoverArtCache.instance.releaseRetained(imageKey);
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CoverImageProvider &&
          other.url == url &&
          other.decodeSide == decodeSide;

  @override
  int get hashCode => Object.hash(url, decodeSide);

  @override
  String toString() => 'CoverImageProvider($url, side: $decodeSide)';
}