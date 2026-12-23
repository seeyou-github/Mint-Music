import 'package:flutter/painting.dart';

import 'cover_image_key.dart';

/// 解码像素的「按页常驻」表。
///
/// 分页页面在页窗口内时，整页图片的解码像素即使滚出视口（widget 被 SliverGrid
/// 回收、监听者归零）也要保留：这里对每张已解码的封面持有
/// `ImageStreamCompleter.keepAlive()` 句柄，使 `ui.Image` 在零监听者时也不释放。
/// 只有当整页离开窗口 / 页面销毁时，[release] 才成对 dispose 句柄。
class CoverDecodedRetainer {
  final Map<CoverImageKey, _RetainedDecoded> _entries = {};

  int get length => _entries.length;

  bool contains(CoverImageKey key) => _entries.containsKey(key);

  Iterable<CoverImageKey> get keys => _entries.keys;

  /// 把已创建的 completer 常驻住（同一 key 重复 retain 只保留第一次）。
  void retain(CoverImageKey key, ImageStreamCompleter completer) {
    if (_entries.containsKey(key)) return;
    _entries[key] = _RetainedDecoded(completer);
  }

  /// 取回常驻的 completer；没有常驻时返回 null（调用方需要重新解码）。
  ImageStreamCompleter? lookup(CoverImageKey key) => _entries[key]?.completer;

  void releaseKey(CoverImageKey key) {
    final entry = _entries.remove(key);
    entry?.handle.dispose();
  }

  void release(Iterable<CoverImageKey> keys) {
    for (final key in keys.toList()) {
      releaseKey(key);
    }
  }

  void clear() {
    for (final entry in _entries.values) {
      entry.handle.dispose();
    }
    _entries.clear();
  }
}

class _RetainedDecoded {
  _RetainedDecoded(this.completer) : handle = completer.keepAlive();

  final ImageStreamCompleter completer;
  final ImageStreamCompleterHandle handle;
}