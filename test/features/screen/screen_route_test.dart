import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/design/components/key_cell.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';
import 'package:upgrade/application/agents/agents.dart';
import 'package:upgrade/application/hosts/host_providers.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/design/spacing.dart';
import 'package:upgrade/features/screen/framebuffer_view.dart';
import 'package:upgrade/features/screen/host_screen.dart';
import 'package:upgrade/features/screen/screen_controller.dart';
import 'package:upgrade/platform/ssh/keys.dart';
import 'package:upgrade/platform/vnc/keysyms.dart';
import 'package:upgrade/platform/vnc/rfb_messages.dart';
import 'package:upgrade/platform/vnc/vnc_tunnel.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/application/providers.dart';

import '../../support/vnc_channel.dart';
import '../../support/themed_app.dart';

const _oak = Host(
  id: 'h1',
  name: 'oak',
  address: '10.0.2.2',
  port: 357,
  user: 'developer',
  keyId: 'k1',
);

/// What Android reserves at the left edge for its own back gesture. A pointer that goes
/// down inside it never reaches the app.
const gestureInset = 24.0;

Future<void> pumpRoute(
  WidgetTester tester, {
  required VncOpener open,
  bool edgeGesture = false,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      retry: noRetry,
      child: MaterialApp(
        theme: testTheme,
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              systemGestureInsets: edgeGesture
                  ? const EdgeInsets.symmetric(horizontal: gestureInset)
                  : EdgeInsets.zero,
            ),
            child: HostScreenRoute(host: _oak, open: open),
          ),
        ),
      ),
    ),
  );
}

