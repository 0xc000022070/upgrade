import 'package:upgrade/platform/devices/device_answers.dart';
import 'package:upgrade/platform/shell/remote_shell.dart';

const _avdOf = r'''
avd() {
  n=$(adb -s "$1" emu avd name </dev/null 2>/dev/null | head -n 1 | tr -d '\r')
  [ -n "$n" ] || n=$(adb -s "$1" shell getprop ro.boot.qemu.avd_name </dev/null 2>/dev/null | tr -d '\r')
  printf '%s' "$n"
}
''';

const _fail = r'''
fail() {
  m=$(printf '%s\n' "$1" | grep -E 'Error|ERROR' | tail -n 1)
  [ -n "$m" ] || m=$(printf '%s\n' "$1" | grep . | tail -n 1)
  printf 'E %s\n' "$(printf '%s' "${m:-failed}" | head -c 200 | tr '\n' ' ')"
}
''';

const _stop = r'''
stop() {
  adb -s "$1" emu kill </dev/null >/dev/null 2>&1
  i=0
  while adb devices </dev/null 2>/dev/null | awk -v s="$1" '$1 == s && $2 == "device" { f = 1 } END { exit !f }'; do
    i=$((i + 1))
    [ "$i" -ge 30 ] && return 1
    sleep 1
  done
  return 0
}
''';

// stderr goes through a file: an adb server started here can hold a captured pipe open.
// Status 2 is the `xcrun` every Mac has when no Xcode is behind it.
const _ask = r'''
ask() {
  e=$(mktemp) || { echo "X $1 no temporary file"; return 1; }
  out=$("$@" </dev/null 2>"$e")
  code=$?
  err=$(cat "$e")
  rm -f "$e"
  [ "$code" -eq 0 ] && return 0
  case $err in *'unable to find utility'*|*'active developer path'*) return 2 ;; esac
  fail "$err" | sed "s/^E/X $1/"
  return 1
}
''';

const _listBody = r'''
if command -v adb >/dev/null 2>&1; then
  seen=
  ask adb devices -l && printf '%s\n' "$out" |
    awk '$2 == "device" { if (/ usb:/ || $1 ~ /^emulator-/) print $1; else w = w $1 "\n" } END { printf "%s", w }' |
    while read -r s; do
    n=$(avd "$s")
    if [ -n "$n" ]; then
      printf 'E %s %s\n' "$s" "$n"
      continue
    fi
    p=$(adb -s "$s" shell 'echo "$(getprop ro.serialno) $(getprop ro.product.model)"' </dev/null 2>/dev/null | tr -d '\r')
    id=${p%% *}
    case " $seen " in *" $id "*) [ -n "$id" ] && continue ;; esac
    seen="$seen $id"
    printf 'A %s %s\n' "$s" "${p#* }"
  done
fi
''';

const _simulatorsBody = r'''
if command -v xcrun >/dev/null 2>&1; then
  ask xcrun simctl list devices -j
  case $? in
    0) printf 'T I\n@simctl\n%s\n' "$out" ;;
    1) echo 'T I' ;;
  esac
fi
''';

const _stoppedBody = r'''
if command -v emulator >/dev/null 2>&1; then
  echo 'T A'
  up=
  if command -v adb >/dev/null 2>&1 && ask adb devices; then
    up=$(printf '%s\n' "$out" | while read -r s state; do
      [ "$state" = device ] && avd "$s" && echo
    done)
  fi
  ask emulator -list-avds && printf '%s\n' "$out" | while IFS= read -r n; do
    case $n in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    printf '%s\n' "$up" | grep -qxF -- "$n" && continue
    printf 'E %s\n' "$n"
  done
fi
''';

const _bootStart = r'''
command -v emulator >/dev/null 2>&1 || { echo 'E no emulator'; exit 0; }
command -v adb >/dev/null 2>&1 || { echo 'E no adb'; exit 0; }
d=$(mktemp -d) || { echo 'E no temporary directory'; exit 0; }
trap 'rm -rf "$d"' EXIT
trap 'exit 0' HUP INT TERM PIPE
detach() {
  if command -v setsid >/dev/null 2>&1; then setsid "$@"
  else perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' "$@"; fi
}
detach sh -c 'emulator "$@" 2>&1 | { head -c 65536 >"$0"; cat >/dev/null; }' "$d/log" -avd "$name" -no-window -no-audio''';

