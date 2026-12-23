import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import 'package:upgrade/data/pinned_host_key.dart';
import 'package:upgrade/application/hosts/host_dial.dart';
import 'package:upgrade/application/hosts/host_providers.dart';
import 'package:upgrade/application/navigation.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/platform/devices/device_link.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/features/browser/browser_controller.dart';
import 'package:upgrade/features/hosts/host_key_sheet.dart';
import 'package:upgrade/features/screen/screen_controller.dart';
import 'package:upgrade/features/devices/device_screen_controller.dart';
import 'package:upgrade/features/devices/devices_controller.dart';

const floatDecodeWidth = 360;

sealed class DockSession {
  DockSession(this.host);

  Host host;
}

final class DeviceSession extends DockSession {
  DeviceSession(super.host, {required this.controller});

  final DeviceScreenController controller;

  HostDevice get device => controller.device;
}

final class DesktopSession extends DockSession {
  DesktopSession(super.host, {required this.controller});

  final HostScreenController controller;
}

enum DockSurface { device, desktop, browser }

typedef DeviceGroupFactory = DevicesController Function(
  Host host,
  DeviceDock dock,
);

typedef DesktopFactory = HostScreenController Function(Host host);

typedef BrowserFactory = BrowserController Function();

class DeviceDock extends ChangeNotifier {
  DeviceDock({
    required this._group,
    required this._desktopOf,
    required this._browserOf,
  });

  final DeviceGroupFactory _group;
  final DesktopFactory _desktopOf;
  final BrowserFactory _browserOf;
  final _groups = <DevicesController>[];
  DeviceSession? _session;
  DesktopSession? _desktop;
  BrowserController? _browser;
  bool _floating = false;
  bool _collapsed = false;
  bool _desktopCollapsed = false;
  bool _desktopPaused = false;
  bool _browserCollapsed = false;
  bool _browserBeside = false;
  bool _browserBesideRight = true;
  DockSurface? _expanded;
  int _decodeWidth = floatDecodeWidth;
  bool _away = false;
  DockSurface? _pip;
  bool _disposed = false;
  int _asks = 0;

  DeviceSession? get session => _session;
  DesktopSession? get desktop => _desktop;
  List<DevicesController> get groups => List.unmodifiable(_groups);
  bool get floating => _floating;
  bool get collapsed => _collapsed;
  bool get desktopCollapsed => _desktopCollapsed;
  bool get desktopPaused => _desktopPaused;
  BrowserController? get browser => _browser;
  bool get browserCollapsed => _browserCollapsed;
  bool get browserBeside => _browserBeside && _browser != null;
  bool get browserBesideRight => _browserBesideRight;
  DockSurface? get expanded => _expanded;
  DockSurface? get pip => _pip;
  bool get holdingScreens => _session != null || _desktop != null;
  bool get holding => holdingScreens || _browser != null;
  int get asks => _asks;

  void ask() {
    _asks++;
    notifyListeners();
  }

  void show(Host host) {
    final group = _attach(host);
    _floating = true;
    _expanded = null;
    _collapse(true);
    notifyListeners();
    unawaited(group.refresh());
  }

  void attach(Iterable<Host> hosts) {
    final fresh = [
      for (final host in hosts)
        if (_groupOf(host.id) == null) _attach(host),
    ];
    if (fresh.isEmpty) return;
    notifyListeners();
    for (final group in fresh) {
      unawaited(group.refresh());
    }
  }

  /// Follows the saved hosts: whatever the dock holds for a host takes its
  /// latest record, and everything held for a deleted host ends.
  void syncHosts(Iterable<Host> hosts) {
    final byId = {for (final host in hosts) host.id: host};
    var changed = false;
    for (final session in _sessions) {
      final host = byId[session.host.id];
      if (host == null) {
        _endSession(session);
      } else if (!identical(host, session.host)) {
        session.host = host;
        if (session is DesktopSession) session.controller.host = host;
      } else {
        continue;
      }
      changed = true;
    }
    for (final group in [..._groups]) {
      final host = byId[group.host.id];
      if (host == null) {
        _groups.remove(group);
        group.dispose();
      } else if (!identical(host, group.host)) {
        group.host = host;
      } else {
        continue;
      }
      changed = true;
    }
    final browser = _browser;
    final network = browser?.network;
    if (network != null) browser!.follow(byId[network.id]);
    if (changed) notifyListeners();
  }

