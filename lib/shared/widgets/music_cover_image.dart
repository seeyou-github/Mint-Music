import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/cover_art_cache.dart';
import '../services/cover_cache_service.dart';
import '../services/cover_fetcher.dart';
import '../services/cover_image_key.dart';
import 'cover_image_provider.dart';
import 'cover_page_scope.dart';

/// 统一的封面图片组件，支持：
/// - HTTP/HTTPS URL（网络图片）
/// - 本地文件路径（如 /data/.../*.jpg）
/// - 无 URL 时通过 CoverCacheService 从 MediaStore 提取（songId + mediaStoreId）
///
/// 所有封面都走统一链路：压缩字节进 `CoverArtCache`（全 App 共用 50MB 预算、
/// 5 worker / 队列 20 的下载池），解码图由 `CoverImageProvider`（key = URL +
/// 解码边长）交给 Flutter ImageCache 存放；分页视图由 `CoverPageScope` 标记
/// 页作用域，仅当前页整页常驻 / 释放解码像素（全局最多 1 页）。
class MusicCoverImage extends StatefulWidget {
  final String? url;
  final String? songId;
  final int? mediaStoreId;

  /// 本地歌曲的音频文件路径（可选）。
  ///
  /// 封面缓存未命中时（扫描发生在标签写入之前 / 缓存被清理），用它现场
  /// 从音频文件里提取内嵌封面并回填缓存——否则「文件明明有封面，播放页
  /// 却不显示」。
  final String? filePath;

  /// 曲库索引里记录的「是否有封面」。
  ///
  /// `false` 表示索引明确记录这首歌没有内嵌封面，此时不再现场读文件兜底。
  /// `null` 表示未知，仍允许兜底提取。
  final bool? hasCover;

  /// 封面缓存未命中时，是否允许现场从 [filePath] 读取音频文件的内嵌封面。
  ///
  /// 默认 **false**：歌曲列表滚动时不能读音频文件（每首无封面的歌都要解析
  /// 一次文件，大文件会把 UI / 磁盘拖垮）。只有播放页这类「当前正在播放
  /// 的单首歌」才传 true，配合 [CoverCacheService.ensureLocalArtwork] 在
  /// 播放时顺便读取一次并写进封面缓存。
  final bool allowFileFallback;
  final double? width;
  final double? height;
  final BoxFit fit;
  final Widget? placeholder;
  final Widget? errorWidget;
  final BorderRadius? borderRadius;

  /// 解码边长（像素）。优先取它；不传时用 [cacheWidth]/[cacheHeight]，
  /// 再不行按 `控件宽 × dpr` 取值（上限 300）。
  final int? decodeSide;
  final int? cacheWidth;
  final int? cacheHeight;
  final FilterQuality filterQuality;

  /// 图片最终加载失败（含响应过小 / 本地读取失败）时回调。
  /// 播放器封面用它触发 getPic 兜底换地址重试，与歌曲列表项行为一致。
  final void Function()? onLoadFailed;

  /// 图片真正取到字节并开始显示时回调（每张图一次），带原始字节。
  /// 背景层用它把「上一张封面」原样冻结住。
  final void Function(Uint8List bytes)? onLoaded;

  const MusicCoverImage({
    super.key,
    this.url,
    this.songId,
    this.mediaStoreId,
    this.filePath,
    this.hasCover,
    this.allowFileFallback = false,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.placeholder,
    this.errorWidget,
    this.borderRadius,
    this.decodeSide,
    this.cacheWidth,
    this.cacheHeight,
    this.filterQuality = FilterQuality.medium,
    this.onLoadFailed,
    this.onLoaded,
  });

  /// 封面被改动（编辑标签页上传 / 删除封面）后调用。
  ///
  /// 清掉这首歌的内存缓存，并让所有已构建的封面组件重新取图。
  static void refresh(String songId) => _MusicCoverImageState.refresh(songId);

  /// 响应体本身就是一行图片地址时，取出那个地址（实现见 [CoverFetcher]）。
  @visibleForTesting
  static String? extractImageUrlFromBody(Uint8List bytes) =>
      CoverFetcher.extractImageUrlFromBody(bytes);

  @override
  State<MusicCoverImage> createState() => _MusicCoverImageState();
}

