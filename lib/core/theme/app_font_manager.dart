import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:path/path.dart' as p;

import '../platform/app_paths.dart';
import '../storage/app_preferences.dart';
import 'system_fonts.dart';

/// 导入到应用的字体。
class AppFont {
  /// 字体族名（与文件名一致，导入后作为 `fontFamily` 使用）。
  final String family;

  /// 存放的文件名（位于应用字体目录下）。
  final String fileName;

  const AppFont({required this.family, required this.fileName});

  Map<String, dynamic> toJson() => {'family': family, 'fileName': fileName};

  factory AppFont.fromJson(Map<String, dynamic> json) {
    return AppFont(
      family: json['family']?.toString() ?? '',
      fileName: json['fileName']?.toString() ?? '',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AppFont && other.family == family && other.fileName == fileName;

  @override
  int get hashCode => Object.hash(family, fileName);
}

/// 应用字体管理：导入 / 注册 / 选择 / 删除字体文件。
///
/// 字体文件会被复制到应用支持目录下的 `fonts` 子目录，并用 [FontLoader]
/// 注册到 Flutter 引擎，之后在「设置 - 外观设置 - 应用字体」里选择其中一个
/// 作为应用字体（也可以恢复默认字体）。
class AppFontManager {
  AppFontManager._();

  static final AppFontManager instance = AppFontManager._();

  static const String _listKey = 'app_font_list';
  static const String _selectedKey = 'app_font_selected';

  /// 支持导入的字体文件后缀。
  static const List<String> supportedExtensions = ['ttf', 'otf', 'ttc'];

  /// 随安装包内置的字体（无需导入即可使用）。
  ///
  /// 目前只内置 `SourceHanSerif`：思源宋体（**应用默认字体**）。
  /// 其它字体通过「导入字体文件」或「系统字体」选择。
  ///
  /// [asset] 是相对 `flutter_assets` 的资源路径，Windows 端桌面歌词需要
  /// 用它把字体注册进原生侧。
  static const List<({String family, String label, String asset})>
  bundledFonts = [
    (
      family: 'SourceHanSerif',
      label: '思源宋体',
      asset: 'assets/fonts/SourceHanSerif.otf',
    ),
  ];

  /// 「系统默认字体」对应的字体族名。
  ///
  /// 这个族名并没有注册到引擎（Windows / Android 上都不存在），Flutter 会
  /// 回退到平台默认字体，所以它就是「用系统字体渲染」的意思。
  static const String systemFontFamily = 'PingFangSC';

  final List<AppFont> _fonts = [];
  List<String> _systemFonts = const <String>[];
  bool _systemFontsLoaded = false;
  Future<List<String>>? _systemFontsLoading;
  String? _selectedFamily;
  bool _loaded = false;

  /// 已导入的字体列表。
  List<AppFont> get fonts => List.unmodifiable(_fonts);

  /// 系统已安装字体族列表（Windows / Android）。
  List<String> get systemFonts => List.unmodifiable(_systemFonts);

  /// 读取并缓存系统已安装字体族（重复调用复用同一结果）。
  Future<List<String>> loadSystemFonts({bool refresh = false}) {
    if (!refresh && _systemFontsLoaded) {
      return Future.value(_systemFonts);
    }
    if (!refresh && _systemFontsLoading != null) {
      return _systemFontsLoading!;
    }
    final future = SystemFonts.list().then((fonts) {
      _systemFonts = List<String>.unmodifiable(fonts);
      _systemFontsLoaded = true;
      _systemFontsLoading = null;
      return _systemFonts;
    });
    _systemFontsLoading = future;
    return future;
  }

  /// 设置里保存的字体清单（不检查文件、不注册引擎）。
  ///
  /// 备份还原时用它对比还原前后仍在使用的字体文件，清理被覆盖掉的旧字体。
  static List<AppFont> savedFonts(AppPreferences prefs) {
    final raw = prefs.getStringList(_listKey) ?? const <String>[];
    final fonts = <AppFont>[];
    for (final item in raw) {
      try {
        final decoded = jsonDecode(item);
        if (decoded is Map) {
          final font = AppFont.fromJson(Map<String, dynamic>.from(decoded));
          if (font.fileName.trim().isNotEmpty) fonts.add(font);
        }
      } catch (_) {
        // 单条损坏跳过，和 [load] 保持一致。
      }
    }
    return fonts;
  }

  /// 当前选中的字体族（null = 使用默认字体）。
  String? get selectedFamily => _selectedFamily;

  /// 字体文件的存放目录。
  Future<Directory> fontDirectory() async {
    final dir = await AppPaths.fontDirectory();
    await _migrateLegacyFonts(dir);
    return dir;
  }

  /// 把旧版字体目录（漫游 AppData 下的 `fonts`）里的字体复制过来。
  ///
  /// 字体清单存在设置里（会随设置一起迁移），字体文件也要一起搬过去，
  /// 否则导入过的字体会因为找不到文件而无法使用。
  Future<void> _migrateLegacyFonts(Directory target) async {
    if (!Platform.isWindows) return;
    try {
      // 直接拼旧目录的路径，不调用 path_provider：否则只是读旧字体就会在
      // 系统漫游目录里创建出一个空文件夹。
      final legacyRoot = AppPaths.legacySupportDirectoryPath;
      if (legacyRoot == null) return;
      final legacyDir = Directory(p.join(legacyRoot, 'fonts'));
      if (!await legacyDir.exists()) return;
      if (legacyDir.path == target.path) return;

      final files = legacyDir
          .listSync(followLinks: false)
          .whereType<File>()
          .toList();
      if (files.isEmpty) return;
      for (final file in files) {
        final dest = File(p.join(target.path, p.basename(file.path)));
        if (await dest.exists()) continue;
        await file.copy(dest.path);
      }
      print('[AppFontManager] 已迁移旧字体目录: ${legacyDir.path}');
    } catch (e) {
      print('[AppFontManager] 迁移旧字体目录失败: $e');
    }
  }

  /// 启动时加载：读出已导入的字体并注册到引擎。
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await AppPreferences.getInstance();
      final raw = prefs.getStringList(_listKey) ?? const <String>[];
      final dir = await fontDirectory();
      for (final item in raw) {
        try {
          final map = Map<String, dynamic>.from(
            jsonDecode(item) as Map<String, dynamic>,
          );
          final font = AppFont.fromJson(map);
          final file = File(p.join(dir.path, font.fileName));
          if (!await file.exists()) continue;
          await _register(font, file);
          _fonts.add(font);
        } catch (_) {
          // 单个字体损坏时跳过，不影响其它字体。
        }
      }
      // 读取系统字体列表，既给「应用字体」选择列表用，也用来校验上次选择的
      // 系统字体是否仍然安装。
      try {
        await loadSystemFonts();
      } catch (_) {}

      final selected = prefs.getString(_selectedKey);
      // 内置字体（思源宋体）、导入字体、系统已安装字体都可以被选中。
      final isBundled = bundledFonts.any((f) => f.family == selected);
      final isSystem =
          selected == systemFontFamily ||
          (_systemFontsLoaded && _systemFonts.contains(selected));
      // 系统字体列表读不到（其它平台 / 枚举失败）时保留用户选择，避免误清空。
      final acceptAnySystem = !_systemFontsLoaded || _systemFonts.isEmpty;
      if (selected != null &&
          (isBundled ||
              isSystem ||
              acceptAnySystem ||
              _fonts.any((f) => f.family == selected))) {
        _selectedFamily = selected;
      }
    } catch (e) {
      debugPrint('[AppFontManager] 加载字体失败: $e');
    }
  }

