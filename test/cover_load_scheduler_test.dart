import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/shared/services/cover_load_scheduler.dart';

void main() {
  test('固定 maxWorkers 并发执行，其余排队', () async {
    final scheduler = CoverLoadScheduler(maxWorkers: 2, maxQueue: 10);
    final gates = List.generate(3, (_) => Completer<int>());
    final futures = <Future<int>>[
      for (var i = 0; i < 3; i++) scheduler.schedule('job$i', () => gates[i].future),
    ];
    await Future<void>.delayed(Duration.zero);
    expect(scheduler.activeCount, 2);
    expect(scheduler.queuedCount, 1);

    gates[0].complete(0);
    await futures[0];
    await Future<void>.delayed(Duration.zero);
    expect(scheduler.activeCount, 2);
    expect(scheduler.queuedCount, 0);

    gates[1].complete(1);
    gates[2].complete(2);
    expect(await Future.wait(futures), [0, 1, 2]);
    expect(scheduler.activeCount, 0);
    expect(scheduler.queuedCount, 0);
  });

  test('队列满时丢弃最旧的等待请求（CoverLoadDropped）', () async {
    final scheduler = CoverLoadScheduler(maxWorkers: 1, maxQueue: 2);
    final gates = List.generate(4, (_) => Completer<int>());
    final caught = <Object>[];
    final guarded = <Future<int>>[
      for (var i = 0; i < 4; i++)
        scheduler
            .schedule('job$i', () => gates[i].future)
            .catchError((Object e) {
              caught.add(e);
              return -1;
            }),
    ];
    await Future<void>.delayed(Duration.zero);
    // job0 执行中；job1、job2 排队；job3 到来时队列已满 → 丢队首 job1。
    expect(caught, hasLength(1));
    expect(caught.single, isA<CoverLoadDropped>());
    expect(scheduler.activeCount, 1);
    expect(scheduler.queuedCount, 2);

    gates[0].complete(0);
    expect(await guarded[0], 0);
    await Future<void>.delayed(Duration.zero);
    // job1 被丢掉后，job2 顶上执行；job3 仍在排队。
    expect(scheduler.activeCount, 1);
    expect(scheduler.queuedCount, 1);

    gates[2].complete(2);
    expect(await guarded[2], 2);
    await Future<void>.delayed(Duration.zero);
    gates[3].complete(3);
    expect(await guarded[3], 3);
    expect(await guarded[1], -1);
    expect(scheduler.activeCount, 0);
    expect(scheduler.queuedCount, 0);
  });

  test('任务抛错只影响自己的 Future，不卡住后续任务', () async {
    final scheduler = CoverLoadScheduler(maxWorkers: 1, maxQueue: 2);
    final failing = scheduler.schedule<int>('bad', () async => throw StateError('boom'));
    final ok = scheduler.schedule('good', () async => 42);
    await expectLater(failing, throwsA(isA<StateError>()));
    expect(await ok, 42);
    expect(scheduler.activeCount, 0);
  });
}