import 'dart:async';
import 'dart:typed_data';

import 'package:flterm/flterm.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/platform/herdr/agent_kind.dart';
import 'package:upgrade/platform/herdr/agent_state.dart';
import 'package:upgrade/application/voice_pack.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/design/components/dot_spinner.dart';
import 'package:upgrade/design/icons/upgrade_icon.dart';
import 'package:upgrade/features/shell/session/shell_sessions.dart';
import 'package:upgrade/features/shell/input/shell_voice.dart';
import 'package:upgrade/platform/herdr/herdr_client.dart';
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

ShellSession _session({String? command, String? title, PaneRef? pane}) =>
    ShellSession(number: 1, terminal: TerminalController(), host: _pine)
      ..command = command
      ..title = title
      ..pane = pane;

AgentSnapshot _agent(String agent, String pane) => AgentSnapshot(
  session: 'lab',
  paneId: pane,
  agent: agent,
  state: const WorkingState(),
  terminalTitleStripped: '',
  workspaceId: 'w1',
  cwd: '/home/alex',
  stateChangeSeq: 1,
);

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

Uint8List _pcm(int value) =>
    (Int16List(1600)..fillRange(0, 1600, value)).buffer.asUint8List();

void main() {
  group('the agent behind a tab', () {
    test('is the one herdr reports on its pane, before anything else', () {
      final session = _session(
        command: 'claude',
        pane: (session: 'lab', pane: 'w1:p2'),
      );
      expect(
        shellAgent(session, [
          _agent('claude', 'w1:p1'),
          _agent('codex', 'w1:p2'),
        ]),
        isA<CodexKind>(),
      );
    });

    test('is read off the command as a word, not a substring', () {
      expect(
        shellAgent(_session(command: 'codex'), const []),
        isA<CodexKind>(),
      );
      expect(
        shellAgent(_session(command: 'cd ~/x && claude --resume'), const []),
        isA<ClaudeKind>(),
      );
      expect(
        shellAgent(_session(command: '/usr/bin/codex'), const []),
        isA<CodexKind>(),
      );
      expect(shellAgent(_session(command: 'claudette'), const []), isNull);
      expect(shellAgent(_session(command: 'vim codex.md'), const []), isNull);
    });

    test('falls back on the title the agent set', () {
      expect(
        shellAgent(_session(title: '✳ Refactor the parser'), const []),
        isA<ClaudeKind>(),
      );
      expect(shellAgent(_session(title: 'Codex'), const []), isA<CodexKind>());
      expect(shellAgent(_session(title: 'zsh'), const []), isNull);
      expect(shellAgent(_session(), const []), isNull);
    });
  });

  test('words join a draft with one space', () {
    expect(appendWords('', 'fix it'), 'fix it');
    expect(appendWords('fix it  ', 'and test'), 'fix it and test');
    expect(appendWords('fix it', ''), 'fix it');
  });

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
    late List<(ShellSession, String)> delivered;
    late bool recorded;
    late _Voice voice;
    Transcriber? pack;
    ShellDictation? built;

    // Built on first use, inside the test's fake time: the subscription keeps the zone
    // it was made in, and a timer started from an event would otherwise be a real one.
    ShellDictation dictation() => built ??= ShellDictation(
      onWords: (session, words) => delivered.add((session, words)),
      voice: () => pack,
      events: events.stream,
    );

    setUp(() {
      events = StreamController<SpeechEvent>.broadcast(sync: true);
      calls = [];
      answer = 'listening';
      delivered = [];
      recorded = true;
      pack = voice = _Voice();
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

    testWidgets('a held press shows the words as said and lands them on lift', (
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
      expect(dictation().partial, 'list the');
      expect(dictation().heard, 'list the');
      voice.said.add(const HeardSettled('list the files'));
      expect(dictation().settled, 'list the files');
      expect(dictation().partial, isEmpty);
      await tester.pump(voiceHold);
      dictation().lift();
      await tester.pump();
      expect(calls, ['record', 'finish']);
      expect(voice.flushed, 1);
      expect(dictation().hearing, isFalse);
      expect(delivered.single.$1, same(session));
      expect(delivered.single.$2, 'list the files');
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
      expect(dictation().showing, isTrue);
      await tester.pump(const Duration(seconds: 2));
      expect(dictation().showing, isFalse);
      expect(delivered, isEmpty);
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
        expect(dictation().showing, isTrue);
        await tester.pump(const Duration(seconds: 1));
        expect(dictation().showing, isFalse);
      },
    );

    testWidgets('a grant starts nothing until the next press', (tester) async {
      answer = 'granted';
      unawaited(dictation().press(_session()));
      await tester.pump();
      expect(dictation().showing, isFalse);
    });

    testWidgets('cancel drops the words and what the model still holds', (
      tester,
    ) async {
      unawaited(dictation().press(_session()));
      await tester.pump();
      voice.said.add(const HeardSettled('never mind'));
      dictation().cancel();
      await tester.pump();
      voice.said.add(const HeardSettled('late'));
      expect(calls, ['record', 'discard']);
      expect(voice.dropped, 1);
      expect(voice.flushed, 0);
      expect(dictation().showing, isFalse);
      expect(delivered, isEmpty);
    });

    testWidgets('a retired tab is not written to', (tester) async {
      final session = _session();
      unawaited(dictation().press(session));
      await tester.pump();
      voice.said.add(const HeardSettled('hello'));
      session.dispose();
      await tester.pump(voiceHold);
      dictation().lift();
      await tester.pump();
      expect(delivered, isEmpty);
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
      expect(delivered.single.$2, 'ship it');
    });

    testWidgets('a pause settles the open phrase and a resume joins on', (
      tester,
    ) async {
      unawaited(dictation().press(_session()));
      await tester.pump();
      dictation().lift();
      voice.said.add(const HeardPartial('first'));
      voice.onFlush = () async => voice.said.add(const HeardSettled('first.'));
      dictation().pause();
      await tester.pump();
      expect(dictation().paused, isTrue);
      expect(dictation().transcribing, isFalse);
      expect(dictation().heard, 'first.');
      dictation().resume();
      await tester.pump();
      expect(dictation().listening, isTrue);
      voice.onFlush = () async => voice.said.add(const HeardSettled('Second.'));
      dictation().done();
      await tester.pump();
      expect(calls, ['record', 'finish', 'record', 'finish']);
      expect(delivered.single.$2, 'first. Second.');
    });

    testWidgets(
      'a stretch that fails shows while paused, and a resume clears it',
      (tester) async {
        unawaited(dictation().press(_session()));
        await tester.pump();
        dictation().lift();
        voice.said.add(const HeardSettled('keep this'));
        voice.onFlush = () async => throw const TranscriptionFailed('load');
        dictation().pause();
        await tester.pump();
        expect(dictation().paused, isTrue);
        expect(dictation().failure, 'VOICE FAILED');
        voice.onFlush = () async {};
        dictation().resume();
        await tester.pump();
        expect(dictation().failure, isNull);
        dictation().done();
        await tester.pump();
        expect(delivered.single.$2, 'keep this');
      },
    );

    testWidgets('a model that dies ends a held take with what it had heard', (
      tester,
    ) async {
      unawaited(dictation().press(_session()));
      await tester.pump(voiceHold);
      voice.said
        ..add(const HeardSettled('so far'))
        ..add(const HeardFailed());
      await tester.pump();
      expect(delivered.single.$2, 'so far');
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

    testWidgets('the cap ends a held take and pauses a tapped one', (
      tester,
    ) async {
      unawaited(dictation().press(_session()));
      await tester.pump(voiceHold);
      voice.said.add(const HeardSettled('held'));
      events.add(const SpeechCut());
      await tester.pump();
      expect(delivered.single.$2, 'held');
      unawaited(dictation().press(_session()));
      await tester.pump();
      dictation().lift();
      events.add(const SpeechCut());
      await tester.pump();
      expect(dictation().paused, isTrue);
      dictation().cancel();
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

    testWidgets('a hold dragged onto the target throws the take away', (
      tester,
    ) async {
      await pumpCell(tester, session: _session());
      final cell = tester.getCenter(find.byType(VoiceCell));
      final finger = await tester.startGesture(cell);
      await tester.pump();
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
      expect(dictation().showing, isFalse);
      expect(delivered, isEmpty);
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

    Future<void> pumpFloat(WidgetTester tester) => tester.pumpWidget(
      Theme(
        data: testTheme,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(size: Size(400, 800)),
            child: ListenableBuilder(
              listenable: dictation(),
              builder: (context, _) => dictation().showing
                  ? VoiceFloat(dictation: dictation())
                  : const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );

    testWidgets('the float carries pause and done once the take is tapped', (
      tester,
    ) async {
      await pumpFloat(tester);
      unawaited(dictation().press(_session()));
      await tester.pump();
      expect(find.text('LISTENING'), findsOneWidget);
      expect(find.byKey(const ValueKey('shell-voice-done')), findsNothing);
      dictation().lift();
      await tester.pump();
      voice.said.add(const HeardPartial('make it'));
      await tester.pump();
      expect(find.textContaining('make it'), findsOneWidget);
      voice.onFlush = () async => voice.said.add(const HeardSettled('make it'));
      await tester.tap(find.byKey(const ValueKey('shell-voice-pause')));
      await tester.pump();
      expect(find.text('PAUSED'), findsOneWidget);
      expect(find.bySemanticsLabel('RESUME'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('shell-voice-done')));
      await tester.pump();
      expect(delivered.single.$2, 'make it');
    });

    testWidgets('with no pack the float says where to get it', (tester) async {
      pack = null;
      await pumpFloat(tester);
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
      expect(find.byKey(const ValueKey('shell-voice-float')), findsNothing);
    });

    testWidgets('an agent tab reads the words in its composer, not the float', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: testTheme,
          home: Scaffold(
            body: ListenableBuilder(
              listenable: dictation(),
              builder: (context, _) => Column(
                children: [
                  Expanded(
                    child: dictation().showing
                        ? VoiceFloat(dictation: dictation(), preview: false)
                        : const SizedBox.shrink(),
                  ),
                  VoiceComposer(
                    draft: (agent: const ClaudeKind(), text: 'fix'),
                    live: dictation().hearing ? dictation().heard : null,
                    onEdit: (_) {},
                    onCancel: () {},
                    onSend: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      TextField field() => tester.widget(find.byType(TextField));
      expect(field().controller!.text, 'fix');
      expect(field().enabled, isTrue);
      unawaited(dictation().press(_session()));
      await tester.pump();
      voice.said
        ..add(const HeardSettled('the parser.'))
        ..add(const HeardPartial('And'));
      await tester.pump();
      expect(field().controller!.text, 'fix the parser. And');
      expect(field().enabled, isFalse);
      expect(find.byKey(const ValueKey('shell-voice-heard')), findsNothing);
      dictation().cancel();
      await tester.pump();
      expect(field().controller!.text, 'fix');
      expect(field().enabled, isTrue);
    });

    testWidgets('the float dropped on the close target throws the take away', (
      tester,
    ) async {
      await pumpFloat(tester);
      unawaited(dictation().press(_session()));
      await tester.pump();
      dictation().lift();
      await tester.pump();
      final handle = find.byKey(const ValueKey('shell-voice-float-handle'));
      final finger = await tester.startGesture(tester.getCenter(handle));
      await finger.moveBy(const Offset(-40, 0));
      await tester.pump();
      final target = find.byKey(const ValueKey('shell-voice-float-target'));
      expect(target, findsOneWidget);
      await finger.moveTo(tester.getCenter(target));
      await tester.pump();
      await finger.up();
      await tester.pump();
      expect(calls, ['record', 'discard']);
      expect(dictation().showing, isFalse);
      expect(delivered, isEmpty);
    });

    const floatHandle = ValueKey('shell-voice-float-handle');
    const floatTarget = ValueKey('shell-voice-float-target');

    testWidgets('the float rests clear of the target and a nudge never drops', (
      tester,
    ) async {
      await pumpFloat(tester);
      unawaited(dictation().press(_session()));
      await tester.pump();
      final panel = tester.getRect(
        find.byKey(const ValueKey('shell-voice-float')),
      );
      expect(800 - panel.bottom, greaterThanOrEqualTo(voiceFloatRest));
      final finger = await tester.startGesture(
        tester.getCenter(find.byKey(floatHandle)),
      );
      await finger.moveBy(const Offset(0, voiceDragSlop / 2));
      await tester.pump();
      expect(find.byKey(floatTarget), findsNothing);
      await finger.up();
      await tester.pump();
      expect(dictation().hearing, isTrue);
      dictation().cancel();
    });

    testWidgets('the float stays on screen when its area shrinks', (
      tester,
    ) async {
      var height = 800.0;
      late StateSetter resize;
      await tester.pumpWidget(
        Theme(
          data: testTheme,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: StatefulBuilder(
              builder: (context, setState) {
                resize = setState;
                return Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 400,
                    height: height,
                    child: ListenableBuilder(
                      listenable: dictation(),
                      builder: (context, _) => dictation().showing
                          ? VoiceFloat(dictation: dictation())
                          : const SizedBox.shrink(),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      unawaited(dictation().press(_session()));
      await tester.pump();
      await tester.drag(find.byKey(floatHandle), const Offset(0, -600));
      await tester.pumpAndSettle();
      resize(() => height = 300);
      await tester.pumpAndSettle();
      final panel = tester.getRect(
        find.byKey(const ValueKey('shell-voice-float')),
      );
      expect(panel.top, greaterThanOrEqualTo(0));
      expect(panel.bottom, lessThanOrEqualTo(300));
      dictation().cancel();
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
      expect(find.byType(DotSpinner), findsNothing);
      expect(find.byType(UpgradeIcon), findsOneWidget);
    });
  });
}
