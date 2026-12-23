import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/core/theme/app_typography.dart';
import 'package:mintmusic/core/theme/system_fonts.dart';

void main() {
  test('解析 Android fonts.xml 的字体族并去重排序', () {
    const xml = '''
<fonts>
  <family name="sans-serif">
    <font weight="400">Roboto-Regular.ttf</font>
  </family>
  <family name="serif">
    <font weight="400">NotoSerif-Regular.ttf</font>
  </family>
  <family name="sans-serif">
    <font weight="500">Roboto-Medium.ttf</font>
  </family>
  <alias name="monospace" to="monospace" />
  <family name="@vertical">
    <font weight="400">Vert.ttf</font>
  </family>
</fonts>
''';
    expect(SystemFonts.parseAndroidFontFamilies(xml), [
      'monospace',
      'sans-serif',
      'serif',
    ]);
  });

  test('解析损坏的 fonts.xml 不抛异常', () {
    expect(SystemFonts.parseAndroidFontFamilies('<fonts><family name="a">'), []);
  });

  test('应用字体为空时回退到内置思源宋体', () {
    expect(AppTypography.resolveFontFamily(null), 'SourceHanSerif');
    expect(AppTypography.resolveFontFamily(''), 'SourceHanSerif');
    expect(
      AppTypography.resolveFontFamily('Microsoft YaHei'),
      'Microsoft YaHei',
    );
  });

  test('Windows 能枚举到系统已安装字体', () async {
    if (!Platform.isWindows) return;
    final fonts = await SystemFonts.list();
    expect(fonts, isNotEmpty);
    // 常见 Windows 系统字体应出现在列表里（不区分大小写）。
    expect(
      fonts.any((f) => f.toLowerCase().contains('microsoft')),
      isTrue,
    );
  });
}