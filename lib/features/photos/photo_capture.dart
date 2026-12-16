import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/widgets.dart';

import 'package:upgrade/design/components/dot_spinner.dart';
import 'package:upgrade/design/components/panel.dart';
import 'package:upgrade/design/spacing.dart';
import 'package:upgrade/design/tokens.dart';

Future<List<String>> capturePhotos(BuildContext context) async {
  final shots = await Navigator.of(context, rootNavigator: true).push(
    PageRouteBuilder<List<String>>(
      opaque: true,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (_, _, _) => const _PhotoCapture(),
    ),
  );
  return shots ?? const [];
}

class _PhotoCapture extends StatefulWidget {
  const _PhotoCapture();

  @override
  State<_PhotoCapture> createState() => _PhotoCaptureState();
}

class _PhotoCaptureState extends State<_PhotoCapture> {
  static const _shutter = 64.0;

  late final AppLifecycleListener _lifecycle;
  final _shots = <String>[];
  CameraController? _camera;

  /// Releasing one camera unbinds whatever the plugin has open by then, so the next open
  /// waits for it.
  Future<void> _released = Future.value();
  String? _error;
  int _opening = 0;

  @override
  void initState() {
    super.initState();
    // Not onInactive: the permission prompt alone makes the app inactive.
    _lifecycle = AppLifecycleListener(
      onHide: () => setState(_release),
      onShow: _open,
    );
    _open();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _release();
    super.dispose();
  }

  void _release() {
    _opening++;
    final camera = _camera;
    _camera = null;
    if (camera != null) {
      // ignored: a camera that fails to dispose is already gone, nothing to recover.
      _released = camera.dispose().catchError((Object _) {});
    }
  }

  Future<void> _open() async {
    final opening = ++_opening;
    bool stale() => !mounted || opening != _opening;
    setState(() => _error = null);
    try {
      await _released;
      final cameras = await availableCameras();
      if (stale()) return;
      if (cameras.isEmpty) {
        setState(() => _error = 'This phone has no camera.');
        return;
      }
      final camera = _camera = CameraController(
        cameras.firstWhere(
          (camera) => camera.lensDirection == CameraLensDirection.back,
          orElse: () => cameras.first,
        ),
        ResolutionPreset.veryHigh,
        enableAudio: false,
      );
      camera.addListener(() {
        if (!stale() && camera.value.hasError) {
          setState(() => _error = camera.value.errorDescription);
        }
      });
      await camera.initialize();
      if (!stale()) setState(() {});
    } on CameraException catch (error) {
      if (!stale()) setState(() => _error = _said(error));
    }
  }

  Future<void> _shoot(CameraController camera) async {
    try {
      final taking = camera.takePicture();
      setState(() => _error = null);
      final shot = await taking;
      if (mounted) setState(() => _shots.add(shot.path));
    } on CameraException catch (error) {
      if (mounted && camera == _camera) setState(() => _error = _said(error));
    }
  }

  static String _said(CameraException error) =>
      error.code == 'CameraAccessDenied'
      ? 'Upgrade may not use the camera. Allow it in the phone settings.'
      : error.description ?? error.code;

  @override
  Widget build(BuildContext context) {
    final camera = _camera;
    final live = camera != null && camera.value.isInitialized;
    final taking = live && camera.value.isTakingPicture;
    final ready = live && !taking;
    return ColoredBox(
      color: context.tokens.mediaBackdrop,
      child: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: live
                    ? CameraPreview(camera)
                    : _error == null
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: Spacing.md,
                        children: [
                          const DotSpinner(),
                          Text('OPENING CAMERA', style: context.tokens.prose),
                        ],
                      )
                    : null,
              ),
            ),
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.all(Spacing.screenEdge),
                child: Text(
                  error,
                  key: const ValueKey('capture-error'),
                  style: context.tokens.prose,
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(Spacing.screenEdge),
              child: Row(
                children: [
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: PanelAffordance(
                        'CANCEL',
                        key: const ValueKey('capture-cancel'),
                        showIcon: false,
                        onTap: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ),
                  Semantics(
                    button: true,
                    enabled: ready,
                    label: 'Take photo',
                    child: GestureDetector(
                      key: const ValueKey('capture-shutter'),
                      behavior: HitTestBehavior.opaque,
                      onTap: ready ? () => _shoot(camera) : null,
                      child: Container(
                        width: _shutter,
                        height: _shutter,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: ready
                                ? context.tokens.accent
                                : context.tokens.textDisabled,
                            width: Spacing.sm,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: _shots.isEmpty
                          ? null
                          : PanelAffordance(
                              'DONE ${_shots.length}',
                              key: const ValueKey('capture-done'),
                              showIcon: false,
                              color: context.tokens.accent,
                              onTap: taking
                                  ? null
                                  : () => Navigator.of(context).pop(_shots),
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
