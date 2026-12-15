import 'dart:async';

import 'package:bili_player/bili_player.dart';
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

  testWidgets('monitor reports windows with native drop deltas', (
    tester,
  ) async {
    var snapshot = const PlaybackSnapshot(
      phase: PlaybackPhase.playing,
      generation: 1,
    );
    var info = const PlayerPlaybackInformation(
      generation: 1,
      backend: 'media_kit',
      frameDrops: 4,
      decoderDrops: 2,
      avSyncSeconds: 0.012,
      cacheSeconds: 3.5,
    );
    final reports = <Map<String, Object?>>[];
    final monitor = PlaybackJankMonitor(
      readSnapshot: () => snapshot,
      sourceMatchesAccount: () => true,
      hasMedia: () => true,
      inspectInformation: () async => info,
      record: reports.add,
      window: const Duration(milliseconds: 100),
    );
    monitor.start();
    for (var i = 0; i < 10; i++) {
      monitor.accumulator.addFrame(
        total: const Duration(milliseconds: 40),
        build: const Duration(milliseconds: 1),
        raster: const Duration(milliseconds: 2),
      );
    }
    await tester.pump(const Duration(milliseconds: 110));
    await tester.pump();
    expect(reports, hasLength(1));
    final first = reports.single;
    expect(first['event'], 'frameWindow');
    expect(first['generation'], 1);
    expect(first['frames'], 10);
    expect(first['slowFrames'], 10);
    expect(first['dropped'], isNull, reason: 'first window has no baseline');
    expect(first['totalDropped'], 4);
    expect(first['decoderDropped'], isNull);
    expect(first['totalDecoderDropped'], 2);
    expect(first['avSyncMs'], 12.0);

    info = const PlayerPlaybackInformation(
      generation: 1,
      backend: 'media_kit',
      frameDrops: 5,
      decoderDrops: 2,
    );
    monitor.accumulator.addFrame(
      total: const Duration(milliseconds: 5),
      build: const Duration(milliseconds: 1),
      raster: const Duration(milliseconds: 1),
    );
    await tester.pump(const Duration(milliseconds: 110));
    await tester.pump();
    expect(reports, hasLength(2));
    expect(reports.last['frames'], 1);
    expect(reports.last['slowFrames'], 0);
    expect(reports.last['dropped'], 1);
    expect(reports.last['decoderDropped'], 0);
    expect(reports.last['totalDropped'], 5);
    await monitor.stop();
  });

  testWidgets('a source switch during the read discards the window', (
    tester,
  ) async {
    var snapshot = const PlaybackSnapshot(
      phase: PlaybackPhase.playing,
      generation: 1,
    );
    final pending = Completer<PlayerPlaybackInformation?>();
    final reports = <Map<String, Object?>>[];
    final monitor = PlaybackJankMonitor(
      readSnapshot: () => snapshot,
      sourceMatchesAccount: () => true,
      hasMedia: () => true,
      inspectInformation: () => pending.future,
      record: reports.add,
      window: const Duration(milliseconds: 50),
    );
    monitor.start();
    monitor.accumulator.addFrame(
      total: const Duration(milliseconds: 40),
      build: const Duration(milliseconds: 1),
      raster: const Duration(milliseconds: 1),
    );
    await tester.pump(const Duration(milliseconds: 60));
    snapshot = const PlaybackSnapshot(
      phase: PlaybackPhase.playing,
      generation: 2,
    );
    pending.complete(
      const PlayerPlaybackInformation(generation: 1, backend: 'media_kit'),
    );
    await tester.pump();
    expect(reports, isEmpty);
    await monitor.stop();
  });

  testWidgets('monitor ignores paused windows and empty playing windows', (
    tester,
  ) async {
    var snapshot = const PlaybackSnapshot(
      phase: PlaybackPhase.paused,
      generation: 1,
    );
    var reports = 0;
    final monitor = PlaybackJankMonitor(
      readSnapshot: () => snapshot,
      sourceMatchesAccount: () => true,
      hasMedia: () => true,
      inspectInformation: () async => null,
      record: (_) => reports++,
      window: const Duration(milliseconds: 50),
    );
    monitor.start();
    monitor.accumulator.addFrame(
      total: const Duration(milliseconds: 20),
      build: const Duration(milliseconds: 1),
      raster: const Duration(milliseconds: 1),
    );
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(reports, 0);
    expect(monitor.accumulator.takeWindow().frames, 0);
    snapshot = const PlaybackSnapshot(
      phase: PlaybackPhase.playing,
      generation: 1,
    );
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(reports, 0, reason: 'no frames and no native info to report');
    await monitor.stop();
    expect(monitor.accumulator.frames, 0);
  });
}
