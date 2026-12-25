import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:path/path.dart' as p;

import '../../features/local/data/local_metadata_reader.dart';
import '../../features/player/domain/models/song.dart';
import 'cache_paths.dart';
import 'cover_art_cache.dart';

/// 统一的封面缓存服务，管理内存 LRU 缓存和磁盘持久化缓存。
/// 解决 QueryArtworkWidget 每次独立查询 MediaStore 导致的加载缓慢问题。
class CoverCacheService {
  static final CoverCacheService _instance = CoverCacheService._();
  factory CoverCacheService() => _instance;
  CoverCacheService._() {
    // 本地封面在内存 LRU 里被淘汰后，CoverArtCache 靠这个兜底加载器
    // 从磁盘缓存 / MediaStore 重新取回来（取不到的交给调用方走原有流程）。
    CoverArtCache.localLoader ??= (songId) => getArtwork(songId);
  }

  final OnAudioQuery _audioQuery = OnAudioQuery();

  /// 本地封面在统一封面缓存里的 key 前缀（与网络封面共用一份 50MB 预算）。
  static const String _memoryPrefix = 'local:';

  static String _memoryKey(String songId) => '$_memoryPrefix$songId';

  Uint8List? _memGet(String songId) =>
      CoverArtCache.instance.peekEncoded(_memoryKey(songId));

  void _memPut(String songId, Uint8List bytes) =>
      CoverArtCache.instance.putEncoded(_memoryKey(songId), bytes);

  void _memRemove(String songId) =>
      CoverArtCache.instance.removeEncoded(_memoryKey(songId));

  /// 磁盘缓存目录（懒初始化）
  Directory? _cacheDir;

  /// 正在进行的提取任务，防止重复提取
  final Map<String, Future<Uint8List?>> _pending = {};

  /// 本次运行内已确认「音频文件里没有内嵌封面」的歌曲 id。
  ///
  /// 无封面的歌曲缓存永远是 miss，没有负缓存的话列表每次滚回来都会重新
  /// 解析一遍音频文件（大文件非常伤）。封面被改动时通过 [invalidate] /
  /// [forgetMissingEmbeddedArtwork] 清掉对应项。
  final Set<String> _noEmbeddedArtwork = <String>{};

  /// 正在从音频文件提取封面的任务（按文件路径去重）。
  final Map<String, Future<Uint8List?>> _fileExtractions = {};

  /// 文件提取并发上限：大文件解析吃 I/O，滚动列表时不能让磁盘被打满。
  static const int _maxFileExtractions = 2;
  int _activeFileExtractions = 0;
  final Queue<Completer<void>> _fileExtractionQueue = Queue();

  /// 该歌曲是否已经确认「音频文件里没有内嵌封面」。
  bool isKnownMissingEmbeddedArtwork(String songId) =>
      _noEmbeddedArtwork.contains(songId);

  /// 忘记负缓存（封面被写入 / 删除 / 刷新后允许重新检查）。
  void forgetMissingEmbeddedArtwork(String songId) {
    _noEmbeddedArtwork.remove(songId);
  }

  /// 从本地音频文件里提取内嵌封面并回填缓存。
  ///
  /// 和以前在 UI isolate 上直接 `LocalMetadataReader.read` 不同：
  /// * 解析放在后台 isolate，不卡渲染帧；
  /// * 同一文件并发去重，最多 [_maxFileExtractions] 个任务同时跑；
  /// * 解析不到封面记入负缓存，本次运行内不再重复读这个文件。
  Future<Uint8List?> extractArtworkFromFile(String songId, String filePath) {
    if (_noEmbeddedArtwork.contains(songId)) return Future.value(null);
    final existing = _fileExtractions[filePath];
    if (existing != null) return existing;
    final future = _extractArtworkFromFile(songId, filePath);
    _fileExtractions[filePath] = future;
    return future.whenComplete(() => _fileExtractions.remove(filePath));
  }

