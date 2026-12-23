import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

class DeviceFrame {
  const DeviceFrame({
    required this.width,
    required this.height,
    required this.bytes,
  });

  final int width;
  final int height;

  final Uint8List bytes;
}

class DeviceCaptureFailed implements Exception {
  const DeviceCaptureFailed(this.message);

  final String message;

  @override
  String toString() => 'DeviceCaptureFailed($message)';
}

class DeviceFrameDecoder extends StreamTransformerBase<List<int>, DeviceFrame> {
  const DeviceFrameDecoder();

  @override
  Stream<DeviceFrame> bind(Stream<List<int>> stream) {
    late final StreamController<DeviceFrame> out;
    StreamSubscription<List<int>>? source;
    final buffer = BytesBuilder(copy: false);
    var pending = Uint8List(0);
    ({int width, int height, int length})? header;

    void drain() {
      while (true) {
        final expected = header;
        if (expected != null) {
          if (pending.length < expected.length) return;
          out.add(
            DeviceFrame(
              width: expected.width,
              height: expected.height,
              bytes: Uint8List.sublistView(pending, 0, expected.length),
            ),
          );
          pending = Uint8List.sublistView(pending, expected.length);
          header = null;
          continue;
        }
        final newline = pending.indexOf(0x0A);
        if (newline < 0) return;
        final line = latin1.decode(Uint8List.sublistView(pending, 0, newline));
        pending = Uint8List.sublistView(pending, newline + 1);
        final parts = line.split(' ');
        switch (parts.first) {
          case 'F' when parts.length == 4:
            final width = int.tryParse(parts[1]);
            final height = int.tryParse(parts[2]);
            final length = int.tryParse(parts[3]);
            if (width == null || height == null || length == null) {
              out.addError(DeviceCaptureFailed('bad header: $line'));
              return;
            }
            header = (width: width, height: height, length: length);
          case 'E':
            out.addError(DeviceCaptureFailed(line.substring(1).trim()));
          case 'K' || '':
            break;
          default:
            out.addError(DeviceCaptureFailed('bad header: $line'));
            return;
        }
      }
    }

    out = StreamController<DeviceFrame>(
      onListen: () {
        source = stream.listen(
          (chunk) {
            buffer.add(chunk);
            final expected = header;
            if (expected != null &&
                pending.length + buffer.length < expected.length) {
              return;
            }
            final arrived = buffer.takeBytes();
            pending = pending.isEmpty
                ? arrived
                : (BytesBuilder(copy: false)
                        ..add(pending)
                        ..add(arrived))
                      .takeBytes();
            drain();
          },
          onError: out.addError,
          onDone: out.close,
        );
      },
      onPause: () => source?.pause(),
      onResume: () => source?.resume(),
      onCancel: () => source?.cancel(),
    );
    return out.stream;
  }
}
