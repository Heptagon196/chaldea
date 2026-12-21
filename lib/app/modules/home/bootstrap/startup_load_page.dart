import 'dart:async';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart';

import 'package:chaldea/app/tools/gamedata_loader.dart';
import 'package:chaldea/fgaa/appearance.dart';
import 'package:chaldea/fgaa/startup_metrics.dart';
import 'package:chaldea/generated/l10n.dart';
import 'package:chaldea/models/models.dart';
import 'package:chaldea/packages/file_plus/file_plus.dart';
import 'package:chaldea/packages/logger.dart';
import 'package:chaldea/packages/network.dart';
import 'package:chaldea/utils/extension.dart';
import 'package:chaldea/utils/img_util.dart';
import 'package:chaldea/utils/task_observer.dart';
import 'package:chaldea/utils/utils.dart' show joinPaths;
import 'package:chaldea/widgets/widgets.dart';

class StartupLoadingPage extends StatefulWidget {
  final bool hostStartup;
  final VoidCallback onSuccess;
  final VoidCallback onFailed;
  StartupLoadingPage({super.key, required this.onSuccess, required this.onFailed, this.hostStartup = false});

  @override
  State<StartupLoadingPage> createState() => _StartupLoadingPageState();
}

class _StartupLoadingPageState extends State<StartupLoadingPage> with WidgetsBindingObserver {
  final _loader = GameDataLoader.instance;
  String? hint;
  DateTime startTime = DateTime.now();
  DateTime _lastActivity = DateTime.now();
  Timer? _watchdog;
  bool _foreground = true;
  bool _stalled = false;
  bool _recovering = false;
  bool _finished = false;
  bool _paused = false;
  bool _showUpdatingHint = false;
  bool _backgroundUpdateScheduled = false;
  int _generation = 0;

  bool onlineUpdate =
      network.available &&
      !kDebugMode &&
      db.settings.network.autoUpdateData &&
      (db.settings.network.updateDataBeforeStart || kIsWeb);
  bool needBackgroundUpdate = !kIsWeb && db.settings.network.autoUpdateData;

