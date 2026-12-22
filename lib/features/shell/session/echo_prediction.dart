import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

const _backspace = 0x08;
const _delete = 0x7f;

/// A guess shows only after two of the line's keys came back echoed, so a
/// password prompt never shows what is typed into it.
final class EchoPrediction {
  EchoPrediction({
    required this.onChange,
    this.expiry = const Duration(milliseconds: 300),
  });

  final void Function(String overlay) onChange;
  final Duration expiry;

  static const _confirmedBeforeShowing = 2;

  final _pending = <String>[];
  var _erase = 0;
  var _confirmed = 0;
  var _shown = '';
  Timer? _timer;

  void typed(Uint8List bytes, {required bool eligible}) {
    if (!eligible) return reset();
    final text = utf8.decode(bytes, allowMalformed: true);
    if (text.isEmpty) return;
    final runes = text.runes.toList(growable: false);
    if (runes.length == 1 && (runes.single == _delete || runes.single == _backspace)) {
      if (_confirmed < _confirmedBeforeShowing) return;
      if (_pending.isNotEmpty) {
        _pending.removeLast();
      } else {
        _erase++;
      }
      return _publish();
    }
    if (runes.any((r) => r < 0x20 || r == _delete)) return reset(forget: true);
    _pending.addAll(runes.map(String.fromCharCode));
    _publish();
  }

  void hostOutput(Uint8List bytes) {
    if (_pending.isEmpty && _erase == 0) return;
    _erase = 0;
    final text = utf8.decode(bytes, allowMalformed: true);
    var from = 0;
    while (_pending.isNotEmpty) {
      final at = text.indexOf(_pending.first, from);
      if (at < 0) break;
      from = at + _pending.first.length;
      _pending.removeAt(0);
      _confirmed++;
    }
    _publish();
  }

  void reset({bool forget = false}) {
    _pending.clear();
    _erase = 0;
    if (forget) _confirmed = 0;
    _publish();
  }

  void expire() {
    if (_pending.isNotEmpty) _confirmed = 0;
    reset();
  }

  void dispose() => _timer?.cancel();

  void _publish() {
    final show = _confirmed >= _confirmedBeforeShowing;
    final next = !show || (_pending.isEmpty && _erase == 0)
        ? ''
        : '\b' * _erase + _pending.join();
    _timer?.cancel();
    _timer = _pending.isEmpty && _erase == 0 ? null : Timer(expiry, expire);
    if (next == _shown) return;
    _shown = next;
    onChange(next);
  }
}
