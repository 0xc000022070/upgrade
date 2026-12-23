import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'package:upgrade/platform/devices/device_answers.dart';
import 'package:upgrade/platform/devices/device_commands.dart';
import 'package:upgrade/platform/devices/device_frames.dart';
import 'package:upgrade/platform/ssh/exec_tracker.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';
import 'package:upgrade/platform/ssh/host_links.dart';
import 'package:upgrade/platform/ssh/ssh_settle.dart';

export 'package:upgrade/platform/devices/device_answers.dart';
export 'package:upgrade/platform/devices/device_commands.dart';
export 'package:upgrade/platform/devices/device_frames.dart';

Future<({List<T> answers, List<String> failures})> askTools<T>(
  DeviceLink link,
  String Function(DeviceKind kind) command,
  T Function(String output) parse,
) async {
  final answers = <DeviceKind, T>{};
  final failures = <DeviceKind, List<String>>{};
  final errors = <Object>[];
  await Future.wait([
    for (final kind in DeviceKind.values)
      () async {
        try {
          final output = await link.read(
            command(kind),
            limit: DeviceCommands.listLimit,
          );
          answers[kind] = parse(output);
          failures[kind] = parseToolFailures(output);
        } catch (error) {
          errors.add(error);
          failures[kind] = [
            toolLine(
              kind == DeviceKind.android ? 'android' : 'simulators',
              switch (error) {
                HostFailure(:final detail?) => detail,
                FormatException() => 'unreadable answer',
                _ => failureWords(error),
              },
            ),
          ];
        }
      }(),
  ]);
  if (answers.isEmpty) throw errors.first;
  return (
    answers: [for (final kind in DeviceKind.values) ?answers[kind]],
    failures: [for (final kind in DeviceKind.values) ...failures[kind]!],
  );
}

abstract interface class DeviceLink {
  Future<DeviceListing> list();

  Stream<DeviceFrame> frames(HostDevice device);

  Future<void> run(String command);

  Future<String> read(String command, {Duration? limit});

  Future<void> close();
}

class DeviceSsh implements DeviceLink {
  DeviceSsh(this._lease);

  final Future<HostLease> Function(HostUse use) _lease;
  final _execs = ExecTracker('device link closed');

  @override
  Future<DeviceListing> list() async {
    final (:answers, :failures) = await askTools(
      this,
      DeviceCommands.list,
      parseDeviceList,
    );
    return (
      devices: [for (final found in answers) ...found],
      failures: failures,
    );
  }

  Future<SSHSession> _exec(String command, HostUse use) async {
    _execs.ensureOpen();
    final held = await _lease(use);
    try {
      return await _execs.open(
        () => held.execute(command),
        onEnd: held.release,
      );
    } catch (_) {
      held.release();
      rethrow;
    }
  }

  void _end(SSHSession session) => _execs.end(session);

  Future<Uint8List> _run(String command) async {
    final session = await _exec(command, HostUse.devices);
    try {
      return await _drain(session);
    } finally {
      _end(session);
    }
  }

  static Future<Uint8List> _drain(SSHSession session) async =>
      (await drainExec(session)).stdout;

  @override
  Future<String> read(String command, {Duration? limit}) async {
    final session = await guardHost(() => _exec(command, HostUse.devices));
    final pending = guardHost(() => _drain(session));
    try {
      final out = limit == null ? await pending : await pending.timeout(limit);
      return utf8.decode(out, allowMalformed: true);
    } on TimeoutException {
      pending.ignore();
      rethrow;
    } finally {
      _end(session);
    }
  }

  @override
  Stream<DeviceFrame> frames(HostDevice device) {
    SSHSession? session;
    StreamSubscription<DeviceFrame>? inner;
    var cancelled = false;
    late final StreamController<DeviceFrame> out;
    out = StreamController<DeviceFrame>(
      onListen: () async {
        try {
          final opened = await guardHost(
            () => _exec(DeviceCommands.frames(device), HostUse.deviceDock),
          );
          if (cancelled) {
            _end(opened);
            return;
          }
          session = opened;
          inner = opened.stdout
              .cast<List<int>>()
              .transform(const DeviceFrameDecoder())
              .listen(
                out.add,
                onError: (Object error, StackTrace stack) {
                  _end(opened);
                  out.addError(error, stack);
                },
                onDone: () {
                  _end(opened);
                  out.close();
                },
              );
        } catch (error, stack) {
          out.addError(error, stack);
          await out.close();
        }
      },
      onCancel: () async {
        cancelled = true;
        await inner?.cancel();
        if (session case final session?) _end(session);
      },
    );
    return out.stream;
  }

  @override
  Future<void> run(String command) async {
    await guardHost(() => _run(command));
  }

  @override
  Future<void> close() async => _execs.endAll();
}