  bool _hasLocalCache() {
    try {
      return FilePlus(joinPaths(db.paths.gameDir, 'version.json')).existsSync();
    } catch (_) {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    if (widget.hostStartup) {
      final hasCache = _hasLocalCache();
      if (hasCache && !db.settings.network.updateDataBeforeStart) {
        // Cache-first startup: load immediately from IndexedDB/local disk, then check updates silently in background.
        onlineUpdate = false;
        needBackgroundUpdate = db.settings.network.autoUpdateData;
      } else {
        // First launch without cache (or user explicitly opted into pre-start updates):
        // ALWAYS attempt online download instead of gating on flaky WebView connectivity probes.
        onlineUpdate = true;
        needBackgroundUpdate = false;
      }
      logger.t('hostStartup init: hasCache=$hasCache onlineUpdate=$onlineUpdate bgUpdate=$needBackgroundUpdate');
    }
    WidgetsBinding.instance.addObserver(this);
    _foreground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    _loader.activity.addListener(_activityChanged);
    _loader.progress.addListener(_activityChanged);
    _loader.downloading.addListener(_activityChanged);
    if (widget.hostStartup) {
      hostDataActionHandler = _handleHostDataAction;
    }
    _watchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _finished || _paused || !_foreground || _recovering) return;
      final stalled = DateTime.now().difference(_lastActivity) >= const Duration(seconds: 60);
      if (stalled && !_stalled) {
        TaskObserver.record(
          'bootstrap.no_progress',
          TaskTimingKind.wall,
          DateTime.now().difference(_lastActivity).inMicroseconds,
        );
      }
      final updating =
          onlineUpdate && _loader.downloading.value > 0 && DateTime.now().difference(startTime).inSeconds > 30;
      if (_stalled != stalled || _showUpdatingHint != updating) {
        setState(() {
          _stalled = stalled;
          _showUpdatingHint = updating;
        });
      }
    });
    _updateData();
  }

  void _activityChanged() {
    _lastActivity = DateTime.now();
    if (mounted && _stalled) setState(() => _stalled = false);
    if (widget.hostStartup && !_finished && !_paused) {
      final isDownloading = _loader.downloading.value > 0 || onlineUpdate;
      final phase = isDownloading ? 'downloading' : 'checking';
      final detail = hint ?? (isDownloading ? '正在下载 Chaldea 数据…' : '正在载入本地缓存数据…');
      hostReportDataState?.call(
        phase,
        progress: _loader.progress.value,
        detail: detail,
        mirror: db.settings.network.proxy.data,
      );
    }
  }

  void _handleHostDataAction(String action, {bool? mirror}) {
    if (!mounted || _finished) return;
    if (action == 'skip') {
      unawaited(_recover(offline: true));
    } else if (action == 'refresh') {
      unawaited(_recover(offline: false));
    } else if (action == 'cancel') {
      unawaited(_pause());
    } else if (action == 'setMirror' && mirror != null) {
      db.settings.network.proxy.data = mirror;
      unawaited(db.saveSettings().then((_) {
        if (mounted) return _recover(offline: false);
      }));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _activityChanged();
  }

  @override
  void dispose() {
    if (hostDataActionHandler == _handleHostDataAction) {
      hostDataActionHandler = null;
    }
    _generation++;
    _watchdog?.cancel();
    _loader.activity.removeListener(_activityChanged);
    _loader.progress.removeListener(_activityChanged);
    _loader.downloading.removeListener(_activityChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool _current(int generation) => mounted && generation == _generation;

  Future<void> _recover({required bool offline}) async {
    if (_recovering || _finished) return;
    _generation++; // Invalidate the old caller before its cancellation completes.
    setState(() {
      _recovering = true;
      _paused = false;
      _stalled = false;
      hint = null;
      needBackgroundUpdate = false;
    });
    try {
      await _loader.interrupt();
      if (!mounted) return;
      setState(() => _recovering = false);
      await _updateData(offline: offline);
    } finally {
      if (mounted && _recovering) setState(() => _recovering = false);
    }
  }

  Future<void> _pause() async {
    if (_recovering || _finished) return;
    _generation++;
    setState(() { _recovering = true; _paused = true; });
    try {
      await _loader.interrupt();
    } finally {
      if (mounted) setState(() => _recovering = false);
    }
  }

  Future<void> _chooseSource() async {
    await _pause();
    if (!mounted) return;
    final source = await showDialog<bool>(context: context, builder: (context) => SimpleDialog(
      title: Text(S.current.download_source),
      children: [
        for (final mirror in [false, true]) SimpleDialogOption(
          onPressed: () => Navigator.of(context).pop(mirror),
          child: Text(mirror ? HostsX.data.cn : HostsX.data.global),
        ),
      ],
    ));
    if (source == null || !mounted) return;
    final previous = db.settings.network.proxy.data;
    try {
      db.settings.network.proxy.data = source;
      await db.saveSettings(rethrowErrors: true);
      if (mounted) await _recover(offline: false);
    } catch (_) {
      db.settings.network.proxy.data = previous;
      if (mounted) setState(() { hint = S.current.error; });
    }
  }

  Future<void> _updateData({bool? offline}) async {
    final generation = ++_generation;
    final loadOffline = offline ?? !onlineUpdate;
    onlineUpdate = !loadOffline;
    _lastActivity = startTime = DateTime.now();
    _showUpdatingHint = false;
    if (widget.hostStartup) {
      hostReportDataState?.call(
        loadOffline ? 'checking' : 'downloading',
        progress: _loader.progress.value,
        detail: loadOffline ? '正在载入本地缓存数据…' : '正在连接并下载 Chaldea 数据…',
        mirror: db.settings.network.proxy.data,
      );
    }
    final span = TaskObserver.start('bootstrap.ready', phase: true, detail: 'online=$onlineUpdate');
    var ready = false;
    try {
      GameData? data = await _loader.reload(
        offline: loadOffline,
        silent: true,
        automatic: true,
        unboundedNetwork: widget.hostStartup && !loadOffline,
        // C4: Enable phased Stage-1 -> Stage-2 on both offline cache startup AND first-boot online download.
        phased: widget.hostStartup,
        connectTimeout: loadOffline || widget.hostStartup ? null : const Duration(seconds: 5),
      );
      if (!_current(generation)) return;
      // If cache-first auto-startup failed (corrupted or incomplete cache) and user did NOT explicitly skip, self-heal online.
      if (loadOffline && offline == null && data == null) {
        onlineUpdate = true;
        needBackgroundUpdate = false;
        if (widget.hostStartup) {
          hostReportDataState?.call(
            'downloading',
            progress: _loader.progress.value,
            detail: '本地缓存不完整，正在重新下载 Chaldea 数据…',
            mirror: db.settings.network.proxy.data,
          );
        }
        data = await _loader.reload(
          offline: false,
          silent: true,
          automatic: true,
          unboundedNetwork: widget.hostStartup,
        );
        if (!_current(generation)) return;
      }
      if (!loadOffline && data == null) {
        hint = 'Loading local data...';
        needBackgroundUpdate = false;
        setState(() {});
        data = await TaskObserver.wall(
          'bootstrap.offline_fallback',
          () => _loader.reload(offline: true, silent: true, automatic: true),
          phase: true,
        );
        if (!_current(generation)) return;
      }
      _finished = true;
      _watchdog?.cancel();
      if (data != null) {
        db.gameData = data;
        ready = true;
        span.finish();
        if (widget.hostStartup) {
          FgaaStartupMetrics.mark(
            'chaldea_index_ready',
            once: true,
            detail: {
              'offline': loadOffline,
              'servants': data.servantsWithDup.length,
              'stage2Pending': _loader.hasPendingStage2,
            },
          );
          if (!_loader.hasPendingStage2) {
            FgaaStartupMetrics.mark(
              'chaldea_full_data_ready',
              once: true,
              detail: {'phased': false, 'servants': data.servantsWithDup.length},
            );
          }
          hostReportDataState?.call(
            offline == true ? 'offline' : 'ready',
            progress: 1.0,
            mirror: db.settings.network.proxy.data,
          );
        }
        widget.onSuccess.call();
        if (_loader.hasPendingStage2) {
          // C3: Defer Stage-2 hydration until after the first visible list frame paints.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            unawaited(_loader.completeStage2());
          });
        }
        if (needBackgroundUpdate && !_backgroundUpdateScheduled && (kReleaseMode || widget.hostStartup)) {
          _backgroundUpdateScheduled = true;
          unawaited(() async {
            // Wait for non-blocking C1 connectivity probe (bounded) before deciding whether to check online.
            if (!network.hasProbed) {
              await network.ready.timeout(const Duration(seconds: 2), onTimeout: () {});
            }
            if (!network.available) return;
            await _loader.ensureFullDataLoaded();
            await Future<void>.delayed(const Duration(seconds: 3));
            if (!_loader.loading) {
              await TaskObserver.wall(
                'bootstrap.background_update',
                () => _loader.reload(silent: true, automatic: true),
                phase: true,
              );
            }
          }());
        }
      } else {
        if (widget.hostStartup) {
          hostReportDataState?.call(
            'error',
            detail: _loader.error?.toString() ?? hint ?? S.current.database_not_downloaded_warning,
            mirror: db.settings.network.proxy.data,
          );
        }
        widget.onFailed.call();
      }
    } finally {
      span.finish(failed: !ready);
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget img = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ImageUtil.getChaldeaBackground(context),
    );
    final showRecovery = !_finished && (widget.hostStartup || _stalled || _recovering);
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (showRecovery)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  hint ?? (_paused ? S.current.download_cancelled : S.current.downloading),
                  textAlign: TextAlign.center,
                ),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 12,
                  children: [
                    if (widget.hostStartup) TextButton(
                      onPressed: _recovering || _paused ? null : _pause,
                      child: Text(S.current.cancel),
                    ),
                    if (widget.hostStartup) TextButton(
                      onPressed: _recovering ? null : _chooseSource,
                      child: Text(S.current.download_source),
                    ),
                    TextButton(
                      onPressed: _recovering ? null : () => _recover(offline: false),
                      child: Text(S.current.refresh),
                    ),
                    TextButton(
                      onPressed: _recovering ? null : () => _recover(offline: true),
                      child: Text(S.current.skip),
                    ),
                  ],
                ),
              ],
            ),
          )
        else
          ValueListenableBuilder<int>(
            valueListenable: _loader.downloading,
            builder: (context, value, child) {
              final showHint = hint != null || _showUpdatingHint;
              return Text(showHint ? (hint ?? 'Updating') : '  ', textAlign: TextAlign.center);
            },
          ),
        Expanded(child: Center(child: img)),
        const SizedBox(height: 12),
        const SizedBox(height: 8),
        ValueListenableBuilder<double?>(
          valueListenable: _loader.progress,
          builder: (context, value, child) => _AnimatedProgressIndicator(value: value ?? 0, imageSize: 48),
        ),
        SizedBox(height: widget.hostStartup ? 112 : 48),
      ],
    );
  }
}

