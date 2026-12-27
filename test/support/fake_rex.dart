import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:upgrade/platform/rex/rex_socket.dart';

const rexSession = 'session:00000000-0000-4000-8000-000000000001';
const rexBlock = 'block:00000000-0000-4000-8000-000000000002';
const rexNewBlock = 'block:00000000-0000-4000-8000-000000000003';
const rexClient = 'client:me';

/// A Rex server with one session, speaking the wire over a loopback socket.
class FakeRex {
  FakeRex._(this._server) {
    _server.listen((request) async {
      final data = request.uri.path == '/api/data';
      final socket = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (offered) => offered.single,
      );
      socket.listen(
        (message) => data
            ? _hello(socket, message as Uint8List)
            : _request(socket, message as String),
        onDone: () {
          if (!data && !gone.isCompleted) gone.complete();
        },
      );
    });
  }

  static Future<FakeRex> start() async {
    // The test binding answers every HttpClient request itself.
    HttpOverrides.global = null;
    return FakeRex._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
  }

  final HttpServer _server;

  RexDial get dial =>
      () => Socket.connect(InternetAddress.loopbackIPv4, _server.port);

  /// Every request after the hello, as `method` and its payload.
  final calls = <(String, Map<String, Object?>)>[];
  final streams = <WebSocket>[];

  /// Completes when a control connection ends.
  final gone = Completer<void>();
  bool get hungUp => gone.isCompleted;
  var labels = {'work': rexSession};
  var empty = false;

  /// Closes the control connection in place of a welcome.
  String? refuse;

  /// Leaves the hello of every stream without an answer.
  var mute = false;

  /// Holds the answer to every write until it completes.
  Completer<void>? holdWrites;

  List<String> get methods => [for (final (method, _) in calls) method];

  List<Object?> get written => [
    for (final (method, payload) in calls)
      if (method.endsWith('.write')) (payload['args']! as Map)['data'],
  ];

  Future<void> close() => _server.close(force: true);

  void output(String text) => streams.last.add(utf8.encode(text));

  void say(Map<String, Object?> message) =>
      output('\x1b_rex1;7;${jsonEncode(message)}\x1b\\');

  void sized(String? owner) =>
      say({'type': 'resize', 'cols': 80, 'rows': 24, 'owner': owner});

  void _hello(WebSocket socket, Uint8List message) {
    assert(message.length == 17 && message.first == 1);
    streams.add(socket);
    if (mute) return;
    socket.add(
      Uint8List(32)
        ..[0] = 0x81
        ..[24] = 7,
    );
    output('SNAP${streams.length}');
    sized(rexClient);
  }

  Future<void> _request(WebSocket socket, String message) async {
    final request = jsonDecode(message) as Map<String, Object?>;
    if (request['type'] == 'hello') {
      if (refuse case final reason?) return socket.close(1008, reason);
      return socket.add(jsonEncode({'type': 'welcome'}));
    }
    final method = request['method']! as String;
    calls.add((method, request['payload']! as Map<String, Object?>));
    if (method.endsWith('.write')) await holdWrites?.future;
    socket.add(
      jsonEncode({
        'type': 'response',
        'id': request['id'],
        'payload': _answer(method),
      }),
    );
  }

  Map<String, Object?> _answer(String method) => switch (method) {
    'session.list' => {
      'sessions': [
        for (final MapEntry(:key, :value) in labels.entries)
          {'session_id': value, 'label': key},
      ],
    },
    'session.create' => {'session_id': rexSession},
    'session.attach' => {
      'client_id': rexClient,
      'view': rexView(blocks: empty ? const [] : const [rexBlock]),
    },
    'session.new_window' => {
      'block_ids': [rexNewBlock],
    },
    'data.connect' => {'ticket': base64Url.encode(Uint8List(16))},
    _ => const {},
  };
}

Map<String, Object?> rexView({
  String label = 'work',
  List<String> blocks = const [rexBlock],
}) => {
  'session_id': rexSession,
  'label': label,
  'active_window_id': 'window:1',
  'windows': [
    if (blocks.isNotEmpty)
      {
        'window_id': 'window:1',
        'label': 'Window b023c768',
        'focused_block_id': blocks.last,
        'layers': [
          {
            'blocks': [
              for (final block in blocks)
                {
                  'block_id': block,
                  'label': 'shell',
                  'creator_name': 'com.superlogical.terminal',
                },
            ],
          },
        ],
      },
  ],
};