const _bootWait = r''' </dev/null >/dev/null 2>&1 &
pid=$!
while :; do
  if ! kill -0 "$pid" 2>/dev/null; then
    fail "$(tail -n 5 "$d/log")"
    exit 0
  fi
  for s in $(adb devices </dev/null 2>/dev/null | awk '$2 == "device" && $1 ~ /^emulator-/ { print $1 }'); do
    [ "$(avd "$s")" = "$name" ] || continue
    [ "$(adb -s "$s" shell getprop sys.boot_completed </dev/null 2>/dev/null | tr -d '\r')" = 1 ] || continue
    printf 'B %s\n' "$s"
    exit 0
  done
  sleep 2
done
''';

const _catalogAndroid = r'''
command -v avdmanager >/dev/null 2>&1 || { echo 'X'; exit 0; }
avdmanager list device -c </dev/null 2>/dev/null | grep -E '^[A-Za-z0-9._-]+$' | sed 's/^/P /'
sdk=${ANDROID_SDK_ROOT:-$ANDROID_HOME}
if [ -z "$sdk" ] && e=$(command -v emulator); then sdk=$(dirname "$(dirname "$e")"); fi
found=
for dir in "$sdk"/system-images/*/*/*; do
  [ -n "$sdk" ] && [ -d "$dir" ] || continue
  found=1
  printf 'S %s\n' "$(printf 'system-images/%s' "${dir#"$sdk"/system-images/}" | tr / ';')"
done
if [ -z "$found" ] && command -v sdkmanager >/dev/null 2>&1; then
  sdkmanager --list_installed </dev/null 2>/dev/null | sed -n 's/^ *\(system-images;[^ |]*\).*/S \1/p'
fi
''';

const _catalogSimulator = r'''
command -v xcrun >/dev/null 2>&1 || { echo 'X'; exit 0; }
echo '@devicetypes'
xcrun simctl list devicetypes -j </dev/null 2>/dev/null
echo '@runtimes'
xcrun simctl list runtimes -j </dev/null 2>/dev/null
''';

String _set(Map<String, String> values) => [
  for (final MapEntry(:key, :value) in values.entries)
    '$key=${shellQuote(value)}\n',
].join();

const _sayEnd = "printf '\\n$listEnd\\n'";

abstract final class DeviceCommands {
  static const listLimit = Duration(seconds: 30);

  static String list(DeviceKind kind) => _listing(kind, _listBody);

  static String stopped(DeviceKind kind) => _listing(kind, _stoppedBody);

