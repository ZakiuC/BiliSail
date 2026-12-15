import 'dart:async';

import 'package:flutter/scheduler.dart';

import 'package:bili_player/bili_player.dart';

/// One aggregation window of Flutter frame timings.
final class FrameWindow {
  const FrameWindow({
    required this.frames,
    required this.slowFrames,
    required this.uiP95,
    required this.rasterP95,
  });

  final int frames, slowFrames;
  final Duration uiP95, rasterP95;

  static const empty = FrameWindow(
    frames: 0,
    slowFrames: 0,
    uiP95: Duration.zero,
    rasterP95: Duration.zero,
  );

  double get slowRatio => frames == 0 ? 0 : slowFrames / frames;
}

/// Accumulates [FrameTiming]s for diagnostics without retaining frames.
///
/// The playback log only needs percentiles and a slow-frame count, so each
/// window keeps two bounded lists of microseconds and drops everything on
/// [takeWindow]. Timings arrive on the platform thread; [onTimings] is the
/// binding callback shape so it can be registered directly.
final class FrameTimingAccumulator {
  FrameTimingAccumulator({
    this.budget = const Duration(microseconds: 16667),
    this.maxSamples = 4096,
  });

  final Duration budget;

  /// Percentiles are computed from at most this many samples per window.
  final int maxSamples;
  final _ui = <int>[];
  final _raster = <int>[];
  int _frames = 0, _slow = 0;

  int get frames => _frames;

  /// Slow means the total frame span exceeded 1.5 budgets; comparing against a
  /// single 16.7 ms budget would flag jitter nobody can see.
  int get _slowThreshold => budget.inMicroseconds * 3 ~/ 2;

  void onTimings(List<FrameTiming> timings) {
    for (final timing in timings) {
      addFrame(
        total: timing.totalSpan,
        build: timing.buildDuration,
        raster: timing.rasterDuration,
      );
    }
  }

  /// Records one frame. The binding feeds this through [onTimings]; unit tests
  /// call it directly because [FrameTiming] cannot be constructed outside the
  /// engine.
  void addFrame({
    required Duration total,
    required Duration build,
    required Duration raster,
  }) {
    _frames++;
    if (total.inMicroseconds > _slowThreshold) _slow++;
    if (_ui.length < maxSamples) _ui.add(build.inMicroseconds);
    if (_raster.length < maxSamples) _raster.add(raster.inMicroseconds);
  }

  FrameWindow takeWindow() {
    if (_frames == 0) return FrameWindow.empty;
    final window = FrameWindow(
      frames: _frames,
      slowFrames: _slow,
      uiP95: Duration(microseconds: _percentile95(_ui)),
      rasterP95: Duration(microseconds: _percentile95(_raster)),
    );
    _frames = 0;
    _slow = 0;
    _ui.clear();
    _raster.clear();
    return window;
  }

  static int _percentile95(List<int> values) {
    if (values.isEmpty) return 0;
    final sorted = List<int>.of(values)..sort();
    final index = (sorted.length * 95 + 99) ~/ 100 - 1;
    return sorted[index.clamp(0, sorted.length - 1)];
  }
}

/// Samples a playing session every [window] and reports one diagnostic line.
///
/// Counters from the native player are cumulative, so each report carries only
/// the drops added during that window. Reporting never influences playback:
/// failures while reading native properties are swallowed.
final class PlaybackJankMonitor {
  PlaybackJankMonitor({
    required this.readSnapshot,
    required this.sourceMatchesAccount,
    required this.hasMedia,
    this.inspectInformation,
    this.record,
    this.window = const Duration(seconds: 10),
    FrameTimingAccumulator? accumulator,
  }) : accumulator = accumulator ?? FrameTimingAccumulator();

  /// Reads the session's current confirmed snapshot. Callbacks keep this
  /// monitor independent from the session implementation.
  final PlaybackSnapshot Function() readSnapshot;
  final bool Function() sourceMatchesAccount;
  final bool Function() hasMedia;

