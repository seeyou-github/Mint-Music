import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:xml/xml.dart';

/// 读取系统里已经安装的字体族。
///
/// - Windows：用 GDI `EnumFontFamiliesExW` 枚举所有字体族（与 Flutter 引擎
///   注册系统字体的来源一致，按族名即可在 `TextStyle.fontFamily` 里使用）。
/// - Android：解析系统 `/system/etc/fonts.xml`（及 `/product/etc/fonts.xml`）
///   里的 `<family name>` / `<alias name>`。
/// - 其它平台暂不支持，返回空列表。
class SystemFonts {
  SystemFonts._();

  /// `LOGFONTW`（x64）的字节数：前 28 字节是数值字段 + `lfFaceName[32]`。
  static const int _logFontWSize = 92;

  /// `lfCharSet` 在 `LOGFONTW` 里的字节偏移。
  static const int _lfCharSetOffset = 23;

  /// `DEFAULT_CHARSET`：不限制字符集，枚举所有字体族。
  static const int _defaultCharSet = 1;

  static Future<List<String>> list() async {
    try {
      if (Platform.isWindows) {
        // GDI 枚举是同步调用：放后台 isolate，别卡住启动和设置页。
        return await Isolate.run(_listWindows);
      }
      if (Platform.isAndroid) {
        return await _listAndroid();
      }
    } catch (e) {
      // 读取系统字体失败不应该影响应用启动 / 设置页，直接当作没有系统字体。
      assert(() {
        // ignore: avoid_print
        print('[SystemFonts] 读取系统字体失败: $e');
        return true;
      }());
    }
    return const <String>[];
  }

  /// 解析 Android `fonts.xml` 里声明的字体族名（纯函数，便于单测）。
  static List<String> parseAndroidFontFamilies(String xml) {
    final result = <String>[];
    final seen = <String>{};
    try {
      final document = XmlDocument.parse(xml);
      for (final element in document.findAllElements('family')) {
        final name = element.getAttribute('name')?.trim() ?? '';
        _addFamily(result, seen, name);
      }
      for (final element in document.findAllElements('alias')) {
        final name = element.getAttribute('name')?.trim() ?? '';
        _addFamily(result, seen, name);
      }
    } catch (_) {
      // XML 损坏时返回已经收集到的部分。
    }
    result.sort(
      (a, b) => a.toLowerCase().compareTo(b.toLowerCase()),
    );
    return result;
  }

  static void _addFamily(
    List<String> result,
    Set<String> seen,
    String name,
  ) {
    if (name.isEmpty || name.startsWith('@')) return;
    final key = name.toLowerCase();
    if (seen.add(key)) result.add(name);
  }

  static Future<List<String>> _listAndroid() async {
    final result = <String>[];
    final seen = <String>{};
    const paths = <String>[
      '/system/etc/fonts.xml',
      '/product/etc/fonts.xml',
      '/system_ext/etc/fonts.xml',
      '/vendor/etc/fonts.xml',
    ];
    for (final path in paths) {
      final file = File(path);
      try {
        if (!await file.exists()) continue;
        final xml = await file.readAsString();
        for (final name in parseAndroidFontFamilies(xml)) {
          _addFamily(result, seen, name);
        }
      } catch (_) {
        // 某些分区可能没有读权限，跳过即可。
      }
    }
    result.sort(
      (a, b) => a.toLowerCase().compareTo(b.toLowerCase()),
    );
    return result;
  }

  static List<String> _listWindows() {
    final user32 = DynamicLibrary.open('user32.dll');
    final gdi32 = DynamicLibrary.open('gdi32.dll');

    final getDC = user32
        .lookupFunction<_GetDCNative, _GetDCDart>('GetDC');
    final releaseDC = user32
        .lookupFunction<_ReleaseDCNative, _ReleaseDCDart>('ReleaseDC');
    final enumFontFamiliesEx = gdi32
        .lookupFunction<_EnumFontFamiliesExWNative, _EnumFontFamiliesExWDart>(
          'EnumFontFamiliesExW',
        );

    final names = <String>[];
    final seen = <String>{};
    final callback = NativeCallable<_EnumFontFamExProcNative>.isolateLocal((
      Pointer<Void> lpelfe,
      Pointer<Void> lpntme,
      int fontType,
      int lParam,
    ) {
      final name = _readLogFontFaceName(lpelfe);
      if (name.isEmpty || name.startsWith('@')) return 1;
      if (seen.add(name.toLowerCase())) names.add(name);
      return 1;
    }, exceptionalReturn: 0);

    // EnumFontFamiliesExW 要求传入一个 LOGFONTW（lfCharSet = DEFAULT_CHARSET
    // 才会枚举所有字符集的字体，lfFaceName 留空表示所有字体族）；传空指针
    // 不在文档约定内。这里按 LOGFONTW 布局分配并清零。
    final logFont = calloc<Uint8>(_logFontWSize);
    logFont[_lfCharSetOffset] = _defaultCharSet;

    final dc = getDC(0);
    try {
      if (dc != 0) {
        enumFontFamiliesEx(
          dc,
          logFont.cast<Void>(),
          callback.nativeFunction,
          0,
          0,
        );
      }
    } finally {
      if (dc != 0) releaseDC(0, dc);
      callback.close();
      calloc.free(logFont);
    }

    names.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return names;
  }

  /// 从 `LOGFONTW` 里读取 `lfFaceName`（32 个 UTF-16 code unit，偏移 28）。
  static String _readLogFontFaceName(Pointer<Void> logFont) {
    if (logFont == nullptr) return '';
    final bytes = logFont.cast<Uint8>();
    final units = <int>[];
    for (var i = 0; i < 32; i++) {
      final code = bytes[28 + i * 2] | (bytes[28 + i * 2 + 1] << 8);
      if (code == 0) break;
      units.add(code);
    }
    if (units.isEmpty) return '';
    return String.fromCharCodes(units).trim();
  }
}

typedef _GetDCNative = IntPtr Function(IntPtr hWnd);
typedef _GetDCDart = int Function(int hWnd);

typedef _ReleaseDCNative = Int32 Function(IntPtr hWnd, IntPtr hDC);
typedef _ReleaseDCDart = int Function(int hWnd, int hDC);

typedef _EnumFontFamExProcNative =
    Int32 Function(
      Pointer<Void> lpelfe,
      Pointer<Void> lpntme,
      Uint32 fontType,
      IntPtr lParam,
    );

typedef _EnumFontFamiliesExWNative =
    Int32 Function(
      IntPtr hdc,
      Pointer<Void> lpLogfont,
      Pointer<NativeFunction<_EnumFontFamExProcNative>> lpProc,
      IntPtr lParam,
      Uint32 dwFlags,
    );

typedef _EnumFontFamiliesExWDart =
    int Function(
      int hdc,
      Pointer<Void> lpLogfont,
      Pointer<NativeFunction<_EnumFontFamExProcNative>> lpProc,
      int lParam,
      int dwFlags,
    );