class _MusicCoverImageState extends State<MusicCoverImage> {
  /// 封面被改动（编辑标签页上传 / 删除封面）后自增，用来让所有封面组件
  /// 丢掉旧字节重新取图 —— 否则列表、播放页会一直显示改动前的封面。
  static int _revision = 0;

  /// 通知所有封面组件：这张封面变了，请重新取图。
  static void refresh(String songId) {
    CoverCacheService().forgetMissingEmbeddedArtwork(songId);
    CoverArtCache.instance.invalidate('local:$songId');
    _revision++;
  }

  /// 当前要显示的图：网络/本地文件 URL，或本地封面的合成 key `local:<songId>`。
  String? _cacheKey;

  /// 本地封面（songId 路径）还在异步取字节。
  bool _localLoading = false;

  /// 本地封面的字节（onLoaded 回调兜底用）。
  Uint8List? _localBytes;

  /// 已经回调过 [MusicCoverImage.onLoaded] 的那张图（避免每次 build 都回调）。
  String? _notifiedLoadedKey;

  /// 已经回调过 [MusicCoverImage.onLoadFailed] 的那张图。
  String? _notifiedFailedKey;

  /// 上一次取图时的全局封面版本号（见 [_MusicCoverImageState.refresh]）。
  int _seenRevision = _MusicCoverImageState._revision;

  /// 当前图片使用的 Provider（跨 rebuild 复用）：销毁 / 换图时取消等待。
  CoverImageProvider? _provider;

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  @override
  void dispose() {
    _cancelProviderWait();
    super.dispose();
  }

  /// 取消当前等待（分页页由页台账统一管理，离开窗口时才取消）。
  void _cancelProviderWait() {
    final provider = _provider;
    if (provider != null && !(provider.scope?.paginated ?? false)) {
      provider.cancelWait();
    }
    _provider = null;
  }

  CoverImageProvider _providerFor(
    String key,
    int side,
    CoverScopeInfo? scope,
  ) {
    final existing = _provider;
    if (existing != null &&
        existing.decodeSide == side &&
        existing.scope == scope &&
        existing.url == CoverArtCache.normalizeUrl(key)) {
      return existing;
    }
    _cancelProviderWait();
    final created = CoverImageProvider(key, decodeSide: side, scope: scope);
    _provider = created;
    return created;
  }

