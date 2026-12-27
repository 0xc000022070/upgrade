import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'package:upgrade/platform/ssh/host_failure.dart';

/// Opens one byte stream to the Rex server.
typedef RexDial = Future<Socket> Function();

/// The byte streams one terminal opened. A WebSocket's close waits for the server to hang
/// up, so only [cut] is sure to end them.
class RexWire {
  RexWire(this._open);

  final RexDial _open;
  final _sockets = <Socket>[];
  var _cut = false;

  Future<Socket> dial() async {
    final socket = await _open();
    if (_cut) {
      socket.destroy();
      throw const HostFailure.streamClosed('the rex terminal was let go');
    }
    _sockets.add(socket);
    return socket;
  }

  void cut() {
    _cut = true;
    for (final socket in _sockets) {
      socket.destroy();
    }
  }
}

Future<WebSocket> rexWebSocket(
  Socket socket, {
  required String path,
  required String protocol,
}) async {
  final client = HttpClient()
    ..connectionFactory = (_, _, _) async =>
        ConnectionTask.fromSocket(Future.value(socket), socket.destroy);
  try {
    return await WebSocket.connect(
      'ws://localhost$path',
      protocols: [protocol],
      compression: CompressionOptions.compressionOff,
      customClient: client,
    );
  } catch (_) {
    socket.destroy();
    rethrow;
  } finally {
    client.close();
  }
}

/// A forwarded SSH channel as the [Socket] `dart:io` wants under a WebSocket. Nothing
/// listens on the phone, where any other app could reach a loopback port.
class RexTunnelSocket extends StreamView<Uint8List> implements Socket {
  RexTunnelSocket(this._channel)
    : _sink = IOSink(_channel.sink),
      super(_channel.stream) {
    _sink.done.ignore();
  }

  final SSHForwardChannel _channel;
  final IOSink _sink;

  @override
  Encoding get encoding => _sink.encoding;

  @override
  set encoding(Encoding value) => _sink.encoding = value;

  @override
  void add(List<int> data) => _sink.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _sink.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<List<int>> stream) => _sink.addStream(stream);

  @override
  void write(Object? object) => _sink.write(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _sink.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _sink.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => _sink.writeln(object);

  @override
  Future<void> flush() => _sink.flush();

  @override
  Future<void> close() => _sink.close();

  @override
  Future<void> get done => _sink.done;

  @override
  void destroy() => _channel.destroy();

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  Uint8List getRawOption(RawSocketOption option) => option.value;

  @override
  void setRawOption(RawSocketOption option) {}

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get port => 0;

  @override
  int get remotePort => 0;
}
