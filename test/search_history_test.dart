import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/discover/application/search_providers.dart';

/// 搜索历史的行为约定：只在本次运行内保存，不落库（彻底退出应用即清空）。
void main() {
  test('搜索历史去重、最近优先、最多保留 10 条', () {
    final notifier = SearchHistoryNotifier();
    addTearDown(notifier.dispose);

    notifier.addQuery('周杰伦');
    notifier.addQuery('林俊杰');
    expect(notifier.state, ['林俊杰', '周杰伦']);

    // 重复关键词提到最前，不产生重复项。
    notifier.addQuery('周杰伦');
    expect(notifier.state, ['周杰伦', '林俊杰']);

    // 空白关键词忽略。
    notifier.addQuery('   ');
    expect(notifier.state, ['周杰伦', '林俊杰']);

    for (var i = 1; i <= 12; i++) {
      notifier.addQuery('歌手$i');
    }
    expect(notifier.state.length, 10);
    expect(notifier.state.first, '歌手12');

    // 删除单条与清空。
    notifier.removeQuery('歌手12');
    expect(notifier.state, isNot(contains('歌手12')));
    notifier.clearHistory();
    expect(notifier.state, isEmpty);
  });

  test('搜索历史不落库：新建 notifier 从空开始', () {
    final first = SearchHistoryNotifier();
    addTearDown(first.dispose);
    first.addQuery('周杰伦');
    expect(first.state, ['周杰伦']);

    final second = SearchHistoryNotifier();
    addTearDown(second.dispose);
    expect(second.state, isEmpty);
  });
}
