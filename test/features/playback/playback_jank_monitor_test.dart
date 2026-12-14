import 'package:bilisail/features/playback/application/playback_jank_monitor.dart';
import 'package:flutter_test/flutter_test.dart';

void _frame(
  FrameTimingAccumulator accumulator, {
  required int buildMs,
  required int rasterMs,
  required int totalMs,
}) => accumulator.addFrame(
  total: Duration(milliseconds: totalMs),
  build: Duration(milliseconds: buildMs),
  raster: Duration(milliseconds: rasterMs),
);

void main() {
  test('a window reports counts and 95th percentiles', () {
    final accumulator = FrameTimingAccumulator(
      budget: const Duration(milliseconds: 16),
    );
    for (var i = 0; i < 19; i++) {
      _frame(accumulator, buildMs: 1, rasterMs: 2, totalMs: 3);
    }
    // One slow frame is counted; it must not hide the fast majority.
    _frame(accumulator, buildMs: 20, rasterMs: 30, totalMs: 50);
    final window = accumulator.takeWindow();
    expect(window.frames, 20);
    expect(window.slowFrames, 1);
    expect(window.slowRatio, closeTo(0.05, 0.001));
    // 19 of 20 frames are fast, so the p95 keeps the typical frame.
    expect(window.uiP95, const Duration(milliseconds: 1));
    expect(window.rasterP95, const Duration(milliseconds: 2));
    // The window resets so the next sample cannot double count.
    expect(accumulator.takeWindow().frames, 0);

    // When most frames are slow the p95 reports that instead.
    for (var i = 0; i < 25; i++) {
      _frame(accumulator, buildMs: 20, rasterMs: 30, totalMs: 50);
    }
    final slow = accumulator.takeWindow();
    expect(slow.slowFrames, 25);
    expect(slow.uiP95, const Duration(milliseconds: 20));
    expect(slow.rasterP95, const Duration(milliseconds: 30));
  });

  test('fast frames do not count as slow', () {
    final accumulator = FrameTimingAccumulator(
      budget: const Duration(milliseconds: 16),
    );
    for (var i = 0; i < 60; i++) {
      _frame(accumulator, buildMs: 2, rasterMs: 3, totalMs: 5);
    }
    final window = accumulator.takeWindow();
    expect(window.frames, 60);
    expect(window.slowFrames, 0);
    expect(window.slowRatio, 0);
  });

  test('empty windows stay empty instead of inventing zeros', () {
    final accumulator = FrameTimingAccumulator();
    final window = accumulator.takeWindow();
    expect(window.frames, 0);
    expect(window.slowRatio, 0);
    expect(window.uiP95, Duration.zero);
  });

  test('sample buffers stay bounded under a long window', () {
    final accumulator = FrameTimingAccumulator(
      budget: const Duration(milliseconds: 16),
      maxSamples: 8,
    );
    for (var i = 0; i < 200; i++) {
      _frame(accumulator, buildMs: 1, rasterMs: 1, totalMs: 2);
    }
    final window = accumulator.takeWindow();
    // Every frame still counts even though percentiles sample the first eight.
    expect(window.frames, 200);
    expect(window.uiP95, greaterThan(Duration.zero));
  });
}