  DockSession? sessionOn(DockSurface surface) => switch (surface) {
    DockSurface.device => _session,
    DockSurface.desktop => _desktop,
    DockSurface.browser => null,
  };

  List<DockSession> get _sessions => [
    for (final surface in DockSurface.values) ?sessionOn(surface),
  ];

  void _endSession(DockSession session) => switch (session) {
    DeviceSession() => _end(),
    DesktopSession() => _endDesktop(),
  };

  DevicesController _attach(Host host) {
    final held = _groupOf(host.id);
    if (held != null) return held;
    final group = _group(host, this);
    _groups.add(group);
    group.addListener(notifyListeners);
    return group;
  }

  DevicesController? _groupOf(String hostId) {
    for (final group in _groups) {
      if (group.host.id == hostId) return group;
    }
    return null;
  }

  void summon() {
    _floating = true;
    _expanded = null;
    _sync();
    notifyListeners();
  }

  void tuck() {
    _floating = false;
    _collapsed = _session != null;
    _desktopCollapsed = _desktop != null;
    _browserCollapsed = _browser != null;
    _sync();
    notifyListeners();
  }

  BrowserController openBrowser() => _showBrowser(focus: false);

  BrowserController focusBrowser() => _showBrowser(focus: true);

  BrowserController _showBrowser({required bool focus}) {
    final browser = _browser ??= _browserOf()..addListener(notifyListeners);
    _floating = !focus;
    _expanded = focus ? DockSurface.browser : null;
    _browserCollapsed = false;
    _browserBeside = false;
    _sync();
    notifyListeners();
    return browser;
  }

  void collapseBrowser(bool collapsed) {
    if (_browserCollapsed == collapsed) return;
    _browserCollapsed = collapsed;
    notifyListeners();
  }

  void besideBrowser(bool beside, {bool? right}) {
    if (_browser == null || _browserBeside == beside) return;
    _browserBeside = beside;
    if (right != null) _browserBesideRight = right;
    _browserCollapsed = false;
    notifyListeners();
  }

  void endBrowser() {
    final browser = _browser;
    if (browser == null) return;
    _browser = null;
    _browserCollapsed = false;
    _browserBeside = false;
    if (_expanded == DockSurface.browser) _expanded = null;
    browser.dispose();
    if (!_disposed) notifyListeners();
  }

  void endScreens() {
    _sessions.forEach(_endSession);
    for (final group in _groups) {
      group.dispose();
    }
    _groups.clear();
    _collapsed = false;
    if (_expanded != DockSurface.browser) _expanded = null;
    if (!_disposed) notifyListeners();
  }

  void select(DevicesController group, HostDevice device) {
    final current = _session;
    if (current != null &&
        current.host.id == group.host.id &&
        current.device.id == device.id) {
      collapse(false);
      return;
    }
    _end();
    _collapsed = false;
    _session = DeviceSession(group.host, controller: _start(group, device));
    notifyListeners();
  }

  void stopWatching(String hostId, HostDevice device) {
    final session = _session;
    if (session == null ||
        session.host.id != hostId ||
        session.device != device) {
      return;
    }
    endDevice();
  }

  void endDevice() {
    if (_session == null) return;
    _end();
    notifyListeners();
  }

  void watchDesktop(Host host) {
    final current = _desktop;
    _floating = true;
    _expanded = null;
    _desktopCollapsed = false;
    if (current == null || current.host.id != host.id) {
      _endDesktop();
      final controller = _desktopOf(host);
      _desktop = DesktopSession(host, controller: controller);
      unawaited(controller.connect());
    }
    _sync();
    notifyListeners();
  }

  void collapseDesktop(bool collapsed) {
    if (_desktopCollapsed == collapsed) return;
    _desktopCollapsed = collapsed;
    _sync();
    notifyListeners();
  }

  void pauseDesktop(bool paused) {
    if (_desktopPaused == paused) return;
    _desktopPaused = paused;
    _sync();
    notifyListeners();
  }

  void expandDesktop() {
    if (_desktop == null) return;
    _floating = false;
    _expanded = DockSurface.desktop;
    _desktopCollapsed = false;
    _desktopPaused = false;
    _sync();
    notifyListeners();
  }

  void endDesktop() {
    if (_desktop == null) return;
    _endDesktop();
    notifyListeners();
  }

  void float() {
    if (_groups.isEmpty && !holding) return;
    if (_expanded == DockSurface.browser) _browserCollapsed = false;
    _floating = true;
    _expanded = null;
    _session?.controller.decodeWidth = _decodeWidth;
    _collapsed = false;
    _sync();
    notifyListeners();
  }

