typedef ReaderLocation = ({String cid, int offset, String title, String label});

/// 只记录主动跳转，随阅读器关闭而丢弃。阅读过程中翻页不占历史条目。
class ReaderJumpHistory {
  final _previous = <ReaderLocation>[];
  final _next = <ReaderLocation>[];
  ReaderLocation? get previous => _previous.lastOrNull;
  ReaderLocation? get next => _next.lastOrNull;

  void _push(List<ReaderLocation> stack, ReaderLocation location) {
    final last = stack.lastOrNull;
    if (last?.cid == location.cid && last?.offset == location.offset) return;
    if (stack.length >= 64) stack.removeAt(0);
    stack.add(location);
  }

  void record(ReaderLocation origin) {
    _push(_previous, origin);
    _next.clear();
  }

  ReaderLocation? move(ReaderLocation current, {required bool forward}) {
    final from = forward ? _next : _previous;
    if (from.isEmpty) return null;
    _push(forward ? _previous : _next, current);
    return from.removeLast();
  }
}
