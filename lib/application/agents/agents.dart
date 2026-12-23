import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import 'package:upgrade/data/enums.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/platform/herdr/engine_agents.dart';
import 'package:upgrade/platform/herdr/herdr_client.dart';
import 'package:upgrade/platform/herdr/herdr_pool.dart';
import 'package:upgrade/platform/ssh/host_links.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/platform/herdr/agent_state.dart';
import 'package:upgrade/application/app_lifecycle.dart';
import 'package:upgrade/application/on_stage.dart';
import 'package:upgrade/application/hosts/host_providers.dart';
import 'package:upgrade/platform/reason_lines.dart';
import 'package:upgrade/platform/herdr/watcher_backoff.dart';
import 'package:upgrade/platform/ssh/keys.dart';
import 'package:upgrade/brand.dart';

class HostOutcome {
  const HostOutcome({
    required this.host,
    this.failure,
    this.agents = const [],
    this.lastGoodAt,
    this.protocol,
    this.source = AgentSource.herdr,
    this.detail,
  });

  final Host host;

  /// Null when the host answered with its agents.
  final HostFailureKind? failure;
  final AgentSource source;

  String get key => channelKey(host.id, source);

  final List<AgentSnapshot> agents;
  final DateTime? lastGoodAt;
  final int? protocol;

  final String? detail;

  String? get note {
    final parts = [?_line?.hint, ?detail];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  bool get ok => failure == null;

  bool get retryable => failure?.retryable ?? true;

  bool get unanswered =>
      failure == HostFailureKind.busy || (failure?.unanswered ?? false);

  ReasonLine? get _line => failure?.line;

  String get reason {
    return _line?.reason(
          host.name,
          address: host.address,
          protocol: protocol,
        ) ??
        '';
  }

  String get namedReason {
    final line = _line;
    if (line == null) return '';
    if (line.names) return line.on(host.name, address: host.address);
    return '${host.name.toLowerCase()} · $reason';
  }

  String get _word => source == AgentSource.herdr ? 'HERDR' : 'AGENTS';

  String get diagnostic => switch (failure) {
    null => 'agent integration available',
    HostFailureKind.unresolved => '$_word host name did not resolve',
    HostFailureKind.offline => 'the phone has no network',
    HostFailureKind.noRoute => '$_word check found no route to host',
    HostFailureKind.timedOut => '$_word check timed out',
    HostFailureKind.refused => 'host refused the SSH port',
    HostFailureKind.handshakeFailed => 'SSH handshake failed',
    HostFailureKind.keyRejected => 'check SSH key in MACHINES',
    HostFailureKind.protocolMismatch => '$_word protocol is not supported',
    HostFailureKind.noEngine => 'install upgraded on the host',
    HostFailureKind.noHerdr => 'install herdr on the host',
    HostFailureKind.hostKeyUnverified => 'verify host key in MACHINES',
    HostFailureKind.hostKeyChanged => 'host key changed; verify in MACHINES',
    HostFailureKind.busy => ReasonLine.hostBusy.on(host.name),
    _ => '$_word check could not reach host',
  };
}

typedef AgentChannel = ({Host host, AgentSource source});

String channelKey(String hostId, AgentSource source) =>
    source == AgentSource.herdr ? hostId : '$hostId/${source.name}';

List<HostOutcome> linkAgents(List<HostOutcome> outcomes) {
  final claimed = <String, Set<String>>{};
  final panes = <String, Map<String, PaneRef>>{};
  for (final outcome in outcomes) {
    if (outcome.source != AgentSource.herdr) continue;
    final byPane = panes.putIfAbsent(outcome.host.id, () => {});
    for (final agent in outcome.agents) {
      byPane[agent.paneId] = agent.pane;
    }
  }
  for (final outcome in outcomes) {
    if (outcome.source != AgentSource.engine) continue;
    for (final agent in outcome.agents) {
      final pane = agent.herdrPane;
      if (pane != null && panes[outcome.host.id]?[pane] != null) {
        claimed.putIfAbsent(outcome.host.id, () => {}).add(pane);
      }
    }
  }
  if (claimed.isEmpty) return outcomes;
  return [
    for (final outcome in outcomes)
      HostOutcome(
        host: outcome.host,
        failure: outcome.failure,
        source: outcome.source,
        lastGoodAt: outcome.lastGoodAt,
        protocol: outcome.protocol,
        detail: outcome.detail,
        agents: switch (outcome.source) {
          AgentSource.herdr => [
            for (final agent in outcome.agents)
              if (!(claimed[outcome.host.id]?.contains(agent.paneId) ?? false))
                agent,
          ],
          AgentSource.engine => [
            for (final agent in outcome.agents)
              agent.linkedTo(panes[outcome.host.id]?[agent.herdrPane]),
          ],
        },
      ),
  ];
}

class AgentPanelState {
  const AgentPanelState(this.outcomes);