  /// 还原备份后重新加载：字体清单与当前选择都可能已经变了。
  ///
  /// [load] 是一次性守卫，这里把状态清空后重读一遍；已注册进引擎的旧字体
  /// 无法撤销，但不影响新清单的使用。
  Future<void> reload() async {
    _fonts.clear();
    _selectedFamily = null;
    _loaded = false;
    await load();
  }

  /// 导入字体文件（可多选），返回成功导入的字体。
  Future<List<AppFont>> importFonts(List<String> paths) async {
    final result = <AppFont>[];
    try {
      final dir = await fontDirectory();
      for (final source in paths) {
        try {
          final ext = p.extension(source).replaceFirst('.', '').toLowerCase();
          if (!supportedExtensions.contains(ext)) continue;
          final baseName = p.basenameWithoutExtension(source);
          final fileName = '$baseName.$ext';
          final target = File(p.join(dir.path, fileName));
          final bytes = await File(source).readAsBytes();
          if (bytes.isEmpty) continue;
          await target.writeAsBytes(bytes, flush: true);
          final font = AppFont(family: baseName, fileName: fileName);
          await _register(font, target);
          _fonts.removeWhere((f) => f.family == font.family);
          _fonts.add(font);
          result.add(font);
        } catch (e) {
          debugPrint('[AppFontManager] 导入字体失败 ($source): $e');
        }
      }
      if (result.isNotEmpty) {
        await _persistList();
      }
    } catch (e) {
      debugPrint('[AppFontManager] 导入字体失败: $e');
    }
    return result;
  }

  /// 选择应用字体（null = 恢复默认字体）。
  ///
  /// [family] 可以是导入字体的族名，也可以是内置字体（见 [bundledFonts]）的族名。
  Future<void> select(String? family) async {
    _selectedFamily = (family == null || family.isEmpty) ? null : family;
    try {
      final prefs = await AppPreferences.getInstance();
      if (_selectedFamily == null) {
        await prefs.remove(_selectedKey);
      } else {
        await prefs.setString(_selectedKey, _selectedFamily!);
      }
    } catch (e) {
      debugPrint('[AppFontManager] 保存字体选择失败: $e');
    }
  }

  /// 删除导入的字体。
  Future<void> remove(AppFont font) async {
    try {
      final dir = await fontDirectory();
      final file = File(p.join(dir.path, font.fileName));
      if (await file.exists()) {
        await file.delete();
      }
      _fonts.removeWhere((f) => f.family == font.family);
      if (_selectedFamily == font.family) {
        _selectedFamily = null;
        final prefs = await AppPreferences.getInstance();
        await prefs.remove(_selectedKey);
      }
      await _persistList();
    } catch (e) {
      debugPrint('[AppFontManager] 删除字体失败: $e');
    }
  }

  Future<void> _persistList() async {
    try {
      final prefs = await AppPreferences.getInstance();
      await prefs.setStringList(
        _listKey,
        _fonts.map((f) => jsonEncode(f.toJson())).toList(),
      );
    } catch (e) {
      debugPrint('[AppFontManager] 保存字体列表失败: $e');
    }
  }

  /// 字体文件在磁盘上的完整路径。
  Future<String> pathOf(AppFont font) async {
    final dir = await fontDirectory();
    return p.join(dir.path, font.fileName);
  }

  /// 把字体文件注册到 Flutter 引擎。
  Future<void> _register(AppFont font, File file) async {
    try {
      final bytes = await file.readAsBytes();
      final loader = FontLoader(font.family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (e) {
      debugPrint('[AppFontManager] 注册字体失败 (${font.family}): $e');
    }
  }
}
