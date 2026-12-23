import 'dart:convert';

import 'package:upgrade/platform/ssh/host_failure.dart';

enum DeviceKind { android, simulator }

class HostDevice {
  const HostDevice({
    required this.kind,
    required this.id,
    required this.name,
    this.avd,
    this.runtime,
  });

  final DeviceKind kind;

  final String id;
  final String name;
  final String? avd;
  final String? runtime;

  bool get pressable => kind == DeviceKind.android;

  bool get managed => kind == DeviceKind.simulator || avd != null;

  @override
  bool operator ==(Object other) =>
      other is HostDevice && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);
}

const listEnd = '@end';

List<String> _wholeListing(String output) {
  final lines = const LineSplitter().convert(output.trimRight());
  if (lines.isEmpty || lines.removeLast() != listEnd) {
    throw const HostFailure.streamClosed('listing cut off');
  }
  return lines;
}

typedef DeviceListing = ({List<HostDevice> devices, List<String> failures});

String toolLine(String tool, String message) =>
    message.startsWith('$tool:') ? message : '$tool: $message';

List<String> parseToolFailures(String output) => [
  for (final match in RegExp(
    r'^X (\S+) (.+)$',
    multiLine: true,
  ).allMatches(output))
    toolLine(match.group(1)!, match.group(2)!.trim()),
];

List<HostDevice> parseDeviceList(String output) {
  final devices = <HostDevice>[];
  final lines = _wholeListing(output);
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (line == '@simctl') {
      for (final sim in _simulators(lines.skip(i + 1).join('\n'))) {
        if (sim.state != 'Booted') continue;
        devices.add(
          HostDevice(
            kind: DeviceKind.simulator,
            id: sim.udid,
            name: sim.label,
            runtime: sim.runtime,
          ),
        );
      }
      break;
    }
    final match = RegExp(r'^([AE]) (\S+) ?(.*)$').firstMatch(line);
    if (match == null) continue;
    final id = match.group(2)!;
    final name = match.group(3)!.trim();
    final emulator = match.group(1) == 'E' && name.isNotEmpty;
    devices.add(
      HostDevice(
        kind: DeviceKind.android,
        id: id,
        name: name.isEmpty ? id : name,
        avd: emulator ? name : null,
      ),
    );
  }
  return devices;
}

class StoppedDevice {
  const StoppedDevice({
    required this.kind,
    required this.id,
    required this.name,
    this.runtime,
  });

  final DeviceKind kind;

  final String id;
  final String name;
  final String? runtime;

  @override
  bool operator ==(Object other) =>
      other is StoppedDevice && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);
}

class StoppedListing {
  const StoppedListing({
    required this.tools,
    required this.devices,
    this.failures = const [],
  });

  final Set<DeviceKind> tools;
  final List<StoppedDevice> devices;
  final List<String> failures;
}

StoppedListing parseStoppedList(String output) {
  final tools = <DeviceKind>{};
  final devices = <StoppedDevice>[];
  final lines = _wholeListing(output);
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (line == 'T A') tools.add(DeviceKind.android);
    if (line == 'T I') tools.add(DeviceKind.simulator);
    if (line.startsWith('E ')) {
      final name = line.substring(2).trim();
      if (name.isNotEmpty) {
        devices.add(
          StoppedDevice(kind: DeviceKind.android, id: name, name: name),
        );
      }
    }
    if (line == '@simctl') {
      for (final sim in _simulators(lines.skip(i + 1).join('\n'))) {
        if (sim.state != 'Shutdown') continue;
        devices.add(
          StoppedDevice(
            kind: DeviceKind.simulator,
            id: sim.udid,
            name: sim.label,
            runtime: sim.runtime,
          ),
        );
      }
      break;
    }
  }
  return StoppedListing(tools: tools, devices: devices);
}

String runtimeLabel(String runtime) {
  final tail = runtime.substring(runtime.lastIndexOf('.') + 1);
  final dash = tail.indexOf('-');
  if (dash < 0) return tail;
  final version = tail.substring(dash + 1).replaceAll('-', '.');
  return '${tail.substring(0, dash)} $version';
}

typedef _Simulator = ({
  String udid,
  String name,
  String state,
  String runtime,
  String label,
});