class _AnimatedProgressIndicator extends StatefulWidget {
  final double value;
  final double imageSize;

  const _AnimatedProgressIndicator({required this.value, this.imageSize = 32.0});

  @override
  State<_AnimatedProgressIndicator> createState() => _AnimatedProgressIndicatorState();
}

class _AnimatedProgressIndicatorState extends State<_AnimatedProgressIndicator> with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _animation;
  final charaId = Random().nextInt(12) + 1;

  @override
  void initState() {
    super.initState();

    _controller = AnimationController(duration: const Duration(milliseconds: 1000), vsync: this)..repeat(reverse: true);

    _animation = Tween<double>(
      begin: -0.2,
      end: 0.2,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: widget.imageSize + 4,
      child: LayoutBuilder(
        builder: (context, constraints) {
          return Stack(
            alignment: Alignment.bottomCenter,
            clipBehavior: Clip.none,
            children: [
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: LinearProgressIndicator(
                  value: widget.value,
                  color: Theme.of(context).primaryColorLight,
                  backgroundColor: Colors.transparent,
                ),
              ),
              AnimatedPositioned(
                left: (constraints.maxWidth * widget.value - widget.imageSize / 2).clamp2(
                  0,
                  constraints.maxWidth - widget.imageSize,
                ),
                bottom: -widget.imageSize * 0.3,
                duration: const Duration(milliseconds: 50),
                child: AnimatedBuilder(
                  animation: _animation,
                  builder: (context, child) {
                    return Transform.rotate(angle: _animation.value, alignment: Alignment(0, 0.67), child: child);
                  },
                  child: _buildCacheImage(
                    url: "https://fes.fate-go.jp/2025/assets/img/chara/chara_$charaId.png",
                    width: widget.imageSize,
                    height: widget.imageSize,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

Widget _buildCacheImage({required String url, double? width, double? height}) {
  return CachedImage(
    imageUrl: url,
    cachedOption: CachedImageOption(
      cacheCheck: (_) => true,
      placeholder: (context, url) => const SizedBox.shrink(),
      errorWidget: (context, url, error) => const SizedBox.shrink(),
    ),
    width: width,
    height: height,
  );
}
