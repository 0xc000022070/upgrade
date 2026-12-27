import 'dart:typed_data';

/// Whether [bytes] are a focus or mouse report, which a view sends without the user typing.
bool isViewReport(Uint8List bytes) {
  if (bytes.length < 3 || bytes[0] != 0x1b || bytes[1] != 0x5b) return false;
  final last = bytes.last;
  if (bytes.length == 3) return last == 0x49 || last == 0x4f;
  if (bytes[2] == 0x4d) return bytes.length == 6;
  return last == 0x4d || (bytes[2] == 0x3c && last == 0x6d);
}
