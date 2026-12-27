import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'package:upgrade/brand.dart';
import 'package:upgrade/platform/rex/rex_control.dart';
import 'package:upgrade/platform/rex/rex_session.dart';
import 'package:upgrade/platform/rex/rex_socket.dart';
import 'package:upgrade/platform/rex/rex_stream.dart';
import 'package:upgrade/platform/rex/rex_target.dart';
import 'package:upgrade/platform/shell/view_report.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

typedef RexSize = ({int columns, int rows, int cellWidthPx, int cellHeightPx});

/// One terminal on a Rex server, claimed for this phone and sized to it.
///
/// The server keeps the terminal and answers its programs' queries. The phone draws what
/// [events] carries and sends back only what its user does.
class RexTerminal {
  RexTerminal._(
    this._wire,
    this._control,
    this._client,
    this.target,
    this._size,
  );

  static Future<RexTerminal> open({
    required RexDial dial,
    required RexTarget target,
    required RexSize size,
    required Duration within,
  }) async {
    final wire = RexWire(dial);
    try {
      return await _open(wire, target, size).timeout(within);
    } catch (error) {
      wire.cut();
      throw switch (error) {
        RexRefusal(code: 'session_not_found') => _closedTerminal,
        RexRefusal() => HostFailure.rexUnavailable('$error'),
        _ => error,
      };
    }
  }

  static Future<RexTerminal> _open(
    RexWire wire,
    RexTarget target,
    RexSize size,
  ) async {
    final control = await RexControl.open(wire.dial);
    try {
      final (:client, :block) = await _attach(control, target);
      final terminal = RexTerminal._(wire, control, client, block, size);
      await terminal._claim();
      unawaited(control.ended.then(terminal._lose));
      return terminal;
    } catch (_) {
      await control.close().timeout(_goodbye, onTimeout: () {});
      rethrow;
    }
  }

  static const _goodbye = Duration(seconds: 1);

  static const _closedTerminal = HostFailure.rexUnavailable(
    'that terminal was closed',
  );
  static const _shell = {
    'block': {'flavor': 'com.superlogical.terminal.shell'},
  };

  /// The status a stream closes with when its terminal is closed on the server.
  static const _blockClosed = 4000;

  /// JSON spells a control character in six bytes, and the smallest message a server may
  /// allow is 64 KiB.
  static const _writeLimit = 8192;

  final RexWire _wire;
  final RexControl _control;
  final String _client;
  final RexBlock target;
  final _events = StreamController<RexEvent>();

  WebSocket? _stream;
  RexSize _size;
  var _typed = '';
  var _resized = false;
  var _displaced = false;

  /// What was drawn so far is missing output, so nothing more is drawn on top of it.
  var _stale = false;
  var _pumping = false;
  Future<void>? _closing;

  bool get closed => _closing != null;

  /// Ends with an error when the terminal can no longer be reached, and after a
  /// [RexExited] when it is over.
  Stream<RexEvent> get events => _events.stream;

  void write(Uint8List bytes) {
    // Looking at the terminal is not using it.
    if (_displaced && isViewReport(bytes)) return;
    _typed += utf8.decode(bytes, allowMalformed: true);
    unawaited(_pump());
  }

  void resize(RexSize size) {
    if (size == _size) return;
    _size = size;
    _resized = true;
    unawaited(_pump());
  }