  static String _listing(DeviceKind kind, String android) => underSh(
    '$_fail$_ask${switch (kind) {
      DeviceKind.android => '$_avdOf$android',
      DeviceKind.simulator => _simulatorsBody,
    }}$_sayEnd',
  );

  static String boot(StoppedDevice device, {required bool cold}) =>
      switch (device.kind) {
        DeviceKind.simulator => underSh(
          '${_set({'id': device.id})}$_fail'
          r'if out=$(xcrun simctl boot "$id" 2>&1 </dev/null); then echo OK; else fail "$out"; fi',
        ),
        DeviceKind.android => underSh(
          '${_set({'name': device.id})}$_avdOf$_fail$_bootStart'
          '${cold ? ' -no-snapshot-load' : ''}$_bootWait',
        ),
      };

  static String shutDown(HostDevice device) => switch (device.kind) {
    DeviceKind.simulator => underSh(
      '${_set({'id': device.id})}$_fail'
      r'if out=$(xcrun simctl shutdown "$id" 2>&1 </dev/null); then echo OK; else fail "$out"; fi',
    ),
    DeviceKind.android => underSh(
      '${_set({'serial': device.id})}$_stop'
      r'''if stop "$serial"; then echo OK; else echo 'E still running'; fi''',
    ),
  };

  static String delete({
    required DeviceKind kind,
    required String id,
    String? serial,
  }) => switch (kind) {
    DeviceKind.simulator => underSh(
      '${_set({'id': id})}$_fail'
      r'''
xcrun simctl shutdown "$id" </dev/null >/dev/null 2>&1
if out=$(xcrun simctl delete "$id" 2>&1 </dev/null); then echo OK; else fail "$out"; fi
''',
    ),
    DeviceKind.android => underSh(
      '${_set({'name': id, 'serial': serial ?? ''})}$_fail$_stop'
      r'''
command -v avdmanager >/dev/null 2>&1 || { echo 'E no avdmanager'; exit 0; }
if [ -n "$serial" ] && ! stop "$serial"; then echo 'E still running'; exit 0; fi
if out=$(avdmanager delete avd -n "$name" 2>&1 </dev/null); then echo OK; else fail "$out"; fi
''',
    ),
  };

  static String catalog(DeviceKind kind) => switch (kind) {
    DeviceKind.android => underSh(_catalogAndroid),
    DeviceKind.simulator => underSh(_catalogSimulator),
  };

  static String create(NewDevice device) => switch (device.kind) {
    DeviceKind.android => underSh(
      '${_set({'name': device.name, 'image': device.image, 'profile': device.profile})}$_fail'
      r'''
command -v avdmanager >/dev/null 2>&1 || { echo 'E no avdmanager'; exit 0; }
if out=$(echo no | avdmanager create avd -n "$name" -k "$image" -d "$profile" 2>&1); then echo OK; else fail "$out"; fi
''',
    ),
    DeviceKind.simulator => underSh(
      '${_set({'name': device.name, 'type': device.profile, 'runtime': device.image})}$_fail'
      r'''
if out=$(xcrun simctl create "$name" "$type" "$runtime" 2>&1 </dev/null); then echo OK; else fail "$out"; fi
''',
    ),
  };

  /// A path, not `-`: Xcode 27's `simctl` writes `-` as a file named `-` instead of
  /// stdout, and a path works on every `simctl` back to Xcode 8.2.
  static String capture(HostDevice device, String to) => switch (device.kind) {
    DeviceKind.android =>
      'adb -s ${shellQuote(device.id)} exec-out screencap -p >$to',
    DeviceKind.simulator =>
      'xcrun simctl io ${shellQuote(device.id)} screenshot --type=png $to',
  };

  static String frames(HostDevice device) => underSh('''
d=\$(mktemp -d) || exit 1
trap 'rm -rf "\$d"' EXIT
trap 'exit 0' HUP INT TERM PIPE
jpeg=
command -v sips >/dev/null 2>&1 && jpeg=1
last=
idle=0
while :; do
  if ! ${capture(device, r'"$d/f.png"')} 2>"\$d/err" </dev/null || [ ! -s "\$d/f.png" ]; then
    printf 'E %s\\n' "\$(head -c 200 "\$d/err" | tr '\\n' ' ')"
    exit 3
  fi
  sum=\$(cksum <"\$d/f.png")
  if [ "\$sum" != "\$last" ]; then
    last=\$sum
    set -- \$(od -An -tu1 -j16 -N8 "\$d/f.png")
    w=\$(( (\$1 << 24) + (\$2 << 16) + (\$3 << 8) + \$4 ))
    h=\$(( (\$5 << 24) + (\$6 << 16) + (\$7 << 8) + \$8 ))
    f=\$d/f.png
    if [ -n "\$jpeg" ] && sips -s format jpeg -s formatOptions 60 -Z 1200 "\$d/f.png" --out "\$d/f.jpg" >/dev/null 2>&1; then
      f=\$d/f.jpg
    fi
    printf 'F %s %s %s\\n' "\$w" "\$h" "\$(wc -c <"\$f" | tr -d ' ')"
    cat "\$f"
    idle=0
  else
    idle=\$((idle + 1))
    if [ "\$idle" -ge 8 ]; then
      idle=0
      printf 'K\\n'
    fi
  fi
  sleep 0.2
done
''');

  static String tap(HostDevice device, int x, int y) =>
      _input(device, 'tap $x $y');

  static String swipe(
    HostDevice device,
    int x1,
    int y1,
    int x2,
    int y2,
    Duration duration,
  ) => _input(device, 'swipe $x1 $y1 $x2 $y2 ${duration.inMilliseconds}');

  static String key(HostDevice device, String keycode) =>
      _input(device, 'keyevent $keycode');

  static String _input(HostDevice device, String args) =>
      'adb -s ${shellQuote(device.id)} shell input $args';
}