/// Decoding an image and tearing a stream down are real async: the fake clock a widget
/// test runs on never advances them.
Future<void> settleAsync(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 60)),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the breadcrumb stands alone once the screen is live', (
    tester,
  ) async {
    late FakeVncConnection connection;
    final gate = Completer<void>();
    await pumpRoute(
      tester,
      open: (host, {prompt}) async {
        await gate.future;
        connection = await FakeVncConnection.open();
        return connection;
      },
    );

    expect(find.text('/ OAK SCREEN'), findsOneWidget);
    expect(find.text('CONNECTING'), findsWidgets);
    expect(
      find.byKey(const ValueKey('key-KEYBOARD')),
      findsNothing,
      reason: 'nothing to type at yet',
    );

    gate.complete();
    await tester.pumpAndSettle();

    expect(find.text('LIVE'), findsNothing);
    expect(find.text('KEYS'), findsNothing);
    expect(find.text('/ OAK SCREEN'), findsOneWidget);
    expect(find.byKey(const ValueKey('key-KEYBOARD')), findsOneWidget);

    connection.feedFrame();
    await settleAsync(tester);

    expect(find.byType(FramebufferView), findsOneWidget);
    expect(find.text('CONNECTING'), findsNothing);
  });

  testWidgets(
    'a refused channel is a reason line with RETRY, and RETRY reconnects',
    (tester) async {
      var attempts = 0;
      late FakeVncConnection connection;
      await pumpRoute(
        tester,
        open: (host, {prompt}) async {
          attempts++;
          if (attempts == 1) {
            throw const HostFailure(
              HostFailureKind.tunnelRefused,
              detail: 'administratively prohibited',
            );
          }
          connection = await FakeVncConnection.open();
          return connection;
        },
      );
      await tester.pumpAndSettle();

      expect(find.text('tunnel refused'), findsWidgets);
      expect(find.text('RETRY'), findsOneWidget);

      await tester.tap(find.text('RETRY'));
      await tester.pumpAndSettle();

      expect(attempts, 2);
      expect(find.text('tunnel refused'), findsNothing);
      expect(find.text('RETRY'), findsNothing);

      connection.feedFrame();
      await settleAsync(tester);
      expect(find.byType(FramebufferView), findsOneWidget);
    },
  );

  testWidgets('missing VNC credentials point directly to host editing', (
    tester,
  ) async {
    await pumpRoute(
      tester,
      open: (host, {prompt}) async =>
          throw const HostFailure.passwordNeeded('server offers 2'),
    );
    await tester.pumpAndSettle();

    expect(find.text('VNC password missing'), findsWidgets);
    expect(find.text('EDIT HOST'), findsWidgets);
    expect(find.text('RETRY'), findsNothing);
  });

  testWidgets('a host whose private key is gone reads as a rejected key', (
    tester,
  ) async {
    await pumpRoute(
      tester,
      open: (host, {prompt}) async =>
          throw const HostFailure.keyRejected('no private key stored'),
    );
    await tester.pumpAndSettle();

    expect(find.text('key rejected'), findsWidgets);
    expect(find.text('RETRY'), findsOneWidget);
  });

  testWidgets(
    'the bar comes with the picture and its last cell is the keyboard',
    (tester) async {
      await pumpRoute(tester, open: _liveOpen());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('key-CTRL')), findsOneWidget);
      expect(keyboardUp(tester), isFalse);

      final keyboard = find.byKey(const ValueKey('key-KEYBOARD'));
      expect(tester.getRect(keyboard).right, 800);
      await tester.tap(keyboard);
      await tester.pumpAndSettle();
      expect(keyboardUp(tester), isTrue);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();

      await tester.tap(keyboard);
      await tester.pumpAndSettle();
      expect(keyboardUp(tester), isFalse);
      expect(find.byKey(const ValueKey('key-CTRL')), findsOneWidget);
    },
  );

  testWidgets('with crop armed only the crop cell answers', (tester) async {
    late FakeVncConnection connection;
    await pumpRoute(tester, open: _liveOpen((c) => connection = c));
    await tester.pumpAndSettle();
    connection.feedFrame();
    await settleAsync(tester);

    FramebufferView view() =>
        tester.widget<FramebufferView>(find.byType(FramebufferView));
    Future<void> tap(String label) async {
      await tester.tap(find.byKey(ValueKey('key-$label')), warnIfMissed: false);
      await tester.pumpAndSettle();
    }

    await tap('CROP');
    expect(view().cropping, isTrue);

    final before = connection.channel.sent.length;
    await tap('ESC');
    await tap('KEYBOARD');
    await tap('SCROLL');
    expect(keyEvents(connection.channel.sent.sublist(before)), isEmpty);
    expect(keyboardUp(tester), isFalse);
    expect(view().scrolling, isFalse);

    await tap('CROP');
    expect(view().cropping, isFalse);
    await tap('SCROLL');
    expect(view().scrolling, isTrue);
  });

  testWidgets('a hidden app asks for no update until it is shown again', (
    tester,
  ) async {
    late FakeVncConnection connection;
    await pumpRoute(tester, open: _liveOpen((c) => connection = c));
    await settleAsync(tester);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    final before = connection.channel.sent.length;
    connection.feedFrame();
    await settleAsync(tester);
    expect(connection.channel.sent.length, before);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    ProviderScope.containerOf(tester.element(find.byType(HostScreenRoute)))
        .read(agentsWakeProvider.notifier)
        .state++;
    await settleAsync(tester);
    final after = connection.channel.sent.sublist(before);
    expect(after, hasLength(10));
    expect(after.first, Rfb.messageFramebufferUpdateRequest);
  });

  testWidgets('an app left by BACK asks for updates again when it returns', (
    tester,
  ) async {
    late FakeVncConnection connection;
    await pumpRoute(tester, open: _liveOpen((c) => connection = c));
    await settleAsync(tester);

    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.detached,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    final before = connection.channel.sent.length;
    connection.feedFrame();
    await settleAsync(tester);
    expect(connection.channel.sent.length, before);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    ProviderScope.containerOf(tester.element(find.byType(HostScreenRoute)))
        .read(agentsWakeProvider.notifier)
        .state++;
    await settleAsync(tester);
    final after = connection.channel.sent.sublist(before);
    expect(after, hasLength(10));
    expect(after.first, Rfb.messageFramebufferUpdateRequest);
  });

  testWidgets('the bar is one row of 36, modifiers first', (tester) async {
    await pumpRoute(tester, open: _liveOpen());
    await tester.pumpAndSettle();

    Rect box(String label) =>
        tester.getRect(find.byKey(ValueKey('key-$label')));

    const order = ['SUPER', 'CTRL', 'ALT', 'SHIFT', 'ESC', 'TAB', 'END'];
    const pinned = ['ARROWS', 'SCROLL', 'CROP', 'KEYBOARD'];
    for (final label in order) {
      expect(box(label).top, box('SUPER').top, reason: '$label is on the row');
      expect(box(label).width, greaterThanOrEqualTo(RowMetrics.minHeight));
    }
    for (var i = 1; i < order.length; i++) {
      expect(
        box(order[i]).left,
        moreOrLessEquals(box(order[i - 1]).right),
        reason: '${order[i]} follows ${order[i - 1]}',
      );
    }
    expect(box('SUPER').height, lessThanOrEqualTo(RowMetrics.minHeight));

    expect(
      box('ARROWS').left,
      closeTo(box('END').right + Borders.hairline, 0.01),
    );
    for (var i = 1; i < pinned.length; i++) {
      expect(box(pinned[i]).left, box(pinned[i - 1]).right);
    }
  });

  testWidgets('a drag down on a modifier arms it for two keys', (tester) async {
    late FakeVncConnection connection;
    await pumpRoute(tester, open: _liveOpen((c) => connection = c));
    await tester.pumpAndSettle();

    final before = connection.channel.sent.length;
    await tester.drag(
      find.byKey(const ValueKey('key-CTRL')),
      const Offset(0, 40),
    );
    await tester.pumpAndSettle();
    expect(find.text('CTRL(x2)'), findsOneWidget);

    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byKey(const ValueKey('key-TAB')));
      await tester.pumpAndSettle();
    }

    expect(keyEvents(connection.channel.sent.sublist(before)), [
      (Keysyms.control, true),
      (Keysyms.tab, true),
      (Keysyms.tab, false),
      (Keysyms.control, false),
      (Keysyms.control, true),
      (Keysyms.tab, true),
      (Keysyms.tab, false),
      (Keysyms.control, false),
      (Keysyms.tab, true),
      (Keysyms.tab, false),
    ]);
    expect(find.text('CTRL'), findsOneWidget);
  });

  testWidgets('a press latches a modifier until it is tapped off', (
    tester,
  ) async {
    late FakeVncConnection connection;
    await pumpRoute(tester, open: _liveOpen((c) => connection = c));
    await tester.pumpAndSettle();

    final before = connection.channel.sent.length;
    await tester.longPress(find.byKey(const ValueKey('key-SHIFT')));
    await tester.pumpAndSettle();
    expect(find.text('SHIFT(∞)'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('key-TAB')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '${_sentinel}a');
    await tester.pumpAndSettle();
    expect(find.text('SHIFT(∞)'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('key-SHIFT')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('key-TAB')));
    await tester.pumpAndSettle();

    expect(keyEvents(connection.channel.sent.sublist(before)), [
      (Keysyms.shift, true),
      (Keysyms.tab, true),
      (Keysyms.tab, false),
      (Keysyms.shift, false),
      (Keysyms.shift, true),
      (0x41, true),
      (0x41, false),
      (Keysyms.shift, false),
      (Keysyms.tab, true),
      (Keysyms.tab, false),
    ]);
  });

  testWidgets('the bar survives the keyboard closing itself', (tester) async {
    await pumpRoute(tester, open: _liveOpen());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('key-KEYBOARD')));
    await tester.pumpAndSettle();
    expect(keyboardUp(tester), isTrue);

    // The platform drops the input connection and [EditableText] answers that by unfocusing.
    // Nothing tells the route directly.
    tester.testTextInput.closeConnection();
    await tester.pumpAndSettle();

    expect(keyboardUp(tester), isFalse);
    expect(
      find.byKey(const ValueKey('key-CTRL')),
      findsOneWidget,
      reason: 'the bar is not the keyboard and does not leave with it',
    );
  });

  testWidgets('a mouse on a key leaves the keyboard up', (tester) async {
    await pumpRoute(tester, open: _liveOpen());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('key-KEYBOARD')));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey('key-ESC')),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(keyboardUp(tester), isTrue);
  });

  testWidgets('a keyboard the system took away comes back on the next tap', (
    tester,
  ) async {
    await pumpRoute(tester, open: _liveOpen());
    await tester.pumpAndSettle();
    final keyboard = find.byKey(const ValueKey('key-KEYBOARD'));
    bool lit() => tester.widget<KeyCell>(keyboard).armed;

    await tester.tap(keyboard);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    expect(lit(), isTrue);

    tester.testTextInput.hide();
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(keyboardUp(tester), isTrue, reason: 'the field keeps its focus');
    expect(lit(), isFalse);

    await tester.tap(keyboard);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
  });

  testWidgets('the bar sends a letter, ESC, END and an arrow', (tester) async {
    late FakeVncConnection connection;
    await pumpRoute(tester, open: _liveOpen((c) => connection = c));
    await tester.pumpAndSettle();

    expect(find.text('ENTER'), findsNothing);
    expect(find.text('DONE'), findsNothing);

    final before = connection.channel.sent.length;

    await tester.enterText(find.byType(EditableText), '${_sentinel}h');
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('key-ESC')));
    await tester.tap(find.byKey(const ValueKey('key-END')));
    await tester.drag(
      find.byKey(const ValueKey('key-ARROWS')),
      const Offset(-16, 0),
    );
    await tester.pumpAndSettle();

    expect(keyEvents(connection.channel.sent.sublist(before)), [
      (0x68, true),
      (0x68, false),
      (Keysyms.escape, true),
      (Keysyms.escape, false),
      (Keysyms.end, true),
      (Keysyms.end, false),
      (Keysyms.left, true),
      (Keysyms.left, false),
    ]);
  });

  testWidgets('SHIFT is sticky and arms exactly one key', (tester) async {
    late FakeVncConnection connection;
    await pumpRoute(tester, open: _liveOpen((c) => connection = c));
    await tester.pumpAndSettle();

    final before = connection.channel.sent.length;

    await tester.tap(find.byKey(const ValueKey('key-SHIFT')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('key-TAB')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('key-TAB')));
    await tester.pumpAndSettle();

    expect(keyEvents(connection.channel.sent.sublist(before)), [
      (Keysyms.shift, true),
      (Keysyms.tab, true),
      (Keysyms.tab, false),
      (Keysyms.shift, false),
      (Keysyms.tab, true),
      (Keysyms.tab, false),
    ]);
  });

  testWidgets('a newline from the IME is Return, not a character', (
    tester,
  ) async {
    late FakeVncConnection connection;
    await pumpRoute(tester, open: _liveOpen((c) => connection = c));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('key-KEYBOARD')));
    await tester.pumpAndSettle();

    // Gboard draws ↵ rather than a checkmark because the field asks for a multiline input
    // type.
    final field = tester.widget<EditableText>(find.byType(EditableText));
    expect(field.keyboardType, TextInputType.multiline);
    expect(field.textInputAction, TextInputAction.newline);
    expect(field.enableIMEPersonalizedLearning, isFalse);

    final before = connection.channel.sent.length;
    await tester.enterText(find.byType(EditableText), '$_sentinel\n');
    await tester.pumpAndSettle();

    expect(keyEvents(connection.channel.sent.sublist(before)), [
      (Keysyms.enter, true),
      (Keysyms.enter, false),
    ]);
    // 0x0A is a C0 control with no keysym of its own; `forCharacter` would send it as
    // Unicode.
    expect(
      keyEvents(connection.channel.sent.sublist(before)),
      isNot(contains((Keysyms.forCharacter('\n'), true))),
    );
  });

  testWidgets('leaving the route closes the channel and the client', (
    tester,
  ) async {
    late FakeVncConnection connection;
    final store = MemoryPrivateKeyStore();
    await store.write(_oak.keyId, 'PRIVATE');
    Future<VncConnection> open(Host host, {HostKeyPrompt? prompt}) async {
      connection = await FakeVncConnection.open();
      return connection;
    }

    await tester.pumpWidget(
      ProviderScope(
        retry: noRetry,
        overrides: [privateKeyStoreProvider.overrideWithValue(store)],
        child: MaterialApp(
          theme: testTheme,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => HostScreenRoute(host: _oak, open: open),
                ),
              ),
              child: const Text('GO'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('GO'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('key-KEYBOARD')), findsOneWidget);
    expect(connection.closed, isFalse);

    await tester.tap(find.text('/ OAK SCREEN'));
    await tester.pumpAndSettle();
    await settleAsync(tester);

    expect(connection.closed, isTrue);
    expect(
      () => connection.rfb.framebuffer,
      returnsNormally,
      reason: 'closing must not throw on the way out',
    );
    connection.rfb.sendPointer(x: 0, y: 0, buttonMask: RfbButtons.left);
  });
}

VncOpener _liveOpen([void Function(FakeVncConnection)? keep]) =>
    (host, {prompt}) async {
      final connection = await FakeVncConnection.open();
      keep?.call(connection);
      return connection;
    };

/// A [FocusNode] outlives its widget, so a field reparented out from under the IME still
/// reads as focused while the connection behind it is gone. Both halves are asserted.
bool keyboardUp(WidgetTester tester) =>
    tester.testTextInput.hasAnyClients &&
    tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus;

/// A run of zero-width spaces, so a backspace with nothing typed is still an edit.
const _sentinel = '​​​​​​​​';

List<(int, bool)> keyEvents(Uint8List written) {
  final data = ByteData.sublistView(written);
  final out = <(int, bool)>[];
  for (var at = 0; at + 8 <= written.length; at += 8) {
    if (data.getUint8(at) != Rfb.messageKeyEvent) continue;
    out.add((data.getUint32(at + 4), data.getUint8(at + 1) == 1));
  }
  return out;
}