  /// Closed in order rather than dropped, so the server hands the terminal on at once
  /// instead of holding it a minute for this phone to come back.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    unawaited(_events.close());
    await _hangUp().timeout(_goodbye, onTimeout: () {});
    _wire.cut();
  }

  Future<void> _hangUp() async {
    await _leaveStream();
    await _control.close();
  }

  Future<void> _leaveStream() async {
    final stream = _stream;
    _stream = null;
    await stream?.close(WebSocketStatus.normalClosure);
  }

  static Future<({String client, RexBlock block})> _attach(
    RexControl control,
    RexTarget target,
  ) async {
    final session = switch (target) {
      RexBlock(:final session) => session,
      RexNamed(:final label) => await _named(control, label),
    };
    final attached = await control.call('session.attach', {
      'session_id': session,
    });
    if (attached case {'client_id': final String client, 'view': final view}) {
      final seen = RexSession.parse(view);
      final terminals = seen?.terminals ?? const [];
      final block = switch (target) {
        RexBlock() =>
          terminals.any((terminal) => terminal.target == target)
              ? target
              : throw _closedTerminal,
        RexNamed() =>
          seen?.focused?.target ?? await _newWindow(control, session),
      };
      return (client: client, block: block);
    }
    throw _unexpected('session.attach');
  }

  static Future<String> _named(RexControl control, String label) async {
    final listed = await control.call('session.list', const {});
    if (listed case {'sessions': final List<Object?> sessions}) {
      for (final session in sessions) {
        if (session case {'session_id': final String id, 'label': final name}
            when name == label) {
          return id;
        }
      }
    }
    final created = await control.call('session.create', {
      'label': label,
      'initial_windows': [
        {'layout': _shell},
      ],
    });
    if (created case {'session_id': final String id}) return id;
    throw _unexpected('session.create');
  }

  /// A session outlives its last shell, so one opened by name can be empty.
  static Future<RexBlock> _newWindow(RexControl control, String session) async {
    final created = await control.call('session.new_window', {
      'session_id': session,
      'layout': _shell,
    });
    if (created case {'block_ids': [final String block, ...]}
        when RexBlock.isBlock(block)) {
      return RexBlock(session, block);
    }
    throw _unexpected('session.new_window');
  }

  static HostFailure _unexpected(String method) =>
      HostFailure.rexUnavailable('$method answered something unknown');

  Future<Object?> _onBlock(String method, Map<String, Object?> args) =>
      _control.call('com.superlogical.terminal.$method', {
        'session_id': target.session,
        'block_id': target.block,
        'args': args,
      });

  /// Owned and sized before the stream opens, so its snapshot already fits the phone.
  Future<void> _claim() async {
    // A client has one stream per terminal: the server refuses a second beside the first.
    await _leaveStream();
    _displaced = false;
    _stale = false;
    await _control.call('session.own_block', {
      'session_id': target.session,
      'block_ids': [target.block],
    });
    await _sendSize();
    await _openStream();
  }

  Future<void> _sendSize() async {
    _resized = false;
    final (:columns, :rows, :cellWidthPx, :cellHeightPx) = _size;
    await _onBlock('resize', {
      'columns': columns,
      'rows': rows,
      if (cellWidthPx > 0 && cellHeightPx > 0) ...{
        'cell_width_px': cellWidthPx,
        'cell_height_px': cellHeightPx,
      },
    });
  }

  Future<void> _openStream() async {
    final connect = await _control.call('data.connect', {
      'session_id': target.session,
      'block_id': target.block,
      'data_ref_id': 'terminal',
      'subprotocol': 'rex.data.terminal.v1',
    });
    if (connect case {'ticket': final String ticket}) {
      final socket = await rexWebSocket(
        await _wire.dial(),
        path: '/api/data',
        protocol: 'rex.data.terminal.v1',
      );
      if (closed) return unawaited(socket.close());
      _stream = socket;
      socket.add([_hello, ...base64Url.decode(base64Url.normalize(ticket))]);
      await _read(socket);
      return;
    }
    throw _unexpected('data.connect');
  }

  static const _hello = 0x01;

  /// Completes once the server has accepted the stream.
  Future<void> _read(WebSocket socket) {
    final accepted = Completer<void>();
    RexStreamDecoder? decoder;
    socket.listen(
      (message) {
        if (!identical(_stream, socket) || message is! Uint8List) return;
        if (decoder case final open?) {
          open.add(message).forEach(_receive);
          return;
        }
        try {
          decoder = RexStreamDecoder.welcomed(message);
          accepted.complete();
        } on HostFailure catch (failure) {
          accepted.completeError(failure);
        }
      },
      onError: (Object _) {},
      onDone: () {
        const failure = HostFailure.streamClosed('the rex stream ended');
        if (!accepted.isCompleted) accepted.completeError(failure);
        if (!identical(_stream, socket)) return;
        if (socket.closeCode == _blockClosed) {
          _receive(const RexExited(0));
        } else {
          _lose(failure);
        }
      },
    );
    return accepted.future;
  }

  void _receive(RexEvent event) {
    switch (event) {
      case RexResized(:final owner) when owner != null && owner != _client:
        if (_displaced) return;
        _displaced = _stale = true;
        _emit(const RexDisplaced());
      case RexResized():
        _displaced = false;
        unawaited(_pump());
      case RexOutput() when _stale:
        return;
      case RexExited():
        _emit(event);
        unawaited(close());
      default:
        _emit(event);
    }
  }

  void _emit(RexEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  /// One request at a time: the server may run two writes in either order. What is typed
  /// while one is out goes together in the next.
  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (!closed) {
        if (_stale) {
          if (_displaced && _typed.isEmpty) return;
          await _claim();
        } else if (_resized) {
          await _unlessRefused(_sendSize);
        } else if (_typed.isNotEmpty) {
          final data = _takeTyped();
          await _unlessRefused(() => _onBlock('write', {'data': data}));
        } else {
          return;
        }
      }
    } catch (error) {
      _lose(error);
    } finally {
      _pumping = false;
    }
  }

  Future<void> _unlessRefused(Future<void> Function() request) async {
    try {
      await request();
    } on RexRefusal catch (refusal) {
      debugPrint('$appSlug.rex: $refusal');
    }
  }

  String _takeTyped() {
    var end = min(_typed.length, _writeLimit);
    final splitsPair =
        end < _typed.length && (_typed.codeUnitAt(end) & 0xfc00) == 0xdc00;
    if (splitsPair) end--;
    final data = _typed.substring(0, end);
    _typed = _typed.substring(end);
    return data;
  }

  void _lose(Object error) {
    if (closed) return;
    _events.addError(
      error is HostFailure ? error : HostFailure.streamClosed('$error'),
    );
    unawaited(close());
  }
}