  AgentPanelState.linked(List<HostOutcome> outcomes)
    : outcomes = linkAgents(outcomes);

  const AgentPanelState.noHost() : outcomes = const [];

  final List<HostOutcome> outcomes;

  static const blockedLine = 'TURN AGENTS ON IN A HOST';

  String get tally => agentTally(outcomes);

  bool get noHost => outcomes.isEmpty;

  List<AgentSnapshot> get agents => [
    for (final outcome in outcomes) ...outcome.agents,
  ];

  /// One per host and line: herdr and the engine are two channels to one machine, and a
  /// machine that is down fails both in the same words.
  List<HostOutcome> get failures {
    final byLine = <(String, String), HostOutcome>{};
    for (final outcome in outcomes) {
      if (outcome.ok) continue;
      final key = (outcome.host.id, outcome.namedReason);
      final kept = byLine[key];
      final at = outcome.lastGoodAt;
      if (kept == null ||
          (at != null && (kept.lastGoodAt?.isBefore(at) ?? true))) {
        byLine[key] = outcome;
      }
    }
    return byLine.values.toList();
  }

  bool get answered => outcomes.any((outcome) => outcome.ok);

  DateTime? get lastGoodAt {
    DateTime? newest;
    for (final outcome in outcomes) {
      final at = outcome.lastGoodAt;
      if (at != null && (newest == null || at.isAfter(newest))) newest = at;
    }
    return newest;
  }
}

String agentSnapshotAge(DateTime now, DateTime timestamp) {
  final age = now.difference(timestamp);
  if (age.inSeconds < 60) return '${age.inSeconds.clamp(0, 59)}s ago';
  if (age.inMinutes < 60) return '${age.inMinutes}m ago';
  return '${age.inHours}h ago';
}

Stream<List<AgentChannel>> watchAgentChannels(HostRepository repository) {
  late final StreamController<List<AgentChannel>> controller;
  final subscriptions = <StreamSubscription<List<Host>>>[];
  List<Host>? herdr;
  List<Host>? engine;
  void emit() {
    if (herdr == null || engine == null) return;
    controller.add([
      for (final host in herdr!) (host: host, source: AgentSource.herdr),
      for (final host in engine!) (host: host, source: AgentSource.engine),
    ]);
  }

  controller = StreamController(
    onListen: () {
      subscriptions
        ..add(
          repository.watchWithIntegration(IntegrationKind.herdr).listen((
            hosts,
          ) {
            herdr = hosts;
            emit();
          }, onError: controller.addError),
        )
        ..add(
          repository.watchWithIntegration(IntegrationKind.agents).listen((
            hosts,
          ) {
            engine = hosts;
            emit();
          }, onError: controller.addError),
        );
    },
    onCancel: () {
      for (final subscription in subscriptions) {
        unawaited(subscription.cancel());
      }
    },
  );
  return controller.stream;
}

final agentChannelsProvider = StreamProvider<List<AgentChannel>>(
  (ref) => watchAgentChannels(ref.watch(hostRepositoryProvider)),
);

typedef HerdrFetch = Future<List<AgentSnapshot>> Function({
  required String address,
  required int port,
  required String user,
  required String privateKey,
  required HostKeyVerifier verifier,
});

final herdrFetchProvider = Provider<HerdrFetch>((ref) {
  final pool = HerdrSessionPool(ref.read(hostLinksProvider));
  ref.onDispose(pool.close);
  return pool.fetch;
});

final engineFetchProvider = Provider<HerdrFetch>((ref) {
  final links = ref.read(hostLinksProvider);
  return ({
    required address,
    required port,
    required user,
    required privateKey,
    required verifier,
  }) async {
    final session = HerdrSession.borrowed(
      await links.lease(
        address: address,
        port: port,
        user: user,
        privateKey: privateKey,
        verifier: verifier,
        use: HostUse.engineFetch,
      ),
    );
    try {
      return (await EngineAgents(session, owner: user).watch()).agents;
    } finally {
      session.close();
    }
  };
});

typedef EngineOpen = Future<EngineAgents> Function(Host host);

final engineOpenProvider = Provider<EngineOpen>((ref) {
  final links = ref.read(hostLinksProvider);
  final keys = ref.read(ed25519KeysProvider);
  return (host) async {
    final privateKey = await keys.privateKey(host.keyId);
    if (privateKey == null) {
      throw HostFailure.keyRejected('no private key stored for ${host.keyId}');
    }
    final session = HerdrSession.borrowed(
      await links.lease(
        address: host.address,
        port: host.port,
        user: host.user,
        privateKey: privateKey,
        verifier: HostKeyVerifier.pinnedOnly(host.hostKey),
        use: HostUse.engineOpen,
      ),
    );
    return EngineAgents(session, owner: host.user);
  };
});

class _AgentSnapshotCache {
  final Map<String, _CachedSnapshot> _hosts = {};

