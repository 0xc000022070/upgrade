import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:upgrade/platform/herdr/agent_input.dart';
import 'package:upgrade/platform/herdr/agent_kind.dart';
import 'package:upgrade/platform/herdr/herdr_client.dart';
import 'package:upgrade/platform/shell/host_queries.dart';
import 'package:upgrade/platform/shell/shell_connection.dart';

final returnKey = Uint8List.fromList(const [0x0d]);

const dictatedOffer = Duration(seconds: 30);

typedef PromptSeat = ({
  ShellConnection connection,
  String mark,
  PaneRef? pane,
  String host,
});

class Prompt {
  Prompt({required this.seat, required this.onChange});

  final PromptSeat? Function() seat;

  final VoidCallback onChange;

  final _waiting = AgentInputActivity();
  Timer? _pause;
  Timer? _dictated;
  AgentKind? _reader;
  String? _foreground;
  var _paused = false;
  var _asking = false;
  var _confirming = false;

  var _revision = 0;

  bool get offersSend => !_confirming && (_reader != null || _dictated != null);

  void observe(Uint8List bytes) {
    if (_dictated != null && _ends(bytes)) _withdraw();
    if (seat() == null) return _forget();
    _settle();
    _waiting.observe(bytes);
    if (!_waiting.hasText) return;
    _pause = Timer(agentInputPause, () {
      _paused = true;
      unawaited(_ask());
    });
  }

  void landed() {
    if (seat() == null) return;
    _dictated?.cancel();
    _dictated = Timer(dictatedOffer, _withdraw);
    onChange();
  }

  void foreground(String? processes) {
    if (processes == _foreground) return;
    _foreground = processes;
    _revision++;
    if (_paused) unawaited(_ask());
  }

  Future<AgentKind?> agent() async {
    final from = seat();
    if (from == null) return null;
    final queries = HostQueries(from.connection.channels, host: from.host);
    final agent = switch (from.pane) {
      final pane? => await queries.paneAgent(pane),
      null => await _inFront(queries, from.mark),
    };
    return seat() == from ? agent : null;
  }

  Future<AgentKind?> _inFront(HostQueries queries, String mark) async {
    final processes = _foreground ?? await queries.foreground(mark) ?? '';
    final agent = foregroundAgent(processes);
    if (agent != null || !mayBeHerdr(processes)) return agent;
    final herdr = (await queries.place(mark))?.herdrSession;
    return herdr == null ? null : queries.focusedPaneAgent(herdr);
  }

  Future<bool> confirm() async {
    if (!offersSend || seat() == null) return false;
    final reader = _reader;
    if (reader == null) return true;
    final revision = _revision;
    _confirming = true;
    onChange();
    try {
      final current = await agent();
      if (revision != _revision) return false;
      leave();
      return current?.name == reader.name;
    } finally {
      _confirming = false;
      onChange();
    }
  }

  void leave() {
    _withdraw();
    _forget();
  }

  void dispose() {
    _pause?.cancel();
    _dictated?.cancel();
    _paused = false;
    _revision++;
  }

  Future<void> _ask() async {
    if (_asking) return;
    _asking = true;
    try {
      while (_paused) {
        final revision = _revision;
        final reader = await agent();
        if (revision != _revision) continue;
        if (reader?.name != _reader?.name) {
          _reader = reader;
          onChange();
        }
        return;
      }
    } finally {
      _asking = false;
    }
  }

  void _settle() {
    _pause?.cancel();
    _paused = false;
    _revision++;
    if (_reader == null) return;
    _reader = null;
    onChange();
  }

  void _forget() {
    _waiting.clear();
    _settle();
  }

  void _withdraw() {
    if (_dictated == null) return;
    _dictated!.cancel();
    _dictated = null;
    onChange();
  }

  static bool _ends(Uint8List bytes) => bytes.any(
    (byte) => switch (byte) {
      0x03 || 0x04 || 0x0a || 0x0d || 0x15 => true,
      _ => false,
    },
  );
}
