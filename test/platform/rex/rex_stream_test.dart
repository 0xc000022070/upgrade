import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/platform/rex/rex_stream.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

import '../../support/host_failure_matchers.dart';

/// The nonce is past 2^63, where a signed read would print a minus.
final _welcome = Uint8List(32)
  ..[0] = 0x81
  ..fillRange(24, 32, 0xff);
const _nonce = '18446744073709551615';

String _said(String json, {String nonce = _nonce}) =>
    '\x1b_rex1;$nonce;$json\x1b\\';

void main() {
  final wire = [
    'SNAP\x1b[31m',
    _said('{"type":"resize","owner":"client:a"}'),
    'out\x1b',
    '_not ours\x1b\\',
    _said('{"type":"child_exited","exit_code":9}', nonce: '1'),
    _said('{"type":"theme"}'),
    'é',
    _said('{"type":"child_exited","exit_code":0}'),
  ].join();

  String read(int chunk) {
    final decoder = RexStreamDecoder.welcomed(_welcome);
    final bytes = utf8.encode(wire);
    final snapshot = BytesBuilder();
    final output = BytesBuilder();
    final rest = <String>[];
    for (var at = 0; at < bytes.length; at += chunk) {
      final end = (at + chunk).clamp(0, bytes.length);
      for (final event in decoder.add(bytes.sublist(at, end))) {
        switch (event) {
          case RexSnapshot(:final bytes):
            snapshot.add(bytes);
          case RexOutput(:final bytes):
            output.add(bytes);
          case RexResized(:final owner):
            rest.add('$owner');
          case RexExited(:final code):
            rest.add('$code');
          case RexDisplaced():
        }
      }
    }
    return [
      utf8.decode(snapshot.takeBytes()),
      utf8.decode(output.takeBytes()),
      ...rest,
    ].join('|');
  }

  test('a stream reads the same however it is cut', () {
    final forged = _said('{"type":"child_exited","exit_code":9}', nonce: '1');
    final expected = 'SNAP\x1b[31m|out\x1b_not ours\x1b\\$forgedé|client:a|0';
    for (var chunk = 1; chunk <= wire.length + 1; chunk++) {
      expect(read(chunk), expected, reason: 'in chunks of $chunk');
    }
  });

  test('a refused stream is a lost one', () {
    expect(
      () => RexStreamDecoder.welcomed(Uint8List.fromList([0x82, 1])),
      throwsA(isFailureOf(HostFailureKind.streamClosed)),
    );
  });
}
