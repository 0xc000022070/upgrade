import 'package:upgrade/platform/ssh/host_failure.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';

/// Null for anything unexpected: a bug in the layer above reads better as itself than as
/// a reason line.
HostFailure? shellFailureFor(Object error, [HostKeyRefusal? refusal]) {
  final failure = translateHostFailure(error, refusal, remap: const {});
  return failure != null && shellFailureKinds.contains(failure.kind)
      ? failure
      : null;
}

/// The kinds a dial can end in; anything else is dropped to a closed stream and retried.
const shellFailureKinds = {
  HostFailureKind.unresolved,
  HostFailureKind.unreachable,
  HostFailureKind.offline,
  HostFailureKind.noRoute,
  HostFailureKind.timedOut,
  HostFailureKind.refused,
  HostFailureKind.handshakeFailed,
  HostFailureKind.keyRejected,
  HostFailureKind.shellRefused,
  HostFailureKind.rexUnavailable,
  HostFailureKind.streamClosed,
  HostFailureKind.hostKeyUnverified,
  HostFailureKind.hostKeyChanged,
};
