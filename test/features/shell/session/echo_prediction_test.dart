import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/features/shell/session/echo_prediction.dart';

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  late List<String> shown;
  late EchoPrediction echo;

  void key(String s) => echo.typed(_b(s), eligible: true);
  void host(String s) => echo.hostOutput(_b(s));

  setUp(() {
    shown = [];
    echo = EchoPrediction(onChange: shown.add);
    key('a');
    host('a');
    key('b');
    host('\x1b[1mb\x1b[0m');
  });

  tearDown(() => echo.dispose());

  test('shows a key after two echoed ones and drops it when the host echoes it', () {
    key('c');
    expect(shown.last, 'c');
    host('c');
    expect(shown.last, '');
  });

  test('backspace blanks the cell left of the cursor', () {
    key('\x7f');
    expect(shown.last, '\b');
    key('x');
    expect(shown.last, '\bx');
    host('\b \bx');
    expect(shown.last, '');
  });

  test('a prompt that echoes nothing never shows', () {
    key('\r');
    shown.clear();
    key('s');
    key('e');
    key('c');
    expect(shown, isEmpty);
    echo.expire();
    key('x');
    expect(shown, isEmpty);
  });

  test('control keys and ineligible screens drop the guess', () {
    key('c');
    expect(shown.last, 'c');
    echo.typed(_b('d'), eligible: false);
    expect(shown.last, '');
  });
}