  Future<Uint8List?> _extractArtworkFromFile(
    String songId,
    String filePath,
  ) async {
    await _acquireFileExtraction();
    try {
      final metadata = await Isolate.run(
        () => LocalMetadataReader.read(filePath),
      );
      final artwork = metadata.artwork;
      if (artwork == null || artwork.isEmpty) {
        _noEmbeddedArtwork.add(songId);
        return null;
      }
      _putMemCache(songId, artwork);
      unawaited(_writeToDisk(songId, artwork));
      return artwork;
    } catch (e) {
      debugPrint('[CoverCache] 从音频文件提取封面失败 $filePath: $e');
      _noEmbeddedArtwork.add(songId);
      return null;
    } finally {
      _releaseFileExtraction();
    }
  }

  Future<void> _acquireFileExtraction() async {
    if (_activeFileExtractions >= _maxFileExtractions) {
      final waiter = Completer<void>();
      _fileExtractionQueue.add(waiter);
      await waiter.future;
    }
    _activeFileExtractions++;
  }

  void _releaseFileExtraction() {
    _activeFileExtractions--;
    if (_fileExtractionQueue.isNotEmpty) {
      _fileExtractionQueue.removeFirst().complete();
    }
  }

  /// 获取磁盘缓存目录（固定为 `AppData\temp\local_songs_image_cache`）。
  Future<Directory> _getCacheDir() async {
    final cached = _cacheDir;
    // 不再每次 stat 目录：缓存目录被外部删掉时，读取会抛
    // FileSystemException，写入侧（_writeToDisk / ensureDiskFile）负责重建。
    if (cached != null) return cached;
    final dir = await CachePaths.subDirectory(CachePaths.localSongsImageCache);
    _cacheDir = dir;
    return dir;
  }

  /// 磁盘缓存文件路径
  Future<String> _diskPath(String songId) async {
    final dir = await _getCacheDir();
    return '${dir.path}/$songId.jpg';
  }

  /// 从内存缓存获取封面字节
  Uint8List? getFromMemCache(String songId) => _memGet(songId);

  /// 将封面字节放入内存缓存
  void _putMemCache(String songId, Uint8List bytes) => _memPut(songId, bytes);

  /// 获取封面字节数据（内存 → 磁盘 → MediaStore 提取 → 保存）。
  /// [songId] 歌曲唯一 ID
  /// [mediaStoreId] Android MediaStore ID（本地歌曲）
  Future<Uint8List?> getArtwork(String songId, {int? mediaStoreId}) async {
    // 1. 内存缓存命中
    final memHit = getFromMemCache(songId);
    if (memHit != null) return memHit;

    // 2. 磁盘缓存命中
    try {
      final path = await _diskPath(songId);
      // 直接读：先 exists() 会多一次系统调用，滚动列表时几千首就是几千次。
      final bytes = await File(path).readAsBytes();
      if (bytes.isNotEmpty) {
        _putMemCache(songId, bytes);
        return bytes;
      }
    } on FileSystemException {
      // 缓存文件不存在 / 目录被删：正常情况，继续走下面的提取流程。
    } catch (e) {
      debugPrint('[CoverCache] 磁盘读取失败 $songId: $e');
    }

    // 3. 从 MediaStore 提取
    if (mediaStoreId == null) return null;

    // 防止重复提取
    if (_pending.containsKey(songId)) {
      return _pending[songId]!;
    }

    final future = _extractAndCache(songId, mediaStoreId);
    _pending[songId] = future;

    try {
      return await future;
    } finally {
      _pending.remove(songId);
    }
  }

  /// 播放本地歌曲时顺便取一次封面：缓存（内存 / 磁盘 / MediaStore）命中
  /// 直接返回；没有缓存时再从音频文件里提取内嵌封面并回填。
  ///
  /// 列表滚动时不再读文件，封面只在「播放这首歌」时按需读取一次
  /// （提取结果会被负缓存 / 去重，同一首歌不会反复读）。
  Future<Uint8List?> ensureLocalArtwork(Song song) async {
    final filePath = song.filePath;
    if (filePath == null || filePath.isEmpty) return null;
    try {
      final cached = await getArtwork(
        song.id,
        mediaStoreId: song.mediaStoreId,
      );
      if (cached != null && cached.isNotEmpty) return cached;
    } catch (_) {
      // 读缓存失败不挡播放，继续尝试从文件提取。
    }
    return extractArtworkFromFile(song.id, filePath);
  }

