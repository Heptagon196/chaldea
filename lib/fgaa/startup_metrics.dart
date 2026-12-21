import '../utils/task_observer.dart';

typedef HostStartupMetricSink = void Function(
  String phase, {
  String? bootId,
  required double chaldeaElapsedMs,
  double? durationMs,
  Map<String, Object?>? detail,
});

/// Correlated startup timing helper for the embedded FGAA Chaldea module.
/// Reuses TaskObserver and buffers early milestones until the host sends its bootId.
class FgaaStartupMetrics {
  FgaaStartupMetrics._();

  static final Stopwatch _clock = Stopwatch()..start();
  static final Set<String> _oncePhases = <String>{};
  static final List<_BufferedMetric> _pending = <_BufferedMetric>[];
  static const int _maxPending = 64;

  static String? _bootId;
  static HostStartupMetricSink? _sink;

  static void attachSink(HostStartupMetricSink sink) {
    _sink = sink;
    _flushIfReady();
  }

  static void setBootId(String bootId) {
    if (bootId.isEmpty) return;
    _bootId = bootId;
    _flushIfReady();
  }

  static void mark(
    String phase, {
    double? durationMs,
    Map<String, Object?>? detail,
    bool once = false,
  }) {
    if (once && !_oncePhases.add(phase)) return;
    final elapsedUs = _clock.elapsedMicroseconds;
    final elapsedMs = (elapsedUs / 1000.0);
    TaskObserver.record(
      'fgaa.startup.$phase',
      TaskTimingKind.wall,
      durationMs != null ? (durationMs * 1000).round() : elapsedUs,
      detail: detail == null ? null : detail.toString(),
    );
    final item = _BufferedMetric(
      phase: phase,
      chaldeaElapsedMs: double.parse(elapsedMs.toStringAsFixed(2)),
      durationMs: durationMs == null ? null : double.parse(durationMs.toStringAsFixed(2)),
      detail: detail,
    );
    if (_sink != null && _bootId != null) {
      _emit(item);
    } else if (_pending.length < _maxPending) {
      _pending.add(item);
    }
  }

  static void _flushIfReady() {
    if (_sink == null || _bootId == null || _pending.isEmpty) return;
    final items = List<_BufferedMetric>.from(_pending);
    _pending.clear();
    for (final item in items) {
      _emit(item);
    }
  }

  static void _emit(_BufferedMetric item) {
    _sink?.call(
      item.phase,
      bootId: _bootId,
      chaldeaElapsedMs: item.chaldeaElapsedMs,
      durationMs: item.durationMs,
      detail: item.detail,
    );
  }
}

class _BufferedMetric {
  final String phase;
  final double chaldeaElapsedMs;
  final double? durationMs;
  final Map<String, Object?>? detail;

  const _BufferedMetric({
    required this.phase,
    required this.chaldeaElapsedMs,
    this.durationMs,
    this.detail,
  });
}
