import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:upgrade/application/drops/clips.dart';
import 'package:upgrade/application/files/photo_cut.dart';
import 'package:upgrade/application/files/photo_pick.dart';
import 'package:upgrade/platform/files/photo_picker.dart';

typedef PhotoProgress = void Function(int index, int count);

/// The picker's own resize is used on the way in; what comes back is then made a PNG
/// here, because that is the one type the clipboard readers on the host ask for.
Future<List<Uint8List>> pickPhotos(
  PhotoReview review,
  PhotoProgress preparing, {
  Future<List<String>> Function() from = pickPhotoPaths,
}) async {
  final photos = <Uint8List>[];
  final reviewed = await pickReviewed(review, from: from);
  for (final (i, photo) in reviewed.indexed) {
    preparing(i, reviewed.length);
    final bytes = await File(photo.path).readAsBytes();
    final cut = untouched(photo)
        ? null
        : await cutImage(bytes, photo.keep, photo.marks);
    photos.add(
      cut ?? (pngSize(bytes) != null ? bytes : await transcodeToPng(bytes)),
    );
  }
  return photos;
}

/// Through the engine's own codecs: the picker hands back a JPEG on Android whenever it
/// resized, and nothing else in the app decodes one.
Future<Uint8List> transcodeToPng(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    final frame = await codec.getNextFrame();
    try {
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('png encode failed');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      frame.image.dispose();
    }
  } finally {
    codec.dispose();
  }
}
