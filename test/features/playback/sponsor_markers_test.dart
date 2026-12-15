import 'package:bilisail/features/playback/domain/sponsor_repository.dart';
import 'package:bilisail/features/playback/presentation/sponsor_markers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

SponsorSegment _segment(
  String category,
  int startSeconds,
  int endSeconds, {
  Duration videoDuration = Duration.zero,
}) => SponsorSegment(
  id: '$category-$startSeconds',
  category: category,
  start: Duration(seconds: startSeconds),
  end: Duration(seconds: endSeconds),
  videoDuration: videoDuration,
);

void main() {
  test('categories use the community palette with a neutral fallback', () {
    expect(sponsorCategoryColor('sponsor'), const Color(0xff00d400));
    expect(sponsorCategoryColor('intro'), const Color(0xff00ffff));
    expect(sponsorCategoryColor('outro'), const Color(0xff0202ed));
    expect(sponsorCategoryColor('selfpromo'), const Color(0xffffff00));
    expect(sponsorCategoryColor('interaction'), const Color(0xffcc00ff));
    expect(sponsorCategoryColor('preview'), const Color(0xff008fd6));
    // Every supported category has its own colour.
    final colors = {
      for (final category in [
        'sponsor',
        'intro',
        'outro',
        'selfpromo',
        'interaction',
        'preview',
      ])
        sponsorCategoryColor(category),
    };
    expect(colors, hasLength(6));
    expect(sponsorCategoryColor('chapter'), sponsorUnknownCategoryColor);
  });

  test('segments become sorted fractions with their category colour', () {
    final ranges = sponsorMarkerRanges([
      _segment('outro', 90, 120),
      _segment('sponsor', 10, 20),
    ], const Duration(seconds: 120));
    expect(ranges, hasLength(2));
    expect(ranges.first.start, closeTo(10 / 120, 1e-9));
    expect(ranges.first.end, closeTo(20 / 120, 1e-9));
    expect(ranges.first.color, sponsorCategoryColor('sponsor'));
    expect(ranges.last.start, closeTo(90 / 120, 1e-9));
    expect(ranges.last.color, sponsorCategoryColor('outro'));
  });

  test('unusable bounds are dropped instead of stretched across the bar', () {
    final ranges = sponsorMarkerRanges([
      _segment('sponsor', -5, 5), // negative start
      _segment('intro', 30, 30), // zero width
      _segment('outro', 200, 210), // starts past the end
      _segment(
        'preview',
        100,
        130,
        videoDuration: const Duration(seconds: 120),
      ),
    ], const Duration(seconds: 120));
    expect(ranges, hasLength(1));
    // A valid segment that runs past the duration is clipped to the bar.
    expect(ranges.single.start, closeTo(100 / 120, 1e-9));
    expect(ranges.single.end, 1.0);
  });

  test('a segment reported for another video duration is dropped', () {
    final ranges = sponsorMarkerRanges([
      _segment('preview', 10, 20, videoDuration: const Duration(seconds: 2)),
      _segment('intro', 10, 20, videoDuration: const Duration(seconds: 50)),
      _segment('sponsor', 20, 30, videoDuration: const Duration(seconds: 120)),
    ], const Duration(seconds: 120));
    expect(ranges, hasLength(1));
    expect(ranges.single.color, sponsorCategoryColor('sponsor'));
    // A two-second tolerance matches SponsorSegment.matches.
    final withinTolerance = sponsorMarkerRanges([
      _segment('intro', 10, 20, videoDuration: const Duration(seconds: 122)),
    ], const Duration(seconds: 120));
    expect(withinTolerance, hasLength(1));
  });

  test('equal bounds keep input order instead of arbitrary sort order', () {
    final ranges = sponsorMarkerRanges([
      _segment('sponsor', 10, 20),
      _segment('intro', 10, 20),
      _segment('outro', 10, 20),
    ], const Duration(seconds: 120));
    expect(ranges, hasLength(3));
    expect(ranges[0].color, sponsorCategoryColor('sponsor'));
    expect(ranges[1].color, sponsorCategoryColor('intro'));
    expect(ranges[2].color, sponsorCategoryColor('outro'));
  });

  test('an unknown duration produces no markers', () {
    expect(
      sponsorMarkerRanges([_segment('sponsor', 1, 2)], Duration.zero),
      isEmpty,
    );
  });

  test('the same input paints identically across rebuilds', () {
    final first = sponsorMarkerRanges([
      _segment('sponsor', 5, 8),
    ], const Duration(seconds: 60));
    final second = sponsorMarkerRanges([
      _segment('sponsor', 5, 8),
    ], const Duration(seconds: 60));
    expect(first, second);
  });
}
