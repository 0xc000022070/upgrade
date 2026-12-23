import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'package:upgrade/brand.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/platform/devices/device_link.dart';
import 'package:upgrade/platform/reason_lines.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

sealed class DevicePhase {
  const DevicePhase();
}

final class DeviceWaiting extends DevicePhase {
  const DeviceWaiting();
}

final class DeviceLive extends DevicePhase {
  const DeviceLive();
}

final class DevicePaused extends DevicePhase {
  const DevicePaused();
}

final class DeviceFailed extends DevicePhase {
  const DeviceFailed(this.reason);

  final String reason;
}

enum DeviceKey {
  back('BACK', '4'),
  home('HOME', '3'),
  recents('RECENTS', '187');

  const DeviceKey(this.label, this.keycode);

  final String label;
  final String keycode;
}

class DeviceScreenController extends ChangeNotifier {
  DeviceScreenController({
    required this._host,
    required this._link,
    required this.device,
  });

  static const longPress = Duration(milliseconds: 600);
  static const shortestDrag = Duration(milliseconds: 100);
  static const longestDrag = Duration(seconds: 2);

  final Host Function() _host;
  final HostDevice device;
  final DeviceLink _link;

  StreamSubscription<DeviceFrame>? _frames;
  DevicePhase _phase = const DeviceWaiting();
  ui.Image? _image;
  ui.Size _nativeSize = ui.Size.zero;
  bool _disposed = false;

  ({DeviceFrame frame, int run})? _next;
  bool _decoding = false;

  int? decodeWidth;

  DevicePhase get phase => _phase;
  ui.Image? get image => _image;
  ui.Size get nativeSize => _nativeSize;

  bool _held = false;
  bool _away = false;
  bool _returned = false;
  int _run = 0;

  bool get held => _held;

  void start() {
    final run = ++_run;
    _phase = const DeviceWaiting();
    notifyListeners();
    _frames = _link
        .frames(device)
        .listen(
          (frame) => _onFrame(frame, run),
          onError: (Object error) => _fail(error, run),
          onDone: () => _fail(const DeviceCaptureFailed('loop ended'), run),
          cancelOnError: true,
        );
  }

  Future<void> retry() async {
    _held = false;
    await _halt();
    _go();
  }

  Future<void> pause() async {
    _held = true;
    await _halt();
  }

  void resume() {
    _held = false;
    _go();
  }

  Future<void> setAway(bool away) async {
    _returned = _away && !away;
    _away = away;
    if (away) {
      await _halt();
    } else {
      _go();
    }
  }

  void _go() {
    if (_disposed || _held || _away || _frames != null) return;
    start();
  }

  Future<void> _halt() async {
    _run++;
    final frames = _frames;
    _frames = null;
    if (_disposed) return;
    if (_phase is! DeviceFailed) {
      _phase = const DevicePaused();
      notifyListeners();
    }
    await frames?.cancel();
  }

  void _onFrame(DeviceFrame frame, int run) {
    _next = (frame: frame, run: run);
    if (!_decoding) unawaited(_decodeLatest());
  }

  Future<void> _decodeLatest() async {
    _decoding = true;
    try {
      while (!_disposed) {
        final next = _next;
        if (next == null) break;
        _next = null;
        await _decode(next.frame, next.run);
      }
    } finally {
      _decoding = false;
    }
  }

  Future<void> _decode(DeviceFrame frame, int run) async {
    if (run != _run) return;
    ui.Image image;
    try {
      final codec = await ui.instantiateImageCodec(
        frame.bytes,
        targetWidth: decodeWidth,
      );
      image = (await codec.getNextFrame()).image;
      codec.dispose();
    } catch (error) {
      debugPrint(
        '$appSlug.devices ${_host().name} ${device.id}: decode failed: $error',
      );
      return;
    }
    if (_disposed || run != _run) {
      image.dispose();
      return;
    }
    _image?.dispose();
    _image = image;
    _returned = false;
    _nativeSize = ui.Size(frame.width.toDouble(), frame.height.toDouble());
    _phase = const DeviceLive();
    notifyListeners();
  }

  void tap(ui.Offset at) =>
      _send(DeviceCommands.tap(device, at.dx.round(), at.dy.round()));

  void press(ui.Offset at) => _swipe(at, at, longPress);

  void drag(ui.Offset from, ui.Offset to, Duration took) {
    final clamped = took < shortestDrag
        ? shortestDrag
        : took > longestDrag
        ? longestDrag
        : took;
    _swipe(from, to, clamped);
  }

  void key(DeviceKey key) => _send(DeviceCommands.key(device, key.keycode));

  void _swipe(ui.Offset from, ui.Offset to, Duration duration) => _send(
    DeviceCommands.swipe(
      device,
      from.dx.round(),
      from.dy.round(),
      to.dx.round(),
      to.dy.round(),
      duration,
    ),
  );

  void _send(String command) {
    if (!device.pressable || _phase is! DeviceLive) return;
    unawaited(
      _link.run(command).catchError((Object error) {
        debugPrint(
          '$appSlug.devices ${_host().name} ${device.id}: input: $error',
        );
      }),
    );
  }

  void _fail(Object error, int run) {
    if (run != _run) return;
    _frames = null;
    if (_disposed) return;
    debugPrint('$appSlug.devices ${_host().name} ${device.id}: $error');
    final failure = asHostFailure(error);
    if (_returned && (failure?.kind.unanswered ?? false)) {
      _returned = false;
      start();
      return;
    }
    final host = _host();
    _phase = DeviceFailed(
      failure?.reason(host.name, address: host.address) ??
          ReasonLine.streamClosed.words,
    );
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_frames?.cancel());
    _frames = null;
    _image?.dispose();
    _image = null;
    super.dispose();
  }
}
