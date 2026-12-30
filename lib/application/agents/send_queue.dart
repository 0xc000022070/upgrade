import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:upgrade/platform/herdr/agent_kind.dart';
import 'package:upgrade/application/agents/send.dart';
import 'package:upgrade/application/alerts/toasts.dart';
import 'package:upgrade/data/repositories/path_repository.dart';
import 'package:upgrade/brand.dart';

class PendingSend {
  const PendingSend({
    required this.id,
    this.itemId,
    required this.title,
    required this.target,
    required this.kind,
    required this.run,
    this.onDismissed,
    this.state = const SendSending(),
    this.sent,
  });

  final String id;
  final String? itemId;
  final String title;
  final PathTarget target;
  final AgentKind kind;
  final Future<SendState> Function(String id) run;

  final void Function()? onDismissed;

  final SendState state;

  /// Where the send landed, set just before the job leaves the queue.
  final SendSent? sent;

  PendingSend _to(SendState state, {SendSent? sent}) => PendingSend(
    id: id,
    itemId: itemId,
    title: title,
    target: target,
    kind: kind,
    run: run,
    onDismissed: onDismissed,
    state: state,
    sent: sent,
  );
}

class SendQueue extends Notifier<List<PendingSend>> {
  static const _uuid = Uuid();

  @override
  List<PendingSend> build() => const [];

  String start({
    String? id,
    String? itemId,
    required String title,
    required PathTarget target,
    required AgentKind kind,
    required Future<SendState> Function(String id) run,
    void Function()? onDismissed,
  }) {
    final existing = id == null ? null : _find(id);
    if (existing != null) {
      retry(existing.id);
      return existing.id;
    }
    final send = PendingSend(
      id: id ?? _uuid.v7(),
      itemId: itemId,
      title: title,
      target: target,
      kind: kind,
      run: run,
      onDismissed: onDismissed,
    );
    state = [...state, send];
    _run(send);
    return send.id;
  }

  void retry(String id) {
    final send = _find(id);
    if (send == null || send.state is SendSending) return;
    _put(send._to(const SendSending()));
    _run(send);
  }

  void dismiss(String id) {
    final send = _find(id);
    if (send == null || send.state is SendSending) return;
    ref.read(toastQueueProvider.notifier).dismiss(_toastId(id));
    state = [...state.where((other) => other.id != id)];
    send.onDismissed?.call();
  }

  Future<void> _run(PendingSend send) async {
    ref
        .read(toastQueueProvider.notifier)
        .raise(
          Toast(
            id: _toastId(send.id),
            verb: 'SENDING',
            subject: '${send.kind.name.toUpperCase()} · ${send.title}',
            busy: true,
          ),
        );
    SendState result;
    try {
      result = await send.run(send.id);
    } catch (error) {
      debugPrint('$appSlug.spawn ${send.target.host.name}: $error');
      result = const SendFailed('send failed');
    }
    final toasts = ref.read(toastQueueProvider.notifier);
    if (_find(send.id) == null) {
      toasts.dismiss(_toastId(send.id));
      return;
    }
    switch (result) {
      case SendSent():
        _put(send._to(send.state, sent: result));
        state = [...state.where((other) => other.id != send.id)];
        toasts.raise(
          Toast(
            id: _toastId(send.id),
            verb: 'SENT',
            subject: send.title,
            landed: true,
          ),
        );
      case SendFailed(:final reason):
        _put(send._to(result));
        toasts.raise(
          Toast(
            id: _toastId(send.id),
            verb: 'FAILED',
            subject: '$reason · ${send.title}',
            landed: false,
            actionLabel: 'RETRY',
            onAction: (ref) async =>
                ref.read(sendQueueProvider.notifier).retry(send.id),
          ),
        );
      case SendSending():
        break;
    }
  }

  void _put(PendingSend send) {
    state = [for (final other in state) other.id == send.id ? send : other];
  }

  PendingSend? _find(String id) {
    for (final send in state) {
      if (send.id == id) return send;
    }
    return null;
  }

  static String _toastId(String id) => 'send:$id';
}

final sendQueueProvider = NotifierProvider<SendQueue, List<PendingSend>>(
  SendQueue.new,
);