  @override
  void didUpdateWidget(MusicCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.songId != widget.songId ||
        oldWidget.mediaStoreId != widget.mediaStoreId ||
        oldWidget.filePath != widget.filePath ||
        oldWidget.hasCover != widget.hasCover ||
        oldWidget.allowFileFallback != widget.allowFileFallback) {
      _prepare();
      return;
    }
    // 封面被别处改过（上传 / 删除）：重新取图。
    if (_seenRevision != _MusicCoverImageState._revision) {
      _prepare();
    }
  }

  void _prepare() {
    _cancelProviderWait();
    _seenRevision = _MusicCoverImageState._revision;
    _notifiedFailedKey = null;
    _notifiedLoadedKey = null;

    final url = widget.url;
    if (url != null && url.isNotEmpty) {
      _localLoading = false;
      _localBytes = null;
      _cacheKey = url;
      return;
    }

    // Case 1: 无 URL — 从 CoverCacheService 获取（MediaStore 提取 / 桌面端缓存）
    if (widget.songId != null) {
      _cacheKey = null;
      _localLoading = true;
      _localBytes = null;
      unawaited(_loadFromCoverCache(widget.songId!));
      return;
    }

    _cacheKey = null;
    _localLoading = false;
    _localBytes = null;
  }

  Future<void> _loadFromCoverCache(String songId) async {
    final mediaStoreId = widget.mediaStoreId;
    final key = 'local:$songId';
    try {
      final cache = CoverCacheService();
      var bytes =
          CoverArtCache.instance.peekEncoded(key) ??
          await cache.getArtwork(songId, mediaStoreId: mediaStoreId);

      // 缓存未命中但有本地文件：现场提取内嵌封面并回填缓存。
      // 典型场景是「在线歌曲播放中点了下载，随即在本地音乐页播放」——
      // 扫描可能发生在封面写入文件之前，索引里 hasCover=false 且缓存为空。
      //
      // 只有播放页这类单曲场景（allowFileFallback == true）才允许读文件；
      // 列表默认不允许，否则滚动时每首无封面的歌都要解析一次音频文件。
      // 提取本身交给 CoverCacheService：后台 isolate + 并发限制 + 去重 + 负缓存。
      if ((bytes == null || bytes.isEmpty) &&
          widget.allowFileFallback &&
          widget.hasCover != false &&
          widget.filePath != null &&
          widget.filePath!.isNotEmpty) {
        try {
          final artwork = await cache.extractArtworkFromFile(
            songId,
            widget.filePath!,
          );
          if (artwork != null && artwork.isNotEmpty) bytes = artwork;
        } catch (e) {
          debugPrint('[MusicCoverImage] 从音频文件提取封面失败: $e');
        }
      }

      if (!mounted || widget.songId != songId) return;

      if (bytes != null && bytes.isNotEmpty) {
        CoverArtCache.instance.putEncoded(key, bytes);
        setState(() {
          _cacheKey = key;
          _localBytes = bytes;
          _localLoading = false;
        });
        return;
      }
    } catch (e) {
      debugPrint('[MusicCoverImage] CoverCache 加载失败: $songId - $e');
    }
    if (!mounted || widget.songId != songId) return;
    setState(() => _localLoading = false);
    // 和网络封面走 errorBuilder 时一样，通知调用方「确实取不到封面」。
    _notifyFailed(key);
  }

  void _notifyLoaded(String key) {
    if (_notifiedLoadedKey == key) return;
    final onLoaded = widget.onLoaded;
    if (onLoaded == null) return;
    final bytes = _localBytes ?? CoverArtCache.instance.peekEncoded(key);
    if (bytes == null) return;
    _notifiedLoadedKey = key;
    // 取图完成可能伴随 setState，不能在 build 里直接回调（调用方也常
    // setState），推到当前帧结束之后。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) onLoaded(bytes);
    });
  }

  void _notifyFailed(String key) {
    if (_notifiedFailedKey == key) return;
    final onLoadFailed = widget.onLoadFailed;
    if (onLoadFailed == null) return;
    _notifiedFailedKey = key;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) onLoadFailed();
    });
  }

  @override
  Widget build(BuildContext context) {
    final key = _cacheKey;

    // 本地封面还在取字节 / 根本没有封面：占位或错误终态。
    if (key == null) {
      if (_localLoading) {
        return widget.placeholder ?? _buildPlaceholder();
      }
      return widget.errorWidget ?? widget.placeholder ?? _buildPlaceholder();
    }

    final dpr = MediaQuery.maybeOf(context)?.devicePixelRatio ?? 1.0;
    final side =
        widget.decodeSide ??
        widget.cacheWidth ??
        widget.cacheHeight ??
        coverDecodeSideFor(widget.width ?? 0, dpr);
    final scope = CoverPageScope.maybeOf(context)?.info;

    final image = Image(
      image: _providerFor(key, side, scope),
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
      gaplessPlayback: true,
      filterQuality: widget.filterQuality,
      // 取图过程中用 placeholder，**不要**用 errorWidget：errorWidget 是
      // 「确实取不到封面」的终态（如默认封面），加载中显示它会先闪一下默认
      // 封面再换成真封面。
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded || frame != null) {
          _notifyLoaded(key);
          return child;
        }
        return widget.placeholder ?? _buildPlaceholder();
      },
      errorBuilder: (context, error, stackTrace) {
        if (error is CoverLoadCancelled) {
          // 等待被取消（卡片刚被回收又滚回来 / 所在页重排）：不是加载失败，
          // 下一帧重建让 Image 重新发起请求即可。
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() {});
          });
          return widget.placeholder ?? _buildPlaceholder();
        }
        _notifyFailed(key);
        return widget.errorWidget ?? widget.placeholder ?? _buildPlaceholder();
      },
    );

    if (widget.borderRadius != null) {
      return ClipRRect(borderRadius: widget.borderRadius!, child: image);
    }
    return image;
  }

  Widget _buildPlaceholder() {
    if (widget.placeholder != null) return widget.placeholder!;
    final container = Container(
      width: widget.width,
      height: widget.height,
      color: Colors.grey.withValues(alpha: 0.15),
      child: Icon(
        Icons.music_note,
        size: (widget.width ?? 48) * 0.5,
        color: Colors.grey.withValues(alpha: 0.4),
      ),
    );
    if (widget.borderRadius != null) {
      return ClipRRect(borderRadius: widget.borderRadius!, child: container);
    }
    return container;
  }
}