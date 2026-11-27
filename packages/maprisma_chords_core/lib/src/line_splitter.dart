/// A line splitter for the engine's stdout that never holds more than [maxLineChars] of a
/// line: a longer line is dropped as it arrives (not buffered first), and splitting resumes
/// at the next line end. `\n`, `\r` and `\r\n` (also split across chunks) end a line.
library;

final class BoundedLineSplitter {
  BoundedLineSplitter({required this.maxLineChars, required this.onLine});

  final int maxLineChars;
  final void Function(String line) onLine;

  final _buf = StringBuffer();
  var _discarding = false;
  var _lastWasCr = false;

  /// Characters held of the line not yet ended (never above [maxLineChars]).
  int get bufferedLength => _buf.length;

  /// Whether the current line is too long and being skipped.
  bool get isDiscarding => _discarding;

  void add(String chunk) {
    if (chunk.isEmpty) return;
    var start = 0;
    if (_lastWasCr) {
      _lastWasCr = false;
      if (chunk.codeUnitAt(0) == 0x0A) start = 1;
    }
    var segStart = start;
    for (var i = start; i < chunk.length; i++) {
      final cu = chunk.codeUnitAt(i);
      if (cu == 0x0A || cu == 0x0D) {
        _append(chunk, segStart, i);
        if (_discarding) {
          _discarding = false;
          _buf.clear();
        } else {
          final line = _buf.toString();
          _buf.clear();
          onLine(line);
        }
        if (cu == 0x0D) {
          if (i + 1 < chunk.length && chunk.codeUnitAt(i + 1) == 0x0A) {
            i++;
          } else if (i + 1 == chunk.length) {
            _lastWasCr = true;
          }
        }
        segStart = i + 1;
      }
    }
    if (segStart < chunk.length) _append(chunk, segStart, chunk.length);
  }

  void _append(String chunk, int start, int end) {
    if (_discarding || end <= start) return;
    final segLen = end - start;
    if (_buf.length + segLen > maxLineChars) {
      _buf.clear();
      _discarding = true;
      return;
    }
    _buf.write(start == 0 && end == chunk.length ? chunk : chunk.substring(start, end));
  }

  /// The stream ended: a last line without a line end is given out (unless it was too long).
  void close() {
    if (!_discarding && _buf.isNotEmpty) {
      final trailing = _buf.toString();
      _buf.clear();
      onLine(trailing);
    }
    reset();
  }

  void reset() {
    _buf.clear();
    _discarding = false;
    _lastWasCr = false;
  }
}
