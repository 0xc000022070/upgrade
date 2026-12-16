import 'package:upgrade/application/files/photo_cut.dart';
import 'package:upgrade/platform/files/photo_picker.dart';

Future<List<ReviewedPhoto>> pickReviewed(
  PhotoReview review, {
  Future<List<String>> Function() from = pickPhotoPaths,
}) async {
  final paths = await from();
  if (paths.isEmpty) return const [];
  return await review(paths) ?? const [];
}