List<_Simulator> _simulators(String json) {
  if (json.trim().isEmpty) return const [];
  final found = <_Simulator>[];
  if (jsonDecode(json) case {'devices': final Map<String, Object?> runtimes}) {
    for (final MapEntry(key: runtime, value: devices) in runtimes.entries) {
      if (devices is! List<Object?>) continue;
      for (final device in devices) {
        if (device
            case {
              'udid': final String udid,
              'name': final String name,
              'state': final String state,
            }
            when device['isAvailable'] != false) {
          found.add((
            udid: udid,
            name: name,
            state: state,
            runtime: runtime,
            label: name,
          ));
        }
      }
    }
  }
  final counts = <String, int>{};
  for (final sim in found) {
    counts[sim.name] = (counts[sim.name] ?? 0) + 1;
  }
  return [
    for (final sim in found)
      counts[sim.name]! > 1
          ? (
              udid: sim.udid,
              name: sim.name,
              state: sim.state,
              runtime: sim.runtime,
              label: '${sim.name} · ${runtimeLabel(sim.runtime)}',
            )
          : sim,
  ];
}

class CatalogEntry {
  const CatalogEntry({required this.id, required this.name, this.supports});

  final String id;
  final String name;
  final Set<String>? supports;
}

class DeviceCatalog {
  const DeviceCatalog({
    required this.available,
    required this.profiles,
    required this.images,
  });

  final bool available;
  final List<CatalogEntry> profiles;
  final List<CatalogEntry> images;

  List<CatalogEntry> get offered {
    final named = {for (final image in images) ...?image.supports};
    if (images.every((image) => image.supports == null)) return profiles;
    return [
      for (final profile in profiles)
        if (named.contains(profile.id)) profile,
    ];
  }

  List<CatalogEntry> imagesFor(String? profile) => [
    for (final image in images)
      if (profile == null ||
          image.supports == null ||
          image.supports!.contains(profile))
        image,
  ];
}

DeviceCatalog parseAndroidCatalog(String output) {
  final profiles = <CatalogEntry>[];
  final images = <CatalogEntry>[];
  var available = true;
  for (final raw in const LineSplitter().convert(output)) {
    final line = raw.trim();
    if (line == 'X') available = false;
    final match = RegExp(r'^([PS]) (\S+)$').firstMatch(line);
    if (match == null) continue;
    final id = match.group(2)!;
    final entries = match.group(1) == 'P' ? profiles : images;
    if (entries.any((entry) => entry.id == id)) continue;
    entries.add(CatalogEntry(id: id, name: id));
  }
  return DeviceCatalog(
    available: available,
    profiles: profiles,
    images: images,
  );
}

DeviceCatalog parseSimulatorCatalog(String output) {
  if (output.trim() == 'X') {
    return const DeviceCatalog(available: false, profiles: [], images: []);
  }
  final types = output.indexOf('@devicetypes');
  final runtimes = output.indexOf('@runtimes');
  if (types < 0 || runtimes < types) {
    throw const FormatException('no simulator catalog');
  }
  final typeJson = jsonDecode(
    output.substring(types + '@devicetypes'.length, runtimes),
  );
  final runtimeJson = jsonDecode(
    output.substring(runtimes + '@runtimes'.length),
  );
  final profiles = <CatalogEntry>[
    if (typeJson case {'devicetypes': final List<Object?> list})
      for (final type in list)
        if (type case {
          'identifier': final String id,
          'name': final String name,
        })
          CatalogEntry(id: id, name: name),
  ];
  final images = <CatalogEntry>[
    if (runtimeJson case {'runtimes': final List<Object?> list})
      for (final runtime in list)
        if (runtime
            case {'identifier': final String id, 'name': final String name}
            when runtime['isAvailable'] != false)
          CatalogEntry(
            id: id,
            name: name,
            supports: switch (runtime['supportedDeviceTypes']) {
              final List<Object?> types => {
                for (final type in types)
                  if (type case {'identifier': final String id}) id,
              },
              _ => null,
            },
          ),
  ];
  return DeviceCatalog(available: true, profiles: profiles, images: images);
}

class NewDevice {
  const NewDevice({
    required this.kind,
    required this.name,
    required this.profile,
    required this.image,
  });

  final DeviceKind kind;
  final String name;
  final String profile;
  final String image;
}

final avdNamePattern = RegExp(r'^[A-Za-z0-9._-]+$');

typedef DeviceOutcome = ({bool ok, String? serial, String? error});

DeviceOutcome parseOutcome(String output) {
  final lines = const LineSplitter().convert(output);
  for (final raw in lines.reversed) {
    final line = raw.trim();
    if (line == 'OK') return (ok: true, serial: null, error: null);
    if (line.startsWith('B ')) {
      return (ok: true, serial: line.substring(2).trim(), error: null);
    }
    if (line == 'E' || line.startsWith('E ')) {
      final message = line.substring(1).trim();
      return (
        ok: false,
        serial: null,
        error: message.isEmpty ? 'failed' : message,
      );
    }
  }
  return (ok: false, serial: null, error: 'no answer');
}
