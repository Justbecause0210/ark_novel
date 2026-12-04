import 'package:ark_novel/next/reader/jump_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ReaderLocation spot(String cid, int offset) => (cid: cid, offset: offset, title: cid, label: '$offset%');

  test('跨章和同章跳转都能逐步后退，再前进到离开时的精确位置', () {
    final history = ReaderJumpHistory();
    final a = spot('1', 34), b = spot('2', 1), c = spot('2', 91);
    history.record(a);
    history.record(b);
    expect(history.move(c, forward: false), b);
    expect(history.move(b, forward: false), a);
    expect(history.move(a, forward: false), isNull);
    expect(history.move(a, forward: true), b);
    expect(history.move(b, forward: true), c);
    expect(history.move(c, forward: true), isNull);
  });

  test('返回后主动跳去新位置会替换前进路线，同一处不重复入栈', () {
    final history = ReaderJumpHistory();
    final a = spot('1', 0), b = spot('2', 300), c = spot('3', 8);
    history.record(a);
    history.record(a);
    expect(history.move(b, forward: false), a);
    expect(history.previous, isNull);
    history.record(a);
    expect(history.next, isNull);
    expect(history.move(c, forward: false), a);
    expect(history.next, c);
  });
}