  void collapse(bool collapsed) {
    if (_collapse(collapsed)) notifyListeners();
  }

  bool _collapse(bool collapsed) {
    if (_collapsed == collapsed) return false;
    _collapsed = collapsed;
    _sync();
    return true;
  }

  void decodeAt(int width) {
    _decodeWidth = width;
    if (_floating) _session?.controller.decodeWidth = width;
  }

  void expand() {
    if (_session == null) return;
    _floating = false;
    _expanded = DockSurface.device;
    _collapsed = false;
    _sync();
    _session?.controller.decodeWidth = null;
    notifyListeners();
  }

  void close() {
    endScreens();
    endBrowser();
    _floating = false;
    _expanded = null;
    if (!_disposed) notifyListeners();
  }

  void setAway(bool away) {
    if (_away == away) return;
    _away = away;
    _sync();
  }

  void pipFor(DockSurface? surface) {
    if (_pip == surface) return;
    _pip = surface;
    if (surface == DockSurface.desktop) _desktopPaused = false;
    _sync();
    notifyListeners();
  }

  bool get _deviceAway =>
      _pip != DockSurface.device &&
      (_away || _collapsed || (!_floating && _expanded != DockSurface.device));

  bool get _desktopAway =>
      _pip != DockSurface.desktop &&
      (_away ||
          _desktopCollapsed ||
          _desktopPaused ||
          (!_floating && _expanded != DockSurface.desktop));

  void _sync() {
    unawaited(_session?.controller.setAway(_deviceAway));
    _desktop?.controller.setAway(_desktopAway);
  }

  DeviceScreenController _start(DevicesController group, HostDevice device) {
    final controller = DeviceScreenController(
      host: () => group.host,
      link: group.link,
      device: device,
    );
    if (_floating) controller.decodeWidth = _decodeWidth;
    unawaited(controller.setAway(_deviceAway));
    return controller;
  }

  void _end() {
    final session = _session;
    if (session == null) return;
    _session = null;
    _collapse(false);
    session.controller.dispose();
  }

  void _endDesktop() {
    final desktop = _desktop;
    _desktop = null;
    _desktopCollapsed = false;
    _desktopPaused = false;
    desktop?.controller.dispose();
  }

  @override
  void dispose() {
    _disposed = true;
    close();
    super.dispose();
  }
}

typedef _HostKeyAsk = Future<bool> Function(
  Host host,
  HostKeyOffer offer,
  PinnedHostKey? pinned,
);

final _hostKeyAskProvider = Provider<_HostKeyAsk>((ref) {
  final asking = <(String, String), Future<bool>>{};
  return (host, offer, pinned) {
    final context = rootNavigatorKey.currentContext;
    if (context == null) return Future.value(false);
    final key = (host.id, offer.fingerprint);
    return asking[key] ??=
        askHostKey(
          context,
          host: host,
          offer: offer,
          pinned: pinned,
        ).whenComplete(() {
          asking.remove(key);
        });
  };
});

final deviceLinkOpenerProvider = Provider<DeviceLinkOpener>((ref) {
  final dial = ref.watch(hostDialProvider);
  final ask = ref.watch(_hostKeyAskProvider);
  return (host) => DeviceSsh(
    (use) => dial(
      host(),
      use,
      prompt: (offer, pinned) => ask(host(), offer, pinned),
    ),
  );
});

final screenPipProvider = StateProvider<DockSurface?>((ref) => null);

final deviceDockProvider = Provider<DeviceDock>((ref) {
  final dial = ref.read(hostDialProvider);
  final ask = ref.read(_hostKeyAskProvider);
  final open = ref.read(deviceLinkOpenerProvider);
  final openVnc = ref.read(vncOpenerProvider);
  final dock = DeviceDock(
    group: (host, dock) =>
        DevicesController(host: host, dock: dock, open: open),
    desktopOf: (host) {
      late final HostScreenController controller;
      return controller = HostScreenController(
        host: host,
        prompt: (offer, pinned) => ask(controller.host, offer, pinned),
        open: openVnc,
      );
    },
    browserOf: () => BrowserController(dial: dial, prompt: ask),
  );
  ref
    ..listen<AsyncValue<List<Host>>>(hostsProvider, (_, hosts) {
      if (hosts.value case final value?) dock.syncHosts(value);
    })
    ..onDispose(dock.dispose);
  return dock;
});