  _CachedSnapshot forChannel(String key) =>
      _hosts.putIfAbsent(key, _CachedSnapshot.new);
}

class _CachedSnapshot {
  List<AgentSnapshot> agents = const [];
  DateTime? receivedAt;
  int _asked = 0;
  int _held = 0;
}

final _agentSnapshotCacheProvider = Provider((ref) => _AgentSnapshotCache());

typedef AgentRetry = Future<HostOutcome> Function(
  Host host, {
  AgentSource source,
});

typedef _Fetches = ({HerdrFetch herdr, HerdrFetch engine});

_Fetches _fetches(Ref ref) => (
  herdr: ref.read(herdrFetchProvider),
  engine: ref.read(engineFetchProvider),
);

AgentRetry foregroundAgentRetry(Ref ref) {
  final fetches = _fetches(ref);
  final keys = ref.read(ed25519KeysProvider);
  final cache = ref.read(_agentSnapshotCacheProvider);
  return (host, {source = AgentSource.herdr}) =>
      _poll(fetches, keys, cache, (host: host, source: source));
}

final agentRetryProvider = Provider<AgentRetry>(foregroundAgentRetry);

/// The default says nothing rather than emitting null: a first value would move
/// [agentsFeedProvider] off its first build and dial every host twice.
final watcherFeedProvider = StreamProvider<AgentPanelState?>(
  (ref) => const Stream.empty(),
);

final agentsHoldsProvider = FeedHoldsProvider(FeedHolds.new);

/// The feed keeps its last value after the stream behind it is swapped for an empty
/// one, so a value there says nothing about whether anything is still being counted.
final agentsFeedLiveProvider = Provider<bool>((ref) {
  if (ref.watch(watcherFeedProvider).value != null) return true;
  return ref.watch(agentsHoldsProvider) > 0 && ref.watch(appVisibleProvider);
});

final liveAgentsProvider = Provider<AgentPanelState?>(
  (ref) => ref.watch(agentsFeedLiveProvider)
      ? ref.watch(agentsFeedProvider).value
      : null,
);

/// Bumped on resume and network arrival to redial refused hosts. Visibility cannot stand in:
/// it flips back before any frame rebuilds the feed.
final agentsWakeProvider = StateProvider<int>((ref) => 0);

final agentsFeedProvider = StreamProvider<AgentPanelState>((ref) {
  final watched = ref.watch(watcherFeedProvider).value;
  if (watched != null) return Stream.value(watched);
  if (!ref.watch(agentsFeedLiveProvider)) return const Stream.empty();
  ref.watch(agentsWakeProvider);
  final channels = ref.watch(agentChannelsProvider);
  // Read before the generator body, which does not run until something listens: by
  // then watcherFeedProvider has emitted and the ref is outdated.
  final fetches = _fetches(ref);
  final keys = ref.read(ed25519KeysProvider);
  final cache = ref.read(_agentSnapshotCacheProvider);
  return channels.when(
    data: (list) => list.isEmpty
        ? Stream.value(const AgentPanelState.noHost())
        : _pollHosts(fetches, keys, cache, list),
    loading: () => const Stream.empty(),
    error: (_, _) => const Stream.empty(),
  );
});

Stream<AgentPanelState> _pollHosts(
  _Fetches fetches,
  Ed25519Keys keys,
  _AgentSnapshotCache cache,
  List<AgentChannel> channels,
) {
  // One loop per host: an outcome lands as its host answers, and a host still dialling
  // keeps the outcome it last reported rather than holding the others back.
  final latest = <String, HostOutcome>{};
  var live = true;
  late final StreamController<AgentPanelState> panel;
  Future<void> loop(AgentChannel channel) async {
    final backoff = WatcherBackoff();
    try {
      while (live) {
        final outcome = await _poll(fetches, keys, cache, channel);
        if (!live) return;
        latest[outcome.key] = outcome;
        panel.add(
          AgentPanelState.linked([
            for (final channel in channels)
              ?latest[channelKey(channel.host.id, channel.source)],
          ]),
        );
        if (!outcome.retryable) return;
        if (outcome.unanswered) {
          backoff.advance();
          await Future<void>.delayed(backoff.current);
        } else {
          backoff.reset();
          await Future<void>.delayed(const Duration(seconds: 10));
        }
      }
    } catch (error, stack) {
      if (live) panel.addError(error, stack);
    }
  }

  panel = StreamController(
    onListen: () {
      for (final channel in channels) {
        unawaited(loop(channel));
      }
    },
    onCancel: () => live = false,
  );
  return panel.stream;
}

Future<HostOutcome> _poll(
  _Fetches fetches,
  Ed25519Keys keys,
  _AgentSnapshotCache caches,
  AgentChannel channel,
) async {
  final (:host, :source) = channel;
  final cache = caches.forChannel(channelKey(host.id, source));
  final fetch = switch (source) {
    AgentSource.herdr => fetches.herdr,
    AgentSource.engine => fetches.engine,
  };
  HostOutcome failure(HostFailureKind kind, {int? protocol, String? detail}) =>
      HostOutcome(
        host: host,
        failure: kind,
        source: source,
        agents: cache.agents,
        lastGoodAt: cache.receivedAt,
        protocol: protocol,
        detail: detail,
      );

  // debugPrint rather than dart:developer: only the former reaches logcat.
  void log(Object error) => debugPrint('$appSlug.herdr ${host.name}: $error');

  final privateKey = await keys.privateKey(host.keyId);
  if (privateKey == null) {
    log('no private key stored for ${host.keyId}');
    return failure(HostFailureKind.keyRejected);
  }
  final asked = ++cache._asked;
  try {
    final agents = await fetch(
      address: host.address,
      port: host.port,
      user: host.user,
      privateKey: privateKey,
      verifier: HostKeyVerifier.pinnedOnly(host.hostKey),
    );
    if (asked > cache._held) {
      cache
        ..agents = agents
        ..receivedAt = DateTime.now()
        .._held = asked;
    }
    return HostOutcome(
      host: host,
      source: source,
      agents: cache.agents,
      lastGoodAt: cache.receivedAt,
    );
  } on HostFailure catch (error) {
    log(error.detail ?? error);
    return failure(error.kind, protocol: error.protocol, detail: error.detail);
  } on EngineRefused catch (error) {
    log(error);
    return failure(HostFailureKind.protocolMismatch);
  }
}

class AgentStates {
  const AgentStates({
    required this.blocked,
    required this.working,
    required this.done,
    required this.idle,
  });

  factory AgentStates.of(List<HostOutcome> outcomes) {
    var blocked = 0;
    var working = 0;
    var done = 0;
    var idle = 0;
    for (final outcome in outcomes) {
      if (!outcome.ok) continue;
      for (final agent in outcome.agents) {
        switch (agent.state) {
          case BlockedState():
            blocked++;
          case WorkingState():
            working++;
          case DoneState():
            done++;
          case IdleState():
            idle++;
          case UnknownState():
            break;
        }
      }
    }
    return AgentStates(
      blocked: blocked,
      working: working,
      done: done,
      idle: idle,
    );
  }

  final int blocked;
  final int working;
  final int done;
  final int idle;

  bool get news => blocked > 0 || working > 0 || done > 0;

  String get line => [
    if (blocked > 0) '$blocked BLOCKED',
    if (working > 0) '$working WORKING',
    if (done > 0) '$done DONE',
    if (idle > 0) '$idle IDLE',
  ].join(' · ');
}

String agentTally(List<HostOutcome> outcomes) {
  final states = AgentStates.of(outcomes);
  return [
    if (states.blocked > 0) '${states.blocked} BLOCKED',
    if (states.working > 0) '${states.working} WORKING',
  ].join(' · ');
}
