import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../core/storage/app_database.dart';

/// 基于 SQLite 的图片缓存索引。
///
/// 之前索引是一个 JSON 文件：每新增 / 淘汰一张图片都要把整个文件重写一遍
/// （最多 800 条、几十 KB），浏览页面时写盘很频繁。放进临时库之后，
/// 每次只写一行，浏览时几乎不产生磁盘写入。
class SqliteCacheInfoRepository extends CacheInfoRepository {
  SqliteCacheInfoRepository({this.legacyJsonPath, this.cacheDirectory});

  /// 旧版索引 JSON 文件的路径（首次启动时迁移过来）。
  final String? legacyJsonPath;

  /// 图片缓存目录（`AppData\temp\image_cache`）的绝对路径。
  ///
  /// flutter_cache_manager 3.4.1 删文件时用的是 `io.File(relativePath)`，
  /// 而 relativePath 只是 `<uuid>.jpg` 这样的文件名——它相对进程工作目录解析，
  /// 删不到自定义 FileSystem 写进缓存目录的真实文件。所有删除都汇聚到本类的
  /// [delete] / [deleteAll]，在这里补上目录前缀才能真正删掉图片。
  final String? cacheDirectory;

  /// 容量淘汰时一次删 500 张：缓存涨到上限（2000）后一次删到 1500，
  /// 要再涨回 2000 才会触发下一次，避免每加载一张就删一张、频繁清理。
  static const int maxCleanupPerRun = 500;

  /// 孤儿索引 / 孤儿图片的维护间隔（启动后先做一次，之后每 30 分钟一次）。
  static const Duration maintenanceInterval = Duration(minutes: 30);

  /// 刚落盘的文件保护期：putFile 先建文件再写索引，别把中间态当孤儿删掉。
  static const Duration _writeGracePeriod = Duration(minutes: 5);

  Database? _db;

  /// 本轮清理已选中的 id，避免「超容量」与「过期」两轮重复计数。
  final Set<int> _batchIds = <int>{};
  DateTime _batchStartedAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _batchRemaining = maxCleanupPerRun;

  bool _maintaining = false;
  DateTime _lastMaintenanceAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<Database> _database() async {
    final db = _db;
    if (db != null) return db;
    final appDb = await AppDatabase.instance;
    final database = appDb.cache;
    await database.execute('''
      CREATE TABLE IF NOT EXISTS cache_index (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        cache_key TEXT NOT NULL UNIQUE,
        url TEXT NOT NULL DEFAULT '',
        relative_path TEXT NOT NULL DEFAULT '',
        e_tag TEXT,
        valid_till INTEGER NOT NULL DEFAULT 0,
        length INTEGER,
        touched INTEGER NOT NULL DEFAULT 0
      )
    ''');
    _db = database;
    return database;
  }

