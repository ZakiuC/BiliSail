import 'package:material_ui/material_ui.dart';

import '../domain/sponsor_repository.dart';

/// Category colours follow the community SponsorBlock palette so a segment is
/// recognisable next to the extension, the BBZQ module and other clients.
const sponsorCategoryColors = <String, Color>{
  'sponsor': Color(0xff00d400),
  'selfpromo': Color(0xffffff00),
  'interaction': Color(0xffcc00ff),
  'intro': Color(0xff00ffff),
  'outro': Color(0xff0202ed),
  'preview': Color(0xff008fd6),
};

/// Fallback for categories this build does not know yet.
const sponsorUnknownCategoryColor = Color(0xff9e9e9e);

Color sponsorCategoryColor(String category) =>
    sponsorCategoryColors[category] ?? sponsorUnknownCategoryColor;

/// One coloured range on the timeline, expressed as 0..1 fractions.
final class SponsorMarkerRange {
  const SponsorMarkerRange({
    required this.start,
    required this.end,
    required this.color,
  });

  final double start, end;
  final Color color;

  @override
  bool operator ==(Object other) =>
      other is SponsorMarkerRange &&
      other.start == start &&
      other.end == end &&
      other.color == color;

  @override
  int get hashCode => Object.hash(start, end, color);

  @override
  String toString() => 'SponsorMarkerRange($start..$end, $color)';
}

/// Maps community segments to paint ranges, dropping anything that cannot be
/// drawn (bad bounds, zero width, a duration mismatch) instead of clamping a
/// wrong segment across the whole bar.
///
/// A segment whose reported video duration differs from the player's by more
/// than two seconds belongs to another cut and is skipped. A valid segment
/// whose end runs past the player's duration is clipped to the bar.
///
/// Segments may overlap; ranges are returned sorted by start (then end, then
/// input order) so the painter draws them left to right and the ordering is
/// deterministic for equal bounds.
List<SponsorMarkerRange> sponsorMarkerRanges(
  List<SponsorSegment> segments,
  Duration duration,
) {
  final total = duration.inMicroseconds;
  if (total <= 0) return const [];
  final entries = <(SponsorMarkerRange, int)>[];
  for (final segment in segments) {
    if (segment.videoDuration > Duration.zero &&
        (segment.videoDuration - duration).abs() > const Duration(seconds: 2)) {
      continue;
    }
    final start = segment.start.inMicroseconds;
    final end = segment.end.inMicroseconds;
    if (start < 0 || end <= start || start >= total) continue;
    final clampedEnd = end > total ? total : end;
    entries.add((
      SponsorMarkerRange(
        start: start / total,
        end: clampedEnd / total,
        color: sponsorCategoryColor(segment.category),
      ),
      entries.length,
    ));
  }
  entries.sort((a, b) {
    final byStart = a.$1.start.compareTo(b.$1.start);
    if (byStart != 0) return byStart;
    final byEnd = a.$1.end.compareTo(b.$1.end);
    if (byEnd != 0) return byEnd;
    return a.$2.compareTo(b.$2);
  });
  return List.unmodifiable([for (final entry in entries) entry.$1]);
}
