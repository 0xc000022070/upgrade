import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:upgrade/platform/ssh/host_failure.dart';
import 'package:upgrade/platform/reason_lines.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/platform/devices/device_link.dart';
import 'package:upgrade/platform/herdr/herdr_client.dart';
import 'package:upgrade/features/devices/device_dock.dart';
import 'package:upgrade/brand.dart';

typedef DeviceLinkOpener = DeviceLink Function(Host Function() host);

sealed class DevicesPhase {
  const DevicesPhase();
}

final class DevicesLoading extends DevicesPhase {
  const DevicesLoading();
}

final class DevicesListed extends DevicesPhase {
  const DevicesListed(this.devices, this.failures);

  final List<HostDevice> devices;
  final List<String> failures;
}

final class DevicesFailed extends DevicesPhase {
  const DevicesFailed(this.reason);

  final String reason;
}

sealed class DeviceBoot {
  const DeviceBoot(this.device);

  final StoppedDevice device;
}

final class BootRunning extends DeviceBoot {
  const BootRunning(super.device);
}

final class BootFailed extends DeviceBoot {
  const BootFailed(super.device, this.reason);

  final String reason;
}

sealed class DeviceWork {
  const DeviceWork();
}

final class WorkRunning extends DeviceWork {
  const WorkRunning();
}

final class WorkFailed extends DeviceWork {
  const WorkFailed(this.reason);

  final String reason;
}

String workKey(HostDevice device) => '${device.kind.name}:${device.id}';

class DevicesController extends ChangeNotifier {
  DevicesController({
    required this.host,
    required this.dock,
    required DeviceLinkOpener open,
    this.bootLimit = defaultBootLimit,
  }) {
    link = open(() => host);
  }

  static const defaultBootLimit = Duration(minutes: 3);

  Host host;
  final DeviceDock dock;
  final Duration bootLimit;
  late final DeviceLink link;

  DevicesPhase _phase = const DevicesLoading();
  bool _disposed = false;
  int _attempt = 0;
  final _boots = <DeviceBoot>[];
  final _work = <String, DeviceWork>{};

  DevicesPhase get phase => _phase;
  List<DeviceBoot> get boots => List.unmodifiable(_boots);
  DeviceWork? workOn(HostDevice device) => _work[workKey(device)];

  List<HostDevice> get shown {
    final phase = _phase;
    if (phase is! DevicesListed) return const [];
    return [
      for (final device in phase.devices)
        if (!_boots.any((boot) => _bootOf(boot, device))) device,
    ];
  }

  bool _bootOf(DeviceBoot boot, HostDevice device) =>
      boot.device.kind == device.kind &&
      boot.device.id ==
          (device.kind == DeviceKind.android ? device.avd : device.id);

  Future<StoppedListing> stopped() async {
    final (:answers, :failures) = await askTools(
      link,
      DeviceCommands.stopped,
      parseStoppedList,
    );
    final running = {
      for (final boot in _boots)
        if (boot is BootRunning) boot.device,
    };
    return StoppedListing(
      tools: {for (final listing in answers) ...listing.tools},
      devices: [
        for (final listing in answers)
          for (final device in listing.devices)
            if (!running.contains(device)) device,
      ],
      failures: failures,
    );
  }

  Future<void> boot(StoppedDevice device, {required bool cold}) async {
    if (_boots.any((boot) => boot is BootRunning && boot.device == device)) {
      return;
    }
    _boots
      ..removeWhere((boot) => boot.device == device)
      ..add(BootRunning(device));
    notifyListeners();
    String? reason;
    try {
      final outcome = parseOutcome(
        await link.read(
          DeviceCommands.boot(device, cold: cold),
          limit: bootLimit,
        ),
      );
      reason = outcome.ok ? null : outcome.error;
    } on TimeoutException {
      reason = ReasonLine.bootTimedOut.words;
    } catch (error) {
      reason = _reason(error);
    }
    if (_disposed) return;
    final index = _boots.indexWhere(
      (boot) => boot is BootRunning && boot.device == device,
    );
    if (index < 0) return;
    if (reason == null) {
      _boots.removeAt(index);
      notifyListeners();
      await _relist();
      return;
    }
    _boots[index] = BootFailed(device, reason);
    notifyListeners();
  }

  Future<void> shutDown(HostDevice device) =>
      _act(device, DeviceCommands.shutDown(device));

  Future<void> delete(HostDevice device) {
    final android = device.kind == DeviceKind.android;
    return _act(
      device,
      DeviceCommands.delete(
        kind: device.kind,
        id: android ? device.avd ?? device.id : device.id,
        serial: android ? device.id : null,
      ),
    );
  }

  Future<void> _act(HostDevice device, String command) async {
    final key = workKey(device);
    if (_work[key] is WorkRunning) return;
    _work[key] = const WorkRunning();
    notifyListeners();
    dock.stopWatching(host.id, device);
    String? reason;
    try {
      final outcome = parseOutcome(await link.read(command));
      reason = outcome.ok ? null : outcome.error;
    } catch (error) {
      reason = _reason(error);
    }
    if (_disposed) return;
    if (reason == null) {
      _work.remove(key);
      await _relist();
      return;
    }
    _work[key] = WorkFailed(reason);
    notifyListeners();
  }

  Future<String?> deleteStopped(StoppedDevice device) =>
      _answer(DeviceCommands.delete(kind: device.kind, id: device.id));

  Future<String?> create(NewDevice device) =>
      _answer(DeviceCommands.create(device));

  Future<DeviceCatalog> catalog(DeviceKind kind) async {
    final out = await link.read(DeviceCommands.catalog(kind));
    return switch (kind) {
      DeviceKind.android => parseAndroidCatalog(out),
      DeviceKind.simulator => parseSimulatorCatalog(out),
    };
  }

  Future<String?> _answer(String command) async {
    try {
      final outcome = parseOutcome(await link.read(command));
      return outcome.ok ? null : outcome.error;
    } catch (error) {
      return _reason(error);
    }
  }

  String reasonFor(Object error) => _reason(error);

  String _reason(Object error) {
    debugPrint('$appSlug.devices ${host.name}: $error');
    return asHostFailure(error)?.reason(host.name, address: host.address) ??
        ReasonLine.streamClosed.words;
  }

  Future<void> _relist() async {
    final attempt = _attempt;
    try {
      final (:devices, :failures) = await link.list();
      if (_disposed || attempt != _attempt) return;
      _phase = DevicesListed(devices, failures);
      _boots.removeWhere(
        (boot) =>
            boot is BootFailed &&
            devices.any((device) => _bootOf(boot, device)),
      );
      notifyListeners();
    } catch (error) {
      if (_disposed || attempt != _attempt) return;
      _fail(error);
    }
  }

  Future<void> refresh() async {
    final attempt = ++_attempt;
    _phase = const DevicesLoading();
    _boots.removeWhere((boot) => boot is BootFailed);
    _work.removeWhere((_, work) => work is WorkFailed);
    notifyListeners();
    try {
      final (:devices, :failures) = await link.list();
      if (_disposed || attempt != _attempt) return;
      _phase = DevicesListed(devices, failures);
      notifyListeners();
    } catch (error) {
      if (_disposed || attempt != _attempt) return;
      _fail(error);
    }
  }

  void _fail(Object error) {
    final failure = asHostFailure(error);
    debugPrint('$appSlug.devices ${host.name}: ${failure?.detail ?? error}');
    _phase = DevicesFailed(
      failure?.reason(host.name, address: host.address) ??
          ReasonLine.streamClosed.words,
    );
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _boots.clear();
    _work.clear();
    unawaited(link.close());
    super.dispose();
  }
}