  /// Native measurements for this source generation, or null when the engine
  /// does not implement the optional information source.
  final Future<PlayerPlaybackInformation?> Function()? inspectInformation;

  final void Function(Map<String, Object?> report)? record;
  final Duration window;
  final FrameTimingAccumulator accumulator;

  Timer? _timer;
  bool _attached = false, _reading = false;
  int? _lastGeneration, _lastFrameDrops, _lastDecoderDrops;

  void start() {
    if (_attached) return;
    _attached = true;
    SchedulerBinding.instance.addTimingsCallback(accumulator.onTimings);
    _timer = Timer.periodic(window, (_) => unawaited(_sample()));
  }

  Future<void> stop() async {
    if (!_attached) return;
    _attached = false;
    _timer?.cancel();
    _timer = null;
    SchedulerBinding.instance.removeTimingsCallback(accumulator.onTimings);
    accumulator.takeWindow();
  }

  Future<void> _sample() async {
    if (_reading || !_attached) return;
    final snapshot = readSnapshot();
    if (snapshot.generation != _lastGeneration) {
      // A rebuilt source restarts the native counters.
      _lastGeneration = snapshot.generation;
      _lastFrameDrops = null;
      _lastDecoderDrops = null;
    }
    final playing =
        snapshot.phase == PlaybackPhase.playing &&
        sourceMatchesAccount() &&
        hasMedia();
    if (!playing) {
      accumulator.takeWindow();
      return;
    }
    _reading = true;
    try {
      PlayerPlaybackInformation? native;
      final inspect = inspectInformation;
      if (inspect != null) {
        try {
          native = await inspect().timeout(const Duration(seconds: 2));
        } on Object {
          native = null;
        }
      }
      if (!_attached) return;
      // A source switch during the read invalidates both the window and the
      // native counters; do not attribute old data to the new generation.
      final current = readSnapshot();
      if (current.generation != snapshot.generation ||
          (native != null && native.generation != snapshot.generation)) {
        accumulator.takeWindow();
        return;
      }
      final frames = accumulator.takeWindow();
      final drops = native?.frameDrops;
      final decoderDrops = native?.decoderDrops;
      final addedDrops = _delta(drops, _lastFrameDrops);
      final addedDecoderDrops = _delta(decoderDrops, _lastDecoderDrops);
      _lastFrameDrops = drops ?? _lastFrameDrops;
      _lastDecoderDrops = decoderDrops ?? _lastDecoderDrops;
      _lastGeneration = snapshot.generation;
      if (frames.frames == 0 &&
          (addedDrops ?? 0) == 0 &&
          (addedDecoderDrops ?? 0) == 0 &&
          native == null) {
        return;
      }
      record?.call({
        'event': 'frameWindow',
        'generation': snapshot.generation,
        'phase': snapshot.phase.name,
        'frames': frames.frames,
        'slowFrames': frames.slowFrames,
        'slowRatio': double.parse(frames.slowRatio.toStringAsFixed(3)),
        'uiP95Ms': _ms(frames.uiP95),
        'rasterP95Ms': _ms(frames.rasterP95),
        'dropped': addedDrops,
        'decoderDropped': addedDecoderDrops,
        'totalDropped': ?drops,
        'totalDecoderDropped': ?decoderDrops,
        'avSyncMs': ?_msOrNull(native?.avSyncSeconds),
        'cacheSeconds': ?_seconds(native?.cacheSeconds),
        'rate': snapshot.rate,
      });
    } finally {
      _reading = false;
    }
  }

  static int? _delta(int? current, int? previous) {
    if (current == null || previous == null) return null;
    final delta = current - previous;
    return delta < 0 ? null : delta;
  }

  static double _ms(Duration value) =>
      double.parse((value.inMicroseconds / 1000).toStringAsFixed(2));

  static double? _msOrNull(double? seconds) => seconds == null
      ? null
      : double.parse((seconds * 1000).toStringAsFixed(2));

  static double? _seconds(double? value) =>
      value == null ? null : double.parse(value.toStringAsFixed(2));
}
