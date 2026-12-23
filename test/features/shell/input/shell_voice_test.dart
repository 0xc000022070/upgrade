import 'dart:async';
import 'dart:typed_data';

import 'package:flterm/flterm.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/application/voice_pack.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/design/components/dot_spinner.dart';
import 'package:upgrade/design/icons/upgrade_icon.dart';
import 'package:upgrade/features/shell/session/shell_sessions.dart';
import 'package:upgrade/features/shell/input/dictation.dart';
import 'package:upgrade/features/shell/input/shell_voice.dart';
import 'package:upgrade/platform/voice/mic_relay.dart';
import 'package:upgrade/platform/voice/speech.dart';
import 'package:upgrade/platform/voice/voice_pack.dart';
import 'package:upgrade/platform/channels.dart';

import '../../../support/themed_app.dart';

const _pine = Host(
  id: 'h1',
  name: 'pine',
  address: '100.64.0.1',
  port: 22,
  user: 'alex',
  keyId: 'key-1',
);

const _speech = MethodChannel(Channels.speech);

ShellSession _session() =>
    ShellSession(number: 1, terminal: TerminalController(), host: _pine);

class _Voice implements Transcriber {
  final said = StreamController<Heard>.broadcast(sync: true);
  Future<void> Function() onFlush = () async {};
  var warmed = 0;
  var fed = 0;
  var flushed = 0;
  var dropped = 0;

  @override
  Stream<Heard> get heard => said.stream;

  @override
  void warm() => warmed++;

  @override
  void feed(Uint8List pcm) => fed += pcm.length;

  @override
  Future<void> flush() {
    flushed++;
    return onFlush();
  }

  @override
  void drop() => dropped++;
}

class _Relay implements MicRelay {
  final said = StreamController<String>(sync: true);
  late final exit = Completer<(int?, String)>();
  var fed = 0;
  var ended = false;
  var aborted = false;

  @override
  Stream<String> get lines => said.stream;

  @override
  void feed(Uint8List pcm) => fed += pcm.length;

  @override
  void end() => ended = true;

  @override
  void abort() => aborted = true;

  @override
  Future<(int?, String)> get exited => exit.future;
}

Uint8List _pcm(int value) =>
    (Int16List(1600)..fillRange(0, 1600, value)).buffer.asUint8List();

