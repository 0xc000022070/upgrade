import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'package:upgrade/platform/ssh/host_links.dart';
import 'package:upgrade/platform/ssh/ssh_settle.dart';

final micCommand =
    'if command -v upgraded >/dev/null 2>&1; then upgraded mic; s=\$?; '
    '[ "\$s" -ne 2 ] && exit "\$s"; fi; '
    'exec sh -c "\$(echo ${base64Encode(utf8.encode(_micScript))} | base64 -d)"';

const _micScript = r'''
set -u
pactl info >/dev/null 2>&1 || exit 3
if command -v pacat >/dev/null 2>&1; then
  play() { pacat --playback --device=upgrade_voice --format=s16le --rate=16000 --channels=1 --raw --latency-msec=40; }
elif command -v pw-cat >/dev/null 2>&1; then
  play() { pw-cat --playback --target=upgrade_voice --format=s16 --rate=16000 --channels=1 --latency=40ms -; }
else
  echo 'neither pacat nor pw-cat is on this host' >&2
  exit 3
fi
pactl list short modules | awk '$2 == "module-null-sink" && /sink_name=upgrade_voice/ { print $1 }' |
  while read -r stale; do pactl unload-module "$stale"; done
mod=$(pactl load-module module-null-sink sink_name=upgrade_voice rate=16000 channels=1) || exit 3
dir=$(mktemp -d) || exit 1
scanner=
cleanup() {
  [ -n "$scanner" ] && kill "$scanner" 2>/dev/null
  pactl unload-module "$mod" 2>/dev/null
  rm -f "$dir/moved" "$dir/heard"
  rmdir "$dir" 2>/dev/null
}
trap 'cleanup; exit 1' TERM INT HUP
claude() {
  p=$1
  n=0
  while [ "$p" -gt 1 ] 2>/dev/null && [ "$n" -lt 32 ]; do
    for name in "$(cat "/proc/$p/comm" 2>/dev/null)" $(tr '\0' '\n' <"/proc/$p/cmdline" 2>/dev/null | head -n 2); do
      case "${name##*/}" in *claude*) return 0 ;; esac
      case "$name" in */claude-code/*) return 0 ;; esac
    done
    p=$(sed 's/.*) //' "/proc/$p/stat" 2>/dev/null | cut -d' ' -f2)
    n=$((n + 1))
  done
  return 1
}
outputs() {
  LC_ALL=C pactl list source-outputs 2>/dev/null | awk '
    /^Source Output #/ { if (id != "") print id, src, cl, pid; id = substr($3, 2); src = "-"; cl = "-"; pid = "-" }
    /^[ \t]*Source: / { src = $2 }
    /^[ \t]*Client: / { cl = $2 }
    /application\.process\.id = / { gsub(/"/, "", $3); pid = $3 }
    END { if (id != "") print id, src, cl, pid }'
}
client_pid() {
  LC_ALL=C pactl list clients 2>/dev/null | awk -v want="#$1" '
    /^Client #/ { on = ($2 == want) }
    on && /application\.process\.id = / { gsub(/"/, "", $3); print $3; exit }'
}
ours=$(pactl list short sources | awk '$2 == "upgrade_voice.monitor" { print $1 }')
: >"$dir/moved"
(
  while :; do
    outputs | while read -r id src cl pid; do
      grep -qx "$id" "$dir/moved" && continue
      [ "$pid" = - ] && pid=$(client_pid "$cl")
      [ -n "$pid" ] && claude "$pid" || continue
      if [ "$src" = "$ours" ] || pactl move-source-output "$id" upgrade_voice.monitor 2>/dev/null; then
        echo "$id" >>"$dir/moved"
        [ -e "$dir/heard" ] || { : >"$dir/heard"; echo heard; }
      fi
    done
    sleep 0.1
  done
) &
scanner=$!
echo ready
waited=0
while [ ! -e "$dir/heard" ] && [ "$waited" -lt 80 ]; do
  sleep 0.05
  waited=$((waited + 1))
done
if [ -e "$dir/heard" ]; then
  play
  sleep 0.2
fi
kill "$scanner" 2>/dev/null
scanner=
def=$(LC_ALL=C pactl info | sed -n 's/^Default Source: //p')
live=$(outputs | cut -d' ' -f1)
back=
for id in $(cat "$dir/moved"); do
  echo "$live" | grep -qx "$id" && pactl move-source-output "$id" "$def" && back=1
done
[ -n "$back" ] && sleep 0.15
cleanup
echo done
''';

abstract interface class MicRelay {
  Stream<String> get lines;

  void feed(Uint8List pcm);

  void end();

  void abort();

  Future<(int?, String)> get exited;
}

final class SshMicRelay implements MicRelay {
  SshMicRelay(this._lease, this._session) {
    final errors = BytesBuilder(copy: false);
    final drained = _session.stderr
        .forEach(errors.add)
        .catchError((Object _) {});
    exited = _session.done
        .catchError((Object _) {})
        .then((_) => drained)
        .then(
          (_) => (
            _session.exitCode,
            utf8.decode(errors.takeBytes(), allowMalformed: true).trim(),
          ),
        )
        .whenComplete(_lease.release);
  }

  static Future<SshMicRelay> open(HostLease lease) async {
    try {
      final session = await openWithin(
        lease.execute(micCommand),
        const Duration(seconds: 10),
        endExec,
      );
      return SshMicRelay(lease, session);
    } catch (_) {
      lease.release();
      rethrow;
    }
  }

  final HostLease _lease;
  final SSHSession _session;
  var _ended = false;

  @override
  late final Future<(int?, String)> exited;

  @override
  Stream<String> get lines => _session.stdout
      .cast<List<int>>()
      .transform(utf8.decoder)
      .transform(const LineSplitter());

  @override
  void feed(Uint8List pcm) {
    if (!_ended) _session.stdin.add(pcm);
  }

  @override
  void end() {
    if (_ended) return;
    _ended = true;
    unawaited(_session.stdin.close().catchError((Object _) {}));
  }

  @override
  void abort() {
    _ended = true;
    endExec(_session);
  }
}
