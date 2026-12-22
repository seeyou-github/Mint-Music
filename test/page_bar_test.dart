import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/core/l10n/app_locale.dart';
import 'package:mintmusic/core/l10n/l10n.dart';
import 'package:mintmusic/core/theme/theme_provider.dart';
import 'package:mintmusic/features/player/application/mini_player_visibility.dart';
import 'package:mintmusic/shared/widgets/page_bar.dart';

Future<void> _pumpBar(
  WidgetTester tester, {
  int current = 1,
  int count = 20,
  bool lastPageKnown = true,
  bool loading = false,
  double width = 1200,
  double textScale = 1,
  Brightness brightness = Brightness.light,
  AppLocale locale = AppLocale.zhCn,
  ValueChanged<int>? onChanged,
}) async {
  await tester.binding.setSurfaceSize(Size(width, 600));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        themeColorsProvider.overrideWithValue(
          brightness == Brightness.light ? ThemeColors.light : ThemeColors.dark,
        ),
        // PageBar 只为迷你播放器预留底部空间；这里只测分页条，不拉起播放控制器。
        miniPlayerVisibleProvider.overrideWithValue(false),
      ],
      child: L10n(
        locale: locale,
        child: MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: PageBar(
                  currentPage: current,
                  pageCount: count,
                  lastPageKnown: lastPageKnown,
                  loading: loading,
                  onChanged: onChanged ?? (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// 页码行里的数字与省略号。窄屏时页码行退化成横滚，普通屏是 Row，
/// 所以直接找 PageBar 里对应的 Text，不依赖具体容器。
List<String> _pageTokens(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(
        of: find.byType(PageBar),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Text &&
              (RegExp(r'^\d+$').hasMatch(widget.data ?? '') ||
                  widget.data == '…'),
        ),
      ),
    )
    .map((text) => text.data!)
    .toList();

Finder _pageButton(String label) => find.widgetWithText(OutlinedButton, label);

bool _enabled(WidgetTester tester, String label) =>
    tester.widget<OutlinedButton>(_pageButton(label)).onPressed != null;

void main() {
  test('旧调用默认总页数已知', () {
    final bar = PageBar(currentPage: 1, pageCount: 21, onChanged: (_) {});
    expect(bar.lastPageKnown, isTrue);
  });

  group('页码窗口', () {
    for (var count = 2; count <= 10; count++) {
      testWidgets('$count 页时显示全部页码', (tester) async {
        await _pumpBar(tester, count: count);
        expect(_pageTokens(tester), [
          for (var page = 1; page <= count; page++) '$page',
        ]);
      });
    }

    testWidgets('只有一页时分页条不显示', (tester) async {
      await _pumpBar(tester, count: 1);
      expect(_pageTokens(tester), isEmpty);
      expect(find.byType(PopupMenuButton), findsNothing);
    });

    testWidgets('截图首页：1 至 8、省略号和 20', (tester) async {
      await _pumpBar(tester);
      expect(_pageTokens(tester), [
        '1',
        '2',
        '3',
        '4',
        '5',
        '6',
        '7',
        '8',
        '…',
        '20',
      ]);
    });

    testWidgets('截图中间：当前 8，首尾和前后各 3 页', (tester) async {
      await _pumpBar(tester, current: 8);
      expect(_pageTokens(tester), [
        '1',
        '…',
        '5',
        '6',
        '7',
        '8',
        '9',
        '10',
        '11',
        '…',
        '20',
      ]);
    });

    testWidgets('截图末端：1、省略号和 13 至 20', (tester) async {
      await _pumpBar(tester, current: 20);
      expect(_pageTokens(tester), [
        '1',
        '…',
        '13',
        '14',
        '15',
        '16',
        '17',
        '18',
        '19',
        '20',
      ]);
    });

    testWidgets('11 页阈值与单页空隙补齐', (tester) async {
      await _pumpBar(tester, count: 11);
      expect(_pageTokens(tester), [
        '1',
        '2',
        '3',
        '4',
        '5',
        '6',
        '7',
        '8',
        '…',
        '11',
      ]);
      await _pumpBar(tester, count: 11, current: 6);
      expect(_pageTokens(tester), [for (var i = 1; i <= 11; i++) '$i']);
    });
  });

  group('导航与跳页', () {
    testWidgets('点击页码触发对应回调，当前页按钮禁用', (tester) async {
      final changes = <int>[];
      await _pumpBar(tester, current: 8, onChanged: changes.add);
      expect(_enabled(tester, '8'), isFalse);
      await tester.tap(_pageButton('9'));
      await tester.tap(_pageButton('10'));
      expect(changes, [9, 10]);
    });

    testWidgets('下拉菜单直达任意页', (tester) async {
      final changes = <int>[];
      await _pumpBar(tester, count: 21, onChanged: changes.add);
      await tester.tap(find.byType(PopupMenuButton));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(InkWell, '第 5 页'));
      await tester.pumpAndSettle();
      expect(changes, [5]);
    });

    testWidgets('loading 禁用所有页码与下拉', (tester) async {
      await _pumpBar(tester, count: 21, current: 8, loading: true);
      expect(
        tester
            .widgetList<OutlinedButton>(find.byType(OutlinedButton))
            .every((button) => button.onPressed == null),
        isTrue,
      );
      expect(
        tester.widget<PopupMenuButton>(find.byType(PopupMenuButton)).enabled,
        isFalse,
      );
    });
  });

  group('未知总页数', () {
    Finder moreButton() => find.bySemanticsLabel('下一页');

    testWidgets('只显示可达窗口，末尾是「下一页」入口', (tester) async {
      final semantics = tester.ensureSemantics();
      addTearDown(semantics.dispose);
      final changes = <int>[];
      await _pumpBar(
        tester,
        count: 50,
        current: 8,
        lastPageKnown: false,
        onChanged: changes.add,
      );
      expect(_pageTokens(tester), [
        '1',
        '…',
        '5',
        '6',
        '7',
        '8',
        '9',
        '10',
        '11',
        '…',
      ]);
      await tester.tap(moreButton());
      expect(changes, [9]);
    });

    testWidgets('末页已知后不再显示「下一页」入口', (tester) async {
      final semantics = tester.ensureSemantics();
      addTearDown(semantics.dispose);
      await _pumpBar(tester, count: 20, lastPageKnown: false);
      expect(moreButton(), findsNothing);
      await _pumpBar(tester, count: 20, current: 2);
      expect(moreButton(), findsNothing);
    });
  });

  group('布局与主题', () {
    for (final width in [320.0, 1200.0]) {
      for (final brightness in Brightness.values) {
        testWidgets('$width px / $brightness 无溢出', (tester) async {
          for (final count in [1, 10, 11, 20, 21, 200]) {
            await _pumpBar(
              tester,
              width: width,
              brightness: brightness,
              count: count,
            );
            expect(tester.takeException(), isNull, reason: 'count=$count');
            if (count > 1) {
              final bar = tester.getRect(find.byType(PageBar));
              expect(bar.left, greaterThanOrEqualTo(0));
              expect(bar.right, lessThanOrEqualTo(width));
            }
          }
          await _pumpBar(
            tester,
            width: width,
            brightness: brightness,
            count: 21,
            textScale: 2,
          );
          expect(tester.takeException(), isNull);
        });
      }
    }

    testWidgets('页码提供选中语义', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await _pumpBar(tester, count: 3);
        final selected = tester
            .getSemantics(find.bySemanticsLabel('第 1 页'))
            .getSemanticsData();
        expect(selected.flagsCollection.isSelected, Tristate.isTrue);
        expect(selected.flagsCollection.isButton, isTrue);
        expect(selected.flagsCollection.isEnabled, Tristate.isFalse);
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('中文标签经过 context.tr，繁体显示正确', (tester) async {
      await _pumpBar(tester, count: 21, locale: AppLocale.zhTw);
      expect(find.text('第 1 頁'), findsOneWidget);
      expect(find.bySemanticsLabel('第 2 頁'), findsOneWidget);
    });
  });
}
