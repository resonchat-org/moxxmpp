import 'package:test/test.dart';

import 'package:moxxmpp/src/util/wait.dart';

void main() {
  test('resolve releases only the callers sharing the same key', () async {
    final tracker = WaitForTracker<int, int>();
    expect(await tracker.waitFor(0), isNull);
    final first = await tracker.waitFor(0);
    final second = await tracker.waitFor(0);
    expect(await tracker.waitFor(1), isNull);
    await tracker.resolve(0, 42);
    expect(await first, 42);
    expect(await second, 42);
    expect(tracker.hasTasksRunning(), isTrue);
    await tracker.resolve(1, 25);
    await tracker.resolve(2, -1);
    expect(tracker.hasTasksRunning(), isFalse);
  });

  test(
    'reconnect releases discovery waiters and permits a fresh lookup',
    () async {
      final tracker = WaitForTracker<int, int>();
      await tracker.waitFor(0);
      final waiting = await tracker.waitFor(0);
      await tracker.waitFor(1);
      await tracker.resolveAll(-1);
      expect(await waiting, -1);
      expect(tracker.hasTasksRunning(), isFalse);
      await tracker.resolveAll(-1);
      expect(await tracker.waitFor(0), isNull);
    },
  );
}