void main() {
  test('phrases join with one space', () {
    expect(appendWords('', 'fix it'), 'fix it');
    expect(appendWords('fix it  ', 'and test'), 'fix it and test');
    expect(appendWords('fix it', ''), 'fix it');
  });

  test(
    'a retype erases back to where the hearings part and types the rest',
    () {
      expect(retype('', 'list'), 'list');
      expect(retype('list the', 'list their files'), 'ir files');
      expect(
        retype('list their files', 'list the files.'),
        '\x7f' * 8 + ' files.',
      );
      expect(retype('qué tal', 'qué'), '\x7f' * 4);
      expect(retype('día', 'dio'), '\x7f\x7fio');
      expect(retype('same', 'same'), isEmpty);
    },
  );

  test('a recorder event is parsed or dropped', () {
    expect(
      SpeechEvent.parse({'type': 'level', 'level': 1.4}),
      isA<SpeechLevel>().having((e) => e.level, 'level', 1),
    );
    expect(
      SpeechEvent.parse({'type': 'pcm', 'data': _pcm(4000)}),
      isA<SpeechPcm>().having((e) => e.data.length, 'bytes', 3200),
    );
    expect(SpeechEvent.parse({'type': 'cut'}), isA<SpeechCut>());
    expect(SpeechEvent.parse({'type': 'pcm'}), isNull);
    expect(SpeechEvent.parse('cut'), isNull);
  });

  group('dictation', () {
    late StreamController<SpeechEvent> events;
    late List<String> calls;
    late String answer;
    late List<(ShellSession, String)> typed;
    late List<ShellSession> landed;
    late bool recorded;
    late _Voice voice;
    Transcriber? pack;
    Future<MicRelay?>? Function(ShellSession session)? route;
    ShellDictation? built;

    // Built on first use, inside the test's fake time: the subscription keeps the zone
    // it was made in, and a timer started from an event would otherwise be a real one.
    ShellDictation dictation() => built ??= ShellDictation(
      onType: (session, keys) => typed.add((session, keys)),
      onLanded: landed.add,
      voice: () => pack,
      relay: (session) => route?.call(session),
      events: events.stream,
    );

    String prompt() {
      final shown = <int>[];
      for (final (_, keys) in typed) {
        for (final rune in keys.runes) {
          rune == 0x7f ? shown.removeLast() : shown.add(rune);
        }
      }
      return String.fromCharCodes(shown);
    }

    setUp(() {
      events = StreamController<SpeechEvent>.broadcast(sync: true);
      calls = [];
      answer = 'listening';
      typed = [];
      landed = [];
      recorded = true;
      pack = voice = _Voice();
      route = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_speech, (call) async {
            calls.add(call.method);
            return switch (call.method) {
              'record' => answer,
              'finish' => recorded,
              _ => null,
            };
          });
    });

    tearDown(() {
      built?.dispose();
      built = null;
      unawaited(events.close());
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_speech, null);
    });

    testWidgets('a held press types the words as said and lands on lift', (
      tester,
    ) async {
      final session = _session();
      unawaited(dictation().press(session));
      await tester.pump();
      expect(voice.warmed, 1);
      expect(dictation().hearing, isTrue);
      events.add(SpeechPcm(_pcm(4000)));
      expect(voice.fed, 3200);
      voice.said.add(const HeardPartial('list the'));
      expect(prompt(), 'list the');
      voice.said.add(const HeardPartial('list their'));
      expect(prompt(), 'list their');
      voice.said.add(const HeardSettled('list the files.'));
      expect(prompt(), 'list the files.');
      voice.said.add(const HeardPartial('Then'));
      expect(prompt(), 'list the files. Then');
      expect(typed.every((t) => identical(t.$1, session)), isTrue);
      expect(landed, isEmpty);
      await tester.pump(voiceHold);
      dictation().lift();
      await tester.pump();
      expect(calls, ['record', 'finish']);
      expect(voice.flushed, 1);
      expect(dictation().hearing, isFalse);
      expect(landed.single, same(session));
      expect(prompt(), 'list the files. Then');
    });

    group('in a Claude Code tab', () {
      late _Relay relay;

      setUp(() {
        relay = _Relay();
        route = (_) async => relay;
      });

      testWidgets('a hold holds Space while Claude Code hears the phone', (
        tester,
      ) async {
        final session = _session();
        unawaited(dictation().press(session));
        await tester.pump();
        expect(voice.warmed, 0);
        events.add(SpeechPcm(_pcm(4000)));
        expect(relay.fed, 3200);
        expect(dictation().claudeHears, isFalse);
        relay.said.add('heard');
        await tester.pump(voiceHold);
        expect(dictation().claudeHears, isTrue);
        final held = typed.length;
        expect(held, greaterThan(10));
        expect(typed.every((t) => t.$2 == ' '), isTrue);
        dictation().lift();
        await tester.pump();
        expect(calls, ['record', 'finish']);
        expect(relay.ended, isTrue);
        expect(dictation().finishing, isTrue);
        expect(dictation().claudeHears, isFalse);
        await tester.pump(const Duration(milliseconds: 90));
        expect(typed.length, greaterThan(held));
        relay.said.add('done');
        await tester.pump();
        expect(landed.single, same(session));
        expect(dictation().failed, isFalse);
        final released = typed.length;
        await tester.pump(const Duration(milliseconds: 100));
        expect(typed.length, released);
      });

      testWidgets('Claude Code that never records gets its spaces erased', (
        tester,
      ) async {
        unawaited(dictation().press(_session()));
        await tester.pump(const Duration(seconds: 3));
        expect(dictation().finishing, isTrue);
        relay.said.add('done');
        await tester.pump();
        expect(dictation().failure, 'CLAUDE DID NOT LISTEN');
        expect(dictation().advice, 'TURN ON VOICE IN CLAUDE CODE');
        expect(prompt(), isEmpty);
        expect(landed, isEmpty);
        expect(relay.aborted, isTrue);
        await tester.pump(const Duration(seconds: 5));
      });

      testWidgets('a host with no sound server says what it needs', (
        tester,
      ) async {
        unawaited(dictation().press(_session()));
        await tester.pump();
        relay.exit.complete((3, ''));
        await tester.pump();
        await tester.pump();
        expect(dictation().failure, 'NO HOST AUDIO');
        await tester.pump(const Duration(seconds: 5));
      });

      testWidgets('the drag presses Escape once Claude Code records', (
        tester,
      ) async {
        unawaited(dictation().press(_session()));
        await tester.pump();
        relay.said.add('heard');
        await tester.pump(const Duration(milliseconds: 100));
        dictation().cancel();
        expect(typed.last.$2, '\x1b');
        expect(relay.aborted, isTrue);
        expect(dictation().hearing, isFalse);
      });

      testWidgets('any other program in the tab is heard by the pack', (
        tester,
      ) async {
        route = (_) async => null;
        unawaited(dictation().press(_session()));
        await tester.pump();
        expect(voice.warmed, 1);
        expect(typed, isEmpty);
        dictation().cancel();
      });
    });

    testWidgets('a short tap latches until the next tap', (tester) async {
      unawaited(dictation().press(_session()));
      await tester.pump();
      dictation().lift();
      await tester.pump(voiceHold * 2);
      expect(calls, ['record']);
      expect(dictation().hearing, isTrue);
      unawaited(dictation().press(_session()));
      dictation().lift();
      await tester.pump();
      expect(calls, ['record', 'finish']);
      dictation().cancel();
    });

    testWidgets('a hold lifted before the recorder answers still stops', (
      tester,
    ) async {
      final answered = Completer<String>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_speech, (call) async {
            calls.add(call.method);
            return call.method == 'record' ? answered.future : true;
          });
      unawaited(dictation().press(_session()));
      await tester.pump(voiceHold);
      dictation().lift();
      answered.complete('listening');
      await tester.pump();
      expect(calls, ['record', 'finish']);
      dictation().cancel();
    });

    testWidgets('silence ends in NOTHING HEARD and clears itself', (
      tester,
    ) async {
      unawaited(dictation().press(_session()));
      await tester.pump(voiceHold);
      dictation().lift();
      await tester.pump();
      expect(dictation().failure, 'NOTHING HEARD');
      expect(dictation().failed, isTrue);
      await tester.pump(const Duration(seconds: 2));
      expect(dictation().failed, isFalse);
      expect(typed, isEmpty);
      expect(landed, isEmpty);
    });

    testWidgets(
      'a refused mic and a recorder that will not start each say so',
      (tester) async {
        answer = 'denied';
        unawaited(dictation().press(_session()));
        await tester.pump();
        expect(dictation().failure, 'MIC DENIED');
        expect(dictation().advice, 'ALLOW THE MICROPHONE IN ANDROID SETTINGS');
        await tester.pump(const Duration(seconds: 5));
        answer = 'unavailable';
        unawaited(dictation().press(_session()));
        await tester.pump();
        expect(dictation().failure, 'RECORDING FAILED');
        expect(dictation().advice, 'TRY AGAIN');
        await tester.pump(const Duration(seconds: 4));
        expect(dictation().failed, isTrue);
        await tester.pump(const Duration(seconds: 1));
        expect(dictation().failed, isFalse);
      },
    );

    testWidgets('a grant starts nothing until the next press', (tester) async {
      answer = 'granted';
      unawaited(dictation().press(_session()));
      await tester.pump();
      expect(dictation().failed, isFalse);
      expect(dictation().hearing, isFalse);
    });

    testWidgets('cancel erases what it typed and drops what the model holds', (
      tester,
    ) async {
      unawaited(dictation().press(_session()));
      await tester.pump();
      voice.said.add(const HeardSettled('ñandú'));
      dictation().cancel();
      await tester.pump();
      voice.said.add(const HeardSettled('late'));
      expect(calls, ['record', 'discard']);
      expect(voice.dropped, 1);
      expect(voice.flushed, 0);
      expect(typed.last.$2, '\x7f' * 5);
      expect(prompt(), isEmpty);
      expect(dictation().failed, isFalse);
      expect(landed, isEmpty);
    });

    testWidgets('a retired tab is not written to', (tester) async {
      final session = _session();
      unawaited(dictation().press(session));
      await tester.pump();
      voice.said.add(const HeardSettled('hello'));
      session.dispose();
      voice.said.add(const HeardSettled('again'));
      await tester.pump(voiceHold);
      dictation().lift();
      await tester.pump();
      dictation().cancel();
      expect(prompt(), 'hello');
      expect(landed, isEmpty);
    });

    testWidgets('levels move out from the centre and rest once lifted', (
      tester,
    ) async {
      voice.onFlush = () => Completer<void>().future;
      unawaited(dictation().press(_session()));
      await tester.pump();
      events
        ..add(const SpeechLevel(0.2))
        ..add(const SpeechLevel(0.5))
        ..add(const SpeechLevel(0.9));
      expect(dictation().levels.value, (0.9, 0.5, 0.2));
      await tester.pump(voiceHold);
      dictation().lift();
      expect(dictation().finishing, isTrue);
      expect(dictation().levels.value, (0.0, 0.0, 0.0));
      events.add(const SpeechLevel(0.7));
      expect(dictation().levels.value, (0.0, 0.0, 0.0));
      dictation().cancel();
    });

    testWidgets('the audio still on its way after the lift is heard too', (
      tester,
    ) async {
      final finished = Completer<bool>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_speech, (call) async {
            calls.add(call.method);
            return call.method == 'record' ? answer : finished.future;
          });
      unawaited(dictation().press(_session()));
      await tester.pump(voiceHold);
      dictation().lift();
      events.add(SpeechPcm(_pcm(4000)));
      expect(voice.fed, 3200);
      expect(voice.flushed, 0);
      voice.onFlush = () async => voice.said.add(const HeardSettled('ship it'));
      finished.complete(true);
      await tester.pump();
      expect(prompt(), 'ship it');
      expect(landed, hasLength(1));
    });

    testWidgets('a model that dies ends a held take with what it had heard', (
      tester,
    ) async {
      unawaited(dictation().press(_session()));
      await tester.pump(voiceHold);
      voice.said
        ..add(const HeardSettled('so far'))
        ..add(const HeardFailed());
      await tester.pump();
      expect(prompt(), 'so far');
      expect(landed, hasLength(1));
      expect(dictation().failure, 'VOICE FAILED');
      expect(dictation().advice, 'TRY AGAIN');
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('a recording the phone lost says RECORDING FAILED', (
      tester,
    ) async {
      recorded = false;
      unawaited(dictation().press(_session()));
      await tester.pump(voiceHold);
      dictation().lift();
      await tester.pump();
      expect(voice.flushed, 0);
      expect(dictation().failure, 'RECORDING FAILED');
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('the cap ends a held take and a tapped one alike', (
      tester,
    ) async {
      unawaited(dictation().press(_session()));
      await tester.pump(voiceHold);
      voice.said.add(const HeardSettled('held'));
      events.add(const SpeechCut());
      await tester.pump();
      expect(landed, hasLength(1));
      unawaited(dictation().press(_session()));
      await tester.pump();
      dictation().lift();
      voice.said.add(const HeardSettled('tapped'));
      events.add(const SpeechCut());
      await tester.pump();
      expect(dictation().hearing, isFalse);
      expect(landed, hasLength(2));
      expect(prompt(), 'heldtapped');
    });

    Future<void> pumpCell(WidgetTester tester, {ShellSession? session}) =>
        tester.pumpWidget(
          Theme(
            data: testTheme,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Overlay(
                initialEntries: [
                  OverlayEntry(
                    builder: (context) => ListenableBuilder(
                      listenable: dictation(),
                      builder: (context, _) => Center(
                        child: VoiceCell(
                          dictation: dictation(),
                          onPress: () {
                            if (session != null) {
                              unawaited(dictation().press(session));
                            }
                          },
                          onLift: dictation().lift,
                          onDrop: dictation().cancel,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

    const target = ValueKey('shell-voice-target');

    testWidgets('a hold dragged onto the target erases the take', (
      tester,
    ) async {
      await pumpCell(tester, session: _session());
      final cell = tester.getCenter(find.byType(VoiceCell));
      final finger = await tester.startGesture(cell);
      await tester.pump();
      voice.said.add(const HeardPartial('oops'));
      expect(prompt(), 'oops');
      expect(find.byKey(target), findsNothing);
      await finger.moveBy(const Offset(0, -voiceDragSlop));
      await tester.pump();
      expect(find.byKey(target), findsOneWidget);
      await finger.moveTo(tester.getCenter(find.byKey(target)));
      await tester.pump(voiceHold);
      await finger.up();
      await tester.pump();
      expect(calls, ['record', 'discard']);
      expect(find.byKey(target), findsNothing);
      expect(dictation().failed, isFalse);
      expect(prompt(), isEmpty);
      expect(landed, isEmpty);
    });

    testWidgets('a tapped take is erased by a press dragged onto the target', (
      tester,
    ) async {
      final session = _session();
      await pumpCell(tester, session: session);
      final cell = tester.getCenter(find.byType(VoiceCell));
      await tester.tapAt(cell);
      await tester.pump(voiceHold * 2);
      expect(dictation().latched, isTrue);
      voice.said.add(const HeardSettled('scrap this'));
      final finger = await tester.startGesture(cell);
      await tester.pump();
      await finger.moveBy(const Offset(0, -voiceDragSlop));
      await tester.pump();
      await finger.moveTo(tester.getCenter(find.byKey(target)));
      await tester.pump();
      await finger.up();
      await tester.pump();
      expect(calls, ['record', 'discard']);
      expect(prompt(), isEmpty);
      expect(landed, isEmpty);
    });

    testWidgets('a hold dragged off the target and lifted still delivers', (
      tester,
    ) async {
      await pumpCell(tester, session: _session());
      final cell = tester.getCenter(find.byType(VoiceCell));
      final finger = await tester.startGesture(cell);
      await tester.pump();
      await finger.moveBy(const Offset(-voiceDragSlop * 2, 0));
      await tester.pump(voiceHold);
      expect(find.byKey(target), findsOneWidget);
      await finger.up();
      await tester.pump();
      expect(calls, ['record', 'finish']);
      expect(find.byKey(target), findsNothing);
      dictation().cancel();
    });

    testWidgets('with no pack the notice says where to get it', (tester) async {
      pack = null;
      await tester.pumpWidget(
        Theme(
          data: testTheme,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: ListenableBuilder(
              listenable: dictation(),
              builder: (context, _) => dictation().failed
                  ? VoiceNotice(dictation: dictation())
                  : const SizedBox.shrink(),
            ),
          ),
        ),
      );
      unawaited(dictation().press(_session()));
      await tester.pump();
      expect(calls, isEmpty);
      expect(find.text('NO VOICE PACK'), findsOneWidget);
      expect(
        find.text('GET THE VOICE PACK IN SYS\u00a0·\u00a0VOICE'),
        findsOneWidget,
      );
      dictation().pack = const VoicePackFetching(0.42);
      await tester.pump();
      expect(
        find.text('VOICE PACK DOWNLOADING\u00a0·\u00a042%'),
        findsOneWidget,
      );
      dictation().pack = const VoicePackReady();
      await tester.pump();
      expect(find.text('TRY AGAIN'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(find.byKey(const ValueKey('shell-voice-notice')), findsNothing);
    });

    testWidgets('the cell meters while it hears and spins while it finishes', (
      tester,
    ) async {
      final heard = Completer<void>();
      voice.onFlush = () => heard.future;
      await pumpCell(tester);
      expect(find.byType(UpgradeIcon), findsOneWidget);
      unawaited(dictation().press(_session()));
      await tester.pump();
      expect(find.byKey(const ValueKey('shell-voice-meter')), findsOneWidget);
      await tester.pump(voiceHold);
      dictation().lift();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('shell-voice-finishing')),
        findsOneWidget,
      );
      expect(find.byType(DotSpinner), findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(DotSpinner), findsOneWidget);
      voice.said.add(const HeardSettled('done'));
      heard.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byType(DotSpinner), findsNothing);
      expect(find.byType(UpgradeIcon), findsOneWidget);
    });
  });
}