  @override
  Future<bool> exists() async {
    try {
      final db = await _database();
      final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM cache_index');
      return ((rows.first['c'] as int?) ?? 0) > 0;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> open() async {
    await _database();
    await _migrateLegacyIndex();
    return true;
  }

  /// 命中的条目多久续期一次「最后使用时间」。
  ///
  /// 每读一次就写一次太浪费：滚动列表时一屏能命中几十张图。一小时一次足够
  /// 让 30 天窗口按真实使用时间滚动，常用的图不会被误删。
  static const Duration _touchInterval = Duration(hours: 1);

  @override
  Future<CacheObject?> get(String key) async {
    final db = await _database();
    final rows = await db.query(
      'cache_index',
      where: 'cache_key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final object = _fromRow(rows.first);
    if (object == null) return null;

    // flutter_cache_manager 只在写入 / 更新时写 touched，读到缓存不会续期。
    // 不在这里续的话，「最后使用时间」永远是下载时间，常用老图也会被淘汰。
    final now = DateTime.now();
    final touched = object.touched;
    if (touched == null || now.difference(touched) >= _touchInterval) {
      try {
        await db.update(
          'cache_index',
          {'touched': now.millisecondsSinceEpoch},
          where: 'id = ?',
          whereArgs: [object.id],
        );
        return CacheObject(
          object.url,
          key: object.key,
          id: object.id,
          relativePath: object.relativePath,
          validTill: object.validTill,
          eTag: object.eTag,
          length: object.length,
          touched: now,
        );
      } catch (_) {
        // 续期失败不影响本次读取。
      }
    }
    return object;
  }

  @override
  Future<CacheObject> insert(
    CacheObject cacheObject, {
    bool setTouchedToNow = true,
  }) async {
    final db = await _database();
    final map = cacheObject.toMap(setTouchedToNow: setTouchedToNow);
    try {
      final id = await db.insert('cache_index', _row(map));
      return _fromDartMap({...map, CacheObject.columnId: id}) ??
          cacheObject.copyWith(id: id);
    } on DatabaseException catch (e) {
      // 同一张封面被多个列表同时请求时，两个协程会同时走到「不存在 → 插入」，
      // 后一个撞上 cache_key 的 UNIQUE 约束。这里改走更新，别把异常丢给
      // flutter_cache_manager —— 它会在每次清理时连着抛几百条。
      if (!e.isUniqueConstraintError()) rethrow;
      final rows = await db.query(
        'cache_index',
        where: 'cache_key = ?',
        whereArgs: [map[CacheObject.columnKey]],
        limit: 1,
      );
      if (rows.isEmpty) rethrow;
      final id = rows.first['id'] as int;
      await db.update(
        'cache_index',
        _row(map),
        where: 'id = ?',
        whereArgs: [id],
      );
      return _fromDartMap({...map, CacheObject.columnId: id}) ??
          cacheObject.copyWith(id: id);
    }
  }

  @override
  Future<int> update(
    CacheObject cacheObject, {
    bool setTouchedToNow = true,
  }) async {
    final id = cacheObject.id;
    if (id == null) return 0;
    final db = await _database();
    final map = cacheObject.toMap(setTouchedToNow: setTouchedToNow);
    return db.update(
      'cache_index',
      _row(map),
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) {
    return cacheObject.id == null ? insert(cacheObject) : update(cacheObject);
  }

  @override
  Future<int> delete(int id) async {
    final db = await _database();
    final rows = await db.query(
      'cache_index',
      columns: ['relative_path'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    final result = await db.delete(
      'cache_index',
      where: 'id = ?',
      whereArgs: [id],
    );
    await _deleteCachedFiles(
      rows.map((row) => (row['relative_path'] as String?) ?? ''),
    );
    return result;
  }

  @override
  Future<int> deleteAll(Iterable<int> ids) async {
    final list = ids.toList(growable: false);
    if (list.isEmpty) return 0;
    final db = await _database();
    var total = 0;
    // SQLite 默认最多 999 个绑定参数，分批删避免超上限。
    const chunkSize = 400;
    for (var start = 0; start < list.length; start += chunkSize) {
      final end = start + chunkSize > list.length ? list.length : start + chunkSize;
      final chunk = list.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.query(
        'cache_index',
        columns: ['relative_path'],
        where: 'id IN ($placeholders)',
        whereArgs: chunk,
      );
      // 一条 DELETE 删完：清理缓存时可能一次淘汰几百条，逐条 delete 会
      // 产生同样数量的语句和事务。
      total += await db.delete(
        'cache_index',
        where: 'id IN ($placeholders)',
        whereArgs: chunk,
      );
      await _deleteCachedFiles(
        rows.map((row) => (row['relative_path'] as String?) ?? ''),
      );
    }
    return total;
  }

  /// 把索引里存的文件名拼成缓存目录下的绝对路径再删。
  ///
  /// 用 [p.basename] 兜底：即使旧索引混进绝对路径或 `..`，也只会删到缓存
  /// 目录里的同名文件，不会误伤别处。
  Future<void> _deleteCachedFiles(Iterable<String> relativePaths) async {
    final dir = cacheDirectory;
    if (dir == null || dir.isEmpty) return;
    for (final relativePath in relativePaths) {
      final trimmed = relativePath.trim();
      if (trimmed.isEmpty) continue;
      final name = p.basename(trimmed);
      if (name.isEmpty || name == '.' || name == '..') continue;
      try {
        final file = File(p.join(dir, name));
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  @override
  Future<List<CacheObject>> getAllObjects() async {
    final db = await _database();
    final rows = await db.query('cache_index');
    return rows.map(_fromRow).whereType<CacheObject>().toList();
  }

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) async {
    // flutter_cache_manager 每次清理都会先调这里：顺手做一次（节流后的）
    // 孤儿索引 / 孤儿图片维护，用户手动删掉文件后索引不会一直悬着。
    _maybeMaintain();
    final all = await getAllObjects();
    all.sort(
      (c1, c2) =>
          (c1.touched ?? DateTime(0)).compareTo(c2.touched ?? DateTime(0)),
    );
    // 达到上限才清理：一次删掉最旧的 500 张，降到 capacity - 500（1500）。
    // 不是「只删超出的几张」——那样缓存会一直卡在 2000，每加载一张就删一张。
    if (all.length < capacity) return <CacheObject>[];
    final count = maxCleanupPerRun < all.length ? maxCleanupPerRun : all.length;
    return _takeBatch(all.getRange(0, count).toList());
  }

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) async {
    final oldestTimestamp = DateTime.now().subtract(maxAge);
    final all = await getAllObjects();
    final old = all
        .where(
          (element) =>
              (element.touched ?? DateTime(0)).isBefore(oldestTimestamp),
        )
        .toList();
    return _takeBatch(old);
  }

  /// 同一轮清理（容量淘汰 + 过期淘汰）合计最多交出 [maxCleanupPerRun] 张，
  /// id 去重，避免两轮重复计数。容量淘汰与过期淘汰共用这一份预算。
  List<CacheObject> _takeBatch(List<CacheObject> candidates) {
    final now = DateTime.now();
    if (now.difference(_batchStartedAt) > const Duration(seconds: 10)) {
      _batchStartedAt = now;
      _batchRemaining = maxCleanupPerRun;
      _batchIds.clear();
    }
    final selected = <CacheObject>[];
    for (final object in candidates) {
      if (selected.length >= _batchRemaining) break;
      final id = object.id;
      if (id != null && !_batchIds.add(id)) continue;
      selected.add(object);
    }
    _batchRemaining -= selected.length;
    return selected;
  }

  void _maybeMaintain() {
    if (_maintaining) return;
    if (DateTime.now().difference(_lastMaintenanceAt) < maintenanceInterval) {
      return;
    }
    unawaited(maintain());
  }

  /// 维护索引与磁盘的一致性：
  /// * **孤儿索引**：索引行在、图片文件被用户 / 外部工具删了 → 删索引行；
  /// * **孤儿图片**：图片在、索引行没了（旧版本删了索引却没删文件）→ 删文件。
  ///
  /// 只在触发缓存清理时按 [maintenanceInterval] 节流执行，孤儿一次性清完，
  /// 不分批；刚落盘 5 分钟内的文件不动，避免误删正在写入的图。
  Future<({int indexes, int files})> maintain({bool force = false}) async {
    if (_maintaining) return (indexes: 0, files: 0);
    final now = DateTime.now();
    if (!force && now.difference(_lastMaintenanceAt) < maintenanceInterval) {
      return (indexes: 0, files: 0);
    }
    final dir = cacheDirectory;
    if (dir == null || dir.isEmpty) return (indexes: 0, files: 0);
    final directory = Directory(dir);
    if (!await directory.exists()) return (indexes: 0, files: 0);

    _maintaining = true;
    _lastMaintenanceAt = now;
    try {
      final db = await _database();
      final rows = await db.query(
        'cache_index',
        columns: ['id', 'relative_path'],
      );
      final indexedNames = <String>{};
      final orphanIds = <int>[];
      for (final row in rows) {
        final id = row['id'] as int?;
        if (id == null) continue;
        final raw = ((row['relative_path'] as String?) ?? '').trim();
        final name = raw.isEmpty ? '' : p.basename(raw);
        if (name.isEmpty || name == '.' || name == '..') {
          orphanIds.add(id);
          continue;
        }
        indexedNames.add(name);
        try {
          if (!await File(p.join(dir, name)).exists()) orphanIds.add(id);
        } catch (_) {
          orphanIds.add(id);
        }
      }

      // 目录里的孤儿文件全部清掉（用户要求触发时一次性清理），
      // 只跳过 5 分钟内刚落盘的，避免误删正在写入的图。
      final candidates = <({File file, DateTime modified})>[];
      await for (final entity in directory.list(
        recursive: false,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!_isCacheImage(name) || indexedNames.contains(name)) continue;
        try {
          final modified = (await entity.stat()).modified;
          if (now.difference(modified) < _writeGracePeriod) continue;
          candidates.add((file: entity, modified: modified));
        } catch (_) {}
      }
      candidates.sort((a, b) => a.modified.compareTo(b.modified));

      var files = 0;
      for (final candidate in candidates) {
        try {
          await candidate.file.delete();
          files++;
        } catch (_) {}
      }

      var indexes = 0;
      for (final id in orphanIds) {
        try {
          await db.delete('cache_index', where: 'id = ?', whereArgs: [id]);
          indexes++;
        } catch (_) {}
      }
      return (indexes: indexes, files: files);
    } catch (_) {
      return (indexes: 0, files: 0);
    } finally {
      _maintaining = false;
    }
  }

  /// 只认缓存管理器写出来的图片扩展名，避免误删目录里其它文件。
  bool _isCacheImage(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0) return false;
    const extensions = {'jpg', 'png', 'webp', 'gif', 'img'};
    return extensions.contains(name.substring(dot + 1).toLowerCase());
  }

  @override
  Future<bool> close() async {
    // 临时库是全局共享的，这里不能真的关闭数据库。
    return false;
  }

  @override
  Future<void> deleteDataFile() async {
    final db = await _database();
    await db.delete('cache_index');
  }

  // ---------------------------------------------------------------- 内部

  Map<String, Object?> _row(Map<String, dynamic> map) {
    return {
      'cache_key': map[CacheObject.columnKey],
      'url': map[CacheObject.columnUrl],
      'relative_path': map[CacheObject.columnPath],
      'e_tag': map[CacheObject.columnETag],
      'valid_till': map[CacheObject.columnValidTill] ?? 0,
      'length': map[CacheObject.columnLength],
      'touched': map[CacheObject.columnTouched] ?? 0,
    };
  }

  /// SQLite 行 → CacheObject。
  ///
  /// **注意列名不是 [CacheObject] 的那一套**：库里是 `id` / `cache_key` /
  /// `relative_path`，而 `CacheObject.columnId` 之类的常量是 `_id` / `key` /
  /// `relativePath`（那套是给 `toMap()` 用的）。之前这里直接用常量取行，
  /// 结果 id 恒为 null、relativePath 恒为空串：
  ///   * 清理缓存时 `_removeCachedFile` 里 `cacheObject.id!` 直接崩
  ///     （一次清理能连抛几百条 Null check operator）；
  ///   * 就算不崩，`io.File('')` 也删不掉任何文件，缓存永远清不掉；
  ///   * validTill 恒为 1970，所有缓存都被当成过期，每次启动都全量清理。
  CacheObject? _fromRow(Map<String, dynamic> row) {
    try {
      final id = row['id'] as int?;
      final key = (row['cache_key'] as String?)?.trim() ?? '';
      if (id == null || key.isEmpty) return null;
      return CacheObject(
        (row['url'] as String?) ?? '',
        key: key,
        relativePath: (row['relative_path'] as String?) ?? '',
        validTill: DateTime.fromMillisecondsSinceEpoch(
          (row['valid_till'] as int?) ?? 0,
        ),
        eTag: row['e_tag'] as String?,
        id: id,
        length: row['length'] as int?,
        touched: DateTime.fromMillisecondsSinceEpoch(
          (row['touched'] as int?) ?? 0,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  /// `CacheObject.toMap()` 的结果（Dart 驼峰键）→ CacheObject。
  CacheObject? _fromDartMap(Map<String, dynamic> map) {
    try {
      return CacheObject(
        (map[CacheObject.columnUrl] as String?) ?? '',
        key: map[CacheObject.columnKey] as String?,
        relativePath: (map[CacheObject.columnPath] as String?) ?? '',
        validTill: DateTime.fromMillisecondsSinceEpoch(
          (map[CacheObject.columnValidTill] as int?) ?? 0,
        ),
        eTag: map[CacheObject.columnETag] as String?,
        id: map[CacheObject.columnId] as int?,
        length: map[CacheObject.columnLength] as int?,
        touched: DateTime.fromMillisecondsSinceEpoch(
          (map[CacheObject.columnTouched] as int?) ?? 0,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  /// 首次启动：把旧版 JSON 索引导入数据库，之后删掉那个文件。
  Future<void> _migrateLegacyIndex() async {
    final path = legacyJsonPath;
    if (path == null || path.isEmpty) return;
    final file = File(path);
    if (!await file.exists()) return;
    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is List && decoded.isNotEmpty) {
        final db = await _database();
        final batch = db.batch();
        for (final element in decoded) {
          if (element is! Map) continue;
          final map = element.map((k, v) => MapEntry('$k', v));
          final key = map[CacheObject.columnKey] ?? map[CacheObject.columnUrl];
          if (key == null) continue;
          batch.insert('cache_index', {
            'cache_key': '$key',
            'url': map[CacheObject.columnUrl] ?? '',
            'relative_path': map[CacheObject.columnPath] ?? '',
            'e_tag': map[CacheObject.columnETag],
            'valid_till': map[CacheObject.columnValidTill] ?? 0,
            'length': map[CacheObject.columnLength],
            'touched': map[CacheObject.columnTouched] ?? 0,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        await batch.commit(noResult: true);
      }
      await file.delete();
    } catch (_) {
      // 迁移失败就保留旧文件，不影响缓存功能
    }
  }
}
