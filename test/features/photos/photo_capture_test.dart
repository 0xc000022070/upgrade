import 'dart:async';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/features/photos/photo_capture.dart';

import '../../support/themed_app.dart';

class _FakeCamera extends CameraPlatform {
  bool denied = false;
  Future<void>? ready;
  int opened = 0;
  int released = 0;
  int shots = 0;

  @override
  Future<List<CameraDescription>> availableCameras() async => const [
    CameraDescription(
      name: 'back',
      lensDirection: CameraLensDirection.back,
      sensorOrientation: 90,
    ),
  ];

  @override
  Future<int> createCameraWithSettings(
    CameraDescription description,
    MediaSettings settings,
  ) async {
    await ready;
    if (denied) throw PlatformException(code: 'CameraAccessDenied');
    return ++opened;
  }

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {}

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      Stream.value(
        CameraInitializedEvent(
          cameraId,
          1920,
          1080,
          ExposureMode.auto,
          false,
          FocusMode.auto,
          false,
        ),
      );

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) =>
      Stream.fromFuture(Future.any([]));

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      const Stream.empty();

  @override
  Widget buildPreview(int cameraId) => const SizedBox.expand();

  @override
  Future<XFile> takePicture(int cameraId) async => XFile('shot-${++shots}.jpg');

  @override
  Future<void> dispose(int cameraId) async => released++;
}

void main() {
  late _FakeCamera camera;
  List<String>? taken;

  final shutter = find.byKey(const ValueKey('capture-shutter'));
  final done = find.byKey(const ValueKey('capture-done'));

  setUp(() {
    CameraPlatform.instance = camera = _FakeCamera();
    taken = null;
  });

  Future<void> open(WidgetTester tester, {bool settle = true}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme,
        home: Builder(
          builder: (context) => GestureDetector(
            onTap: () async => taken = await capturePhotos(context),
            child: const Center(child: Text('OPEN')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('OPEN'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    if (settle) await tester.pumpAndSettle();
  }

  Future<void> shoot(WidgetTester tester) async {
    await tester.tap(shutter);
    await tester.pumpAndSettle();
  }

  testWidgets('every photo taken before DONE comes back', (tester) async {
    await open(tester);
    expect(done, findsNothing);

    await shoot(tester);
    await shoot(tester);
    expect(find.text('DONE 2'), findsOneWidget);

    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(taken, ['shot-1.jpg', 'shot-2.jpg']);
    expect(camera.released, 1);
  });

  testWidgets('CANCEL brings nothing back', (tester) async {
    await open(tester);
    await shoot(tester);

    await tester.tap(find.byKey(const ValueKey('capture-cancel')));
    await tester.pumpAndSettle();
    expect(taken, isEmpty);
    expect(camera.released, 1);
  });

  testWidgets('the wait for the camera is named until it opens', (
    tester,
  ) async {
    final ready = Completer<void>();
    camera.ready = ready.future;
    await open(tester, settle: false);
    expect(find.text('OPENING CAMERA'), findsOneWidget);

    ready.complete();
    await tester.pumpAndSettle();
    expect(find.text('OPENING CAMERA'), findsNothing);
  });

  testWidgets('a refused permission is said and nothing can be shot', (
    tester,
  ) async {
    camera.denied = true;
    await open(tester);

    expect(find.byKey(const ValueKey('capture-error')), findsOneWidget);
    await shoot(tester);
    expect(camera.shots, 0);
  });

  testWidgets('leaving the app releases the camera and keeps the photos', (
    tester,
  ) async {
    final turn = tester.binding.handleAppLifecycleStateChanged;
    turn(AppLifecycleState.resumed);
    await open(tester);
    await shoot(tester);

    turn(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    expect(camera.released, 0);

    turn(AppLifecycleState.hidden);
    await tester.pumpAndSettle();
    expect(camera.released, 1);

    turn(AppLifecycleState.inactive);
    turn(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(camera.opened, 2);
    await shoot(tester);
    expect(find.text('DONE 2'), findsOneWidget);
  });
}