  /// 直接缓存封面字节（桌面端从音频文件内嵌封面提取时使用）。
  Future<void> putArtwork(String songId, Uint8List bytes) async {
    if (bytes.isEmpty) return;
    _noEmbeddedArtwork.remove(songId);
    _putMemCache(songId, bytes);
    await _writeToDisk(songId, bytes);
  }

  /// 确保封面已落盘，返回磁盘文件路径；没有封面时返回 null。
  ///
  /// 给系统媒体通知（`MediaItem.artUri`）用：它只认文件路径，不接受内存字节。
  /// 直接复用本地歌曲封面缓存里的 `<歌曲id>.jpg`，不再另外复制一份。
  ///
  /// 与 [getArtwork] 的区别是需要一个**已经写完**的文件：内存命中但磁盘还
  /// 没写（提取时是异步落盘）时，这里补写完再返回。
  Future<String?> ensureDiskFile(String songId, {int? mediaStoreId}) async {
    final path = await _diskPath(songId);
    try {
      // 一次 length() 就够判断「已有有效文件」；不存在会抛
      // FileSystemException，不需要先 exists() 再 length()。
      if (await File(path).length() > 0) return path;
    } on FileSystemException {
      // 尚未落盘，继续往下补写。
    } catch (_) {}

    final bytes = await getArtwork(songId, mediaStoreId: mediaStoreId);
    if (bytes == null || bytes.isEmpty) return null;
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
      return path;
    } catch (e) {
      debugPrint('[CoverCache] 封面落盘失败 $songId: $e');
      return null;
    }
  }

  /// 从 MediaStore 提取封面并缓存到内存 + 磁盘
  Future<Uint8List?> _extractAndCache(String songId, int mediaStoreId) async {
    try {
      final bytes = await _audioQuery.queryArtwork(
        mediaStoreId,
        ArtworkType.AUDIO,
        quality: 100,
        size: 1024,
      );

      if (bytes != null && bytes.isNotEmpty) {
        _putMemCache(songId, bytes);

        // 异步写入磁盘（不阻塞返回）
        _writeToDisk(songId, bytes);

        return bytes;
      }
    } catch (e) {
      debugPrint('[CoverCache] 提取封面失败 $songId: $e');
    }
    return null;
  }

  /// 异步写入磁盘缓存
  Future<void> _writeToDisk(String songId, Uint8List bytes) async {
    try {
      final path = await _diskPath(songId);
      final file = File(path);
      // _getCacheDir 不再每次校验目录存在，写入侧负责兜底重建。
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: false);
    } catch (e) {
      debugPrint('[CoverCache] 磁盘写入失败 $songId: $e');
    }
  }

  /// 批量预加载封面（在后台并发执行，带进度回调）。
  /// 用于本地音乐扫描完成后预热缓存。
  Future<void> preloadBatch(
    List<Song> songs, {
    int concurrency = 8,
    void Function(int completed, int total)? onProgress,
  }) async {
    int completed = 0;
    final total = songs.length;
    final semaphore = _Semaphore(concurrency);

    final futures = <Future<void>>[];
    for (final song in songs) {
      if (song.mediaStoreId == null) {
        completed++;
        continue;
      }
      futures.add(
        semaphore.enter(() async {
          try {
            await getArtwork(song.id, mediaStoreId: song.mediaStoreId);
          } catch (_) {
            // 忽略单首歌曲的错误
          } finally {
            completed++;
            onProgress?.call(completed, total);
            semaphore.leave();
          }
        }),
      );
    }

    await Future.wait(futures);
  }

  /// 检查磁盘缓存是否存在
  Future<bool> hasDiskCache(String songId) async {
    try {
      final path = await _diskPath(songId);
      return await File(path).exists();
    } catch (_) {
      return false;
    }
  }

  /// 使特定歌曲的缓存失效
  void invalidate(String songId) {
    _noEmbeddedArtwork.remove(songId);
    CoverArtCache.instance.invalidate(_memoryKey(songId));
    _diskPath(songId).then((path) {
      File(path).exists().then((exists) {
        if (exists) File(path).delete();
      });
    });
  }

  /// 歌曲 id 变了（本地文件改名）时，把封面缓存从旧 id 迁到新 id。
  ///
  /// 封面是按歌曲 id 存成 `<songId>.jpg` 的，改名后 id 会变（id 是文件路径
  /// 的哈希），不迁移的话封面会凭空消失、得等下次重新提取。
  Future<void> moveArtwork(String oldSongId, String newSongId) async {
    if (oldSongId == newSongId || oldSongId.isEmpty || newSongId.isEmpty) {
      return;
    }
    try {
      final bytes = getFromMemCache(oldSongId);
      if (bytes != null) {
        _putMemCache(newSongId, bytes);
        _memRemove(oldSongId);
      }
      final oldFile = File(await _diskPath(oldSongId));
      if (!await oldFile.exists()) return;
      final newFile = File(await _diskPath(newSongId));
      try {
        await newFile.parent.create(recursive: true);
        await oldFile.rename(newFile.path);
      } catch (_) {
        // 跨卷 / 被占用时退化为「读出来再写一份」。
        final data = await oldFile.readAsBytes();
        await newFile.writeAsBytes(data, flush: false);
        await oldFile.delete();
      }
    } catch (e) {
      debugPrint('[CoverCache] 封面迁移失败 $oldSongId -> $newSongId: $e');
    }
  }

  /// 删除「已经不属于任何本地歌曲」的封面图片，返回删除数量。
  ///
  /// 本地歌曲被移出扫描目录、音频文件被删掉之后，对应的 `<歌曲id>.jpg` 不会
  /// 再有人读取，留着只会占空间。以当前本地歌曲列表的 id 为准做差集。
  ///
  /// 只处理本缓存目录里的 `.jpg`（[putArtwork] / [getArtwork] 写出的唯一格式），
  /// 半成品临时文件不碰。
  Future<int> pruneToSongIds(Iterable<String> liveSongIds) async {
    var removed = 0;
    try {
      final live = liveSongIds.toSet();
      final dir = await _getCacheDir();
      if (!await dir.exists()) return 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (name.endsWith('.part') || name.endsWith('.tmp')) continue;
        final lower = name.toLowerCase();
        if (!lower.endsWith('.jpg')) continue;
        final songId = name.substring(0, name.length - 4);
        if (live.contains(songId)) continue;
        try {
          await entity.delete();
          CoverArtCache.instance.invalidate(_memoryKey(songId));
          removed++;
        } catch (_) {
          // 单个文件删不掉（被占用）就留给下次扫描。
        }
      }
      if (removed > 0) {
        debugPrint('[CoverCache] 清理无主封面 $removed 张');
      }
    } catch (e) {
      debugPrint('[CoverCache] 清理无主封面失败: $e');
    }
    return removed;
  }

  /// 清除所有缓存
  Future<void> clearAll() async {
    _noEmbeddedArtwork.clear();
    CoverArtCache.instance.invalidateLocalKeys();
    try {
      final dir = await _getCacheDir();
      if (await dir.exists()) {
        await dir.delete(recursive: true);
        await dir.create(recursive: true);
      }
    } catch (e) {
      debugPrint('[CoverCache] 清除缓存失败: $e');
    }
  }

  /// 获取磁盘缓存大小（字节）
  Future<int> getDiskCacheSize() async {
    try {
      final dir = await _getCacheDir();
      if (!await dir.exists()) return 0;
      int size = 0;
      await for (final entity in dir.list()) {
        if (entity is File) {
          size += await entity.length();
        }
      }
      return size;
    } catch (_) {
      return 0;
    }
  }
}

/// 简单的信号量，控制并发数
class _Semaphore {
  final int _maxCount;
  int _currentCount = 0;
  final Queue<Completer<void>> _queue = Queue();

  _Semaphore(this._maxCount);

  Future<void> enter(Future<void> Function() task) async {
    if (_currentCount >= _maxCount) {
      final completer = Completer<void>();
      _queue.add(completer);
      await completer.future;
    }
    _currentCount++;
    try {
      return await task();
    } finally {
      _currentCount--;
    }
  }

  void leave() {
    if (_queue.isNotEmpty) {
      _queue.removeFirst().complete();
    }
  }
}
