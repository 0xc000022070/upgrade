import 'package:upgrade/platform/rex/rex_session.dart';
import 'package:upgrade/platform/rex/rex_target.dart';
import 'package:upgrade/platform/shell/remote_shell.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

abstract final class RexCommands {
  static const _separator = '\x1e';
  static const _absent = 'no-rex';

  /// Never starts a server: looking at a host must not leave one running on it.
  static String sessions() => underSh(
    'for s in \$(rex --autostart=false ls -q --short=false 2>/dev/null); do '
    "printf '\\036'; "
    'rex --autostart=false window ls --json -s "\$s" 2>/dev/null; '
    'done; exit 0',
  );

  static List<RexSession> parseSessions(String source) => [
    for (final part in source.split(_separator).skip(1))
      ?RexSession.parse(rexJson(part)),
  ];

  /// Only a named session may start the server. A terminal picked from a server its user
  /// has since quit is gone with it.
  static String server(RexTarget target) => underSh(
    'command -v rex >/dev/null 2>&1 || { echo $_absent; exit 0; }; '
    '${switch (target) {
      RexNamed() => 'rex server start --json',
      RexBlock() => 'rex --autostart=false server status --json',
    }} 2>/dev/null; exit 0',
  );

  static String parseSocket(String source) {
    if (source.trim() == _absent) {
      throw const HostFailure.rexUnavailable('rex is not on this host');
    }
    if (rexJson(source) case {'endpoint': final String endpoint}) {
      final uri = Uri.tryParse(endpoint);
      if (uri != null && uri.isScheme('unix') && uri.path.startsWith('/')) {
        try {
          return Uri.decodeComponent(uri.path);
        } on FormatException {
          throw const HostFailure.rexUnavailable('its socket has no name');
        }
      }
    }
    throw const HostFailure.rexUnavailable('the rex server is not running');
  }
}
