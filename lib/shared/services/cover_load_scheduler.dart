import 'dart:async';
import 'dart:collection';

/// 请求在等待队列里被挤出（传回来的异常）：调用方稍后重试即可，不算加载失败。
class CoverLoadDropped implements Exception {
  const CoverLoadDropped(this.tag);

  final String tag;

  @override
  String toString() => 'CoverLoadDropped($tag)';
}

/// 全 App 共用的封面下载/读盘并发池：固定 [maxWorkers] 个 worker、等待队列上限 [maxQueue]。
///
/// 队列满时丢弃**队首（最旧）**的请求并给它返回 [CoverLoadDropped]：
/// 翻页/快速滚动时被甩过去的卡片不应该继续占着下载和内存，还在显示的卡片
/// 会在下一次可见时重新入队。
class CoverLoadScheduler {
  CoverLoadScheduler({this.maxWorkers = 5, this.maxQueue = 20})
    : assert(maxWorkers > 0),
      assert(maxQueue >= 0);

  final int maxWorkers;
  final int maxQueue;

  int _active = 0;
  final Queue<_CoverJob> _queue = Queue<_CoverJob>();

  /// 正在执行中的任务数（测试与调试用）。
  int get activeCount => _active;

  /// 等待队列长度（测试与调试用）。
  int get queuedCount => _queue.length;

  /// 把任务交给 worker 池执行；队列满时抛 [CoverLoadDropped] 的 Future。
  Future<T> schedule<T>(String tag, Future<T> Function() task) {
    final completer = Completer<T>();
    final job = _CoverJob(
      tag: tag,
      run: () async {
        try {
          final result = await task();
          if (!completer.isCompleted) completer.complete(result);
        } catch (e, st) {
          if (!completer.isCompleted) completer.completeError(e, st);
        }
      },
      drop: () {
        if (!completer.isCompleted) {
          completer.completeError(CoverLoadDropped(tag));
        }
      },
    );

    if (_active < maxWorkers && _queue.isEmpty) {
      _run(job);
      return completer.future;
    }

    // 队列已满：丢最旧的那个，把位置让给新来的（新来的更可能是屏幕里正在等的）。
    while (_queue.length >= maxQueue && _queue.isNotEmpty) {
      _queue.removeFirst().drop();
    }
    if (maxQueue <= 0) {
      job.drop();
      return completer.future;
    }
    _queue.addLast(job);
    return completer.future;
  }

  void _run(_CoverJob job) {
    _active++;
    job.run().whenComplete(() {
      _active--;
      _drain();
    });
  }

  void _drain() {
    while (_active < maxWorkers && _queue.isNotEmpty) {
      _run(_queue.removeFirst());
    }
  }
}

class _CoverJob {
  _CoverJob({required this.tag, required this.run, required this.drop});

  final String tag;
  final Future<void> Function() run;
  final void Function() drop;
}