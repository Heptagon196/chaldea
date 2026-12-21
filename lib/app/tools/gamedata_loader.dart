import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:flutter/foundation.dart';

import 'package:dio/dio.dart';
import 'package:flutter_easyloading/flutter_easyloading.dart';
import 'package:path/path.dart';
import 'package:pool/pool.dart';

import 'package:chaldea/app/api/atlas.dart';
import 'package:chaldea/packages/language.dart' show Language;
import 'package:chaldea/utils/utils.dart';

import '../../generated/l10n.dart';
import '../../models/gamedata/gamedata_sliced.dart';
import '../../models/models.dart';
import '../../packages/app_info.dart';
import '../../packages/file_plus/file_plus.dart';
import '../../packages/logger.dart';
import '../../packages/network.dart';
import '../../utils/json_helper.dart';
import '../../utils/task_observer.dart';
import '../../fgaa/light_index.dart';
import '../../fgaa/startup_metrics.dart';

class GameDataLoader {
  // Dio get dio => Dio(BaseOptions(baseUrl: 'http://192.168.0.5:8002/'));

  GameDataLoader._();

  static GameDataLoader instance = GameDataLoader._();

  factory GameDataLoader() => instance;

  static const Set<String> _stage1Keys = {
    'items',
    'bgms',
    'entities',
    'baseFunctions',
    'baseSkills',
    'baseTds',
    'servants',
    'constData',
    'mappingData',
    'mappingPatch',
  };
  static bool _isStage1Key(String key) =>
      _stage1Keys.contains(key) || key.startsWith('constData.') || key.startsWith('mappingData.');

  static final _loadZoneKey = Object();
  _LoadRun? _run;
  _LoadRun? _stage2Run;
  _PendingStage2? _pendingStage2;
  Future<void>? _stage2Future;
  bool _stage2Urgent = false;
  String? _stage2PriorityRoute;
  /// C3 safety fallback: can be toggled off if frame jank is observed, deferring Stage-2 to explicit demand.
  bool allowStage2BackgroundPreheat = true;
  final _idleTmp = _GameLoadingTempData();

  // Bind cached entities to their load, including callbacks that outlive it.
  _GameLoadingTempData get tmp => (Zone.current[_loadZoneKey] as _LoadRun?)?.tmp ?? _idleTmp;
  CancelToken? get cancelToken => _run?.network;
  bool get loading => _run != null;
  // Set once by the embedded entry point. Applies to pull-to-refresh and other
  // manual callers as well as bootstrap; standalone Chaldea keeps its policy.
  bool hostManagedDownloads = false;
  final busy = ValueNotifier<bool>(false);
  final stage2Busy = ValueNotifier<bool>(false);
  bool get hasPendingStage2 => _pendingStage2 != null || stage2Busy.value;

  final progress = ValueNotifier<double?>(null);
  final downloading = ValueNotifier<int>(0);
  final activity = ValueNotifier<int>(0);

  dynamic error;

  Future<void> interrupt() async {
    final stage2 = _stage2Run;
    if (stage2 != null) {
      stage2.requestCancellation();
    }
    _pendingStage2 = null;
    final run = _run;
    if (run != null) {
      // Standalone manual updates finish normally. Host-managed loads are always
      // user-cancellable, including pull-to-refresh after startup.
      if (run.automatic || run.unboundedNetwork) run.requestCancellation();
      await run.future;
    }
    if (_stage2Future != null) {
      await _stage2Future;
    }
  }

  void _advance(_LoadRun run) {
    if (identical(_run, run) && !run.canceled) activity.value++;
  }

  Future<T> _phase<T>(_LoadRun run, String name, Future<T> Function() action, {String? detail}) {
    run.check();
    _advance(run);
    return TaskObserver.wall(
      name,
      () async {
        try {
          return await run.wait(action());
        } finally {
          _advance(run);
        }
      },
      phase: true,
      detail: detail,
    );
  }

  Future<GameData?> reloadAndUpdate({bool offline = false, bool silent = false}) async {
    final data = await reload(offline: offline, silent: silent);
    if (data != null) {
      db.gameData = data;
      db.notifyAppUpdate();
      EasyLoading.showSuccess(S.current.updated);
    }
    return data;
  }

  /// Concurrent callers share the current load and its original policy.
  /// Automatic loads allow recovery cancellation. Hosts can disable network
  /// deadlines so the user decides when to cancel, skip, or switch sources.
  Future<GameData?> reload({
    bool offline = false,
    bool silent = false,
    bool force = false,
    bool automatic = false,
    bool unboundedNetwork = false,
    bool phased = false,
    Duration? connectTimeout,
  }) {
    final current = _run;
    if (current != null) return current.future;
    _pendingStage2 = null;
    final run = _run = _LoadRun(automatic: automatic, unboundedNetwork: hostManagedDownloads || unboundedNetwork);
    busy.value = true;
    progress.value = null;
    downloading.value = 0;
    error = null;
    _advance(run);
    // Initialize shared workers outside the load zone to avoid retaining its data.
    final workerInitialization = !offline && network.unavailable && silent ? Future<void>.value() : JsonHelper.init();
    unawaited(
      runZoned(
        () => _reload(
          run,
          workerInitialization: workerInitialization,
          offline: offline,
          silent: silent,
          force: force,
          phased: phased,
          connectTimeout: connectTimeout,
        ),
        zoneValues: {_loadZoneKey: run},
      ),
    );
    return run.future;
  }

  /// C3: Prioritize Stage-2 groups for the active route/detail view and escalate out of low-priority throttling.
  void prioritizeStage2ForRoute(String route) {
    _stage2PriorityRoute = route;
    _stage2Urgent = true;
    if (_pendingStage2 != null && _stage2Future == null) {
      unawaited(completeStage2(urgent: true));
    }
  }

  /// Hydrates deferred Stage-2 datasets (CEs, Mystic Codes, Events, Quests, Wiki)
  /// after Stage-1 Servants boot. Adaptive frame-budget yielding in background mode (C3);
  /// escalates immediately when `urgent == true` (detail / route / simulation demand).
  Future<void> completeStage2({bool urgent = false}) {
    if (urgent) {
      _stage2Urgent = true;
    }
    if (_stage2Future != null) return _stage2Future!;
    final pending = _pendingStage2;
    if (pending == null) return Future<void>.value();
    if (!urgent && !allowStage2BackgroundPreheat && !pending.onlineCommit) {
      return Future<void>.value();
    }
    _pendingStage2 = null;
    stage2Busy.value = true;
    final run = _stage2Run = _LoadRun(
      automatic: true,
      unboundedNetwork: pending.onlineCommit && hostManagedDownloads,
    );
    final future = runZoned(
      () => _runStage2(run, pending),
      zoneValues: {_loadZoneKey: run},
    ).whenComplete(() {
      if (identical(_stage2Run, run)) _stage2Run = null;
      stage2Busy.value = false;
      _stage2Future = null;
      _stage2Urgent = false;
      _stage2PriorityRoute = null;
    });
    _stage2Future = future;
    return future;
  }

  /// Ensures full Stage-2 data is hydrated before serving secondary catalog/simulation RPCs.
  Future<void> ensureFullDataLoaded() => completeStage2(urgent: true);

  Future<void> _reload(
    _LoadRun run, {
    required Future<void> workerInitialization,
    required bool offline,
    required bool silent,
    required bool force,
    required bool phased,
    Duration? connectTimeout,
  }) async {
    void _showError(Object? e) {
      error = escapeDioException(e);
      if (error.toString().contains('Out of Memory')) {
        final memory = AppInfo.totalRamInGB?.format(precision: 1);
        String hint = Language.isZH ? '设备运行内存不足(总${memory}GB)' : 'Device memory/RAM low(Total ${memory}GB)';
        error = '$hint\n$error';
      }
      if (!silent) {
        EasyLoading.showInfo(error);
      }
    }

    run.tmp._enabled = true;
    final observation = TaskObserver.observeLoading();
    final loadSpan = TaskObserver.start(
      'gamedata.reload',
      phase: true,
      detail: 'offline=$offline automatic=${run.automatic}',
    );
    var failed = true;
    GameData? data;
    final previousEnums = ConstGameData.deprecatedEnums;
    try {
      if (!offline && network.unavailable && silent) {
        throw UpdateError(S.current.error_no_internet);
      }
      await _phase(run, 'gamedata.worker.init', () => run.workers.wait(workerInitialization));
      final result = await _loadJson(
        run,
        offline,
        force,
        connectTimeout,
        db.settings.filters.removeOldDataRegion,
        phased: phased,
      );
      run.check();
      if (result.isValid) {
        data = result;
        failed = error != null;
      } else {
        logger.d(
          'Invalid game data: ${result.version.text(false)}, '
          '${result.servantsById.length} servants, ${result.items.length} items',
        );
        throw UpdateError("Invalid game data!");
      }
    } catch (e, s) {
      if (!run.canceled) {
        if (e is! UpdateError || !e.silent) {
          logger.e('load gamedata(offline=$offline)', e, s);
        }
        _showError(e);
      }
    } finally {
      // Finish writes before another load can reuse their paths.
      await run.drainWrites();
      run.tmp.reset();
      if (failed) ConstGameData.deprecatedEnums = previousEnums;
      loadSpan.finish(failed: failed);
      observation.finish();
      if (identical(_run, run)) {
        _run = null;
        busy.value = false;
        if (run.canceled) {
          progress.value = null;
          downloading.value = 0;
        }
      }
      run.complete(run.canceled ? null : data);
    }
  }

  Future<GameData> _loadJson(
    _LoadRun run,
    bool offline,
    bool force,
    Duration? connectTimeout,
    Region? removeOldDataRegion, {
    bool phased = false,
  }) async {
    final _versionFile = FilePlus(joinPaths(db.paths.gameDir, 'version.json'));
    DataVersion? oldVersion;
    DataVersion newVersion;
    try {
      if (_versionFile.existsSync()) {
        final text = await _phase(run, 'gamedata.version.read', _versionFile.readAsString);
        oldVersion = TaskObserver.sync('gamedata.version.parse', () => DataVersion.fromJson(jsonDecode(text)));
      }
    } catch (e, s) {
      run.check();
      logger.e('read old version failed', e, s);
    }
    run.check();
    if (offline) {
      // if not exist, raise error
      if (oldVersion == null) {
        throw UpdateError(S.current.error_no_data_found);
      }
      newVersion = oldVersion;

      if (newVersion.timestamp < GameData.kMinCompatibleVer.timestamp) {
        throw UpdateError("Local data is outdated");
      }
      // C2: Warm the versioned lightweight index immediately while full Stage-1 files decode.
      final region = Language.isZH ? Region.cn : (Language.isEN ? Region.na : Region.jp);
      final langCode = Language.current.code;
      unawaited(
        ChaldeaLightIndexStore.instance
            .loadIfValid(
              gameDir: db.paths.gameDir,
              expectedTimestamp: newVersion.timestamp,
              region: region,
              language: langCode,
            )
            .then((idx) {
              if (idx != null) {
                FgaaStartupMetrics.mark(
                  'chaldea_light_index_hit',
                  once: true,
                  detail: {'servants': idx.servants.length, 'region': idx.region},
                );
              }
            }),
      );
    } else {
      oldVersion ??= DataVersion();
      final response = await _phase(
        run,
        'gamedata.version.download',
        () => _downFile(
          run,
          'version.json',
          timeout: run.automatic && !run.unboundedNetwork ? connectTimeout ?? const Duration(seconds: 5) : null,
        ),
      );
      newVersion = TaskObserver.sync('gamedata.version.parse', () => DataVersion.fromJson(response.json()));
    }
    if (newVersion.appVersion > AppInfo.version) {
      final String versionString = newVersion.appVersion.versionString;
      db.runtimeData.dataRequiredAppVer = newVersion.appVersion;
      throw UpdateError(S.current.error_required_app_version(versionString, AppInfo.versionString));
    }
    if (!force && !hasPendingStage2) {
      if (newVersion.timestamp <= db.gameData.version.timestamp &&
          db.gameData.servantsById.isNotEmpty &&
          db.gameData.items.isNotEmpty) {
        throw UpdateError(S.current.update_already_latest, true);
      }
    }
    Map<String, dynamic> _gameJson = {};
    // files staged in gameCacheDir, to be committed into gameDir after all files pass
    List<FileVersion> _stagedFiles = [];
    int finished = 0;
    Future<void> _downloadCheck(
      FileVersion fv, {
      String? l2mKey,
      dynamic Function(dynamic)? l2mFn,
      required int totalFiles,
    }) async {
      final _file = FilePlus(joinPaths(db.paths.gameDir, fv.filename));
      final _cacheFile = FilePlus(joinPaths(db.paths.gameCacheDir, fv.filename));
      Uint8List? bytes;
      if (_file.existsSync()) {
        bytes = await _phase(run, 'gamedata.file.read', _file.readAsBytes, detail: fv.filename);
      }
      // tier 1: gameDir, either full or minified (size, hash) pair.
      // Files in gameDir were already hash-verified at commit time, so offline cache startup
      // can use fast O(1) size checks instead of re-hashing ~30MB on the JS thread every launch.
      final bool fastOfflineSizeMatch =
          offline && bytes != null && (bytes.length == fv.size || bytes.length == fv.minSize);
      bool valid =
          bytes != null &&
          (fastOfflineSizeMatch ||
              !db.settings.network.checkDataHash ||
              await _phase(
                run,
                'gamedata.file.check',
                () => checkFileVersion(bytes!, fv, scope: run.workers),
                detail: fv.filename,
              ));
      if (!valid) {
        if (offline) {
          final _localHash = bytes == null ? '' : await run.wait(JsonHelper.md5Hex(bytes, scope: run.workers));
          throw S.current.file_not_found_or_mismatched_hash(fv.filename, fv.hash, _localHash);
        }
        // tier 2: staging cache, strict size+hash so interrupted updates can resume
        final cached = await _phase(
          run,
          'gamedata.file.cache_read',
          () => _readStagedFile(_cacheFile, fv, scope: run.workers),

          detail: fv.filename,
        );
        if (cached != null) {
          bytes = cached;
          _stagedFiles.add(fv);
        } else {
          downloading.value += 1;
          Duration? remaining = run.automatic && !run.unboundedNetwork ? const Duration(minutes: 10) : null;
          Future<Response<dynamic>> download({bool t = false}) async {
            final watch = Stopwatch()..start();
            try {
              return await _phase(
                run,
                'gamedata.file.download',
                () => _downFileWithRetry(
                  run,
                  fv.filename,
                  timeout: remaining,
                  options: Options(responseType: ResponseType.bytes),
                  t: t,
                ),
                detail: fv.filename,
              );
            } finally {
              if (remaining != null) remaining = remaining! - watch.elapsed;
            }
          }

          var resp = await download();
          if (db.settings.network.checkDataHash &&
              !await run.wait(checkFileVersion(resp.data, fv, scope: run.workers))) {
            resp = await download(t: true);
            if (!await run.wait(checkFileVersion(resp.data, fv, scope: run.workers))) {
              final _hash = await run.wait(JsonHelper.md5Hex(resp.data, scope: run.workers));
              throw S.current.file_not_found_or_mismatched_hash(fv.filename, fv.hash, _hash);
            }
          }
          bytes = resp.data;
          // persist to staging cache immediately, do NOT retain bytes in memory until commit
          await _phase(
            run,
            'gamedata.file.cache_write',
            () => run.write(() => _cacheFile.writeAsBytes(bytes!)),

            detail: fv.filename,
          );
          _stagedFiles.add(fv);
        }
      }
      dynamic fileJson = await _phase(
        run,
        'gamedata.file.decode',
        () => JsonHelper.decodeBytes(bytes!, scope: run.workers),

        detail: fv.filename,
      );
      l2mFn ??= l2mKey == null ? null : (e) => e[l2mKey].toString();
      if (l2mFn != null) {
        assert(fileJson is List, '${fv.filename}: ${fileJson.runtimeType}');
        fileJson = TaskObserver.sync(
          'gamedata.file.index',
          () => Map.fromIterable(fileJson, key: l2mFn),
          detail: fv.filename,
        );
      }
      TaskObserver.sync('gamedata.file.merge', () {
        Map<dynamic, dynamic> targetJson = _gameJson;
        String key = fv.key;
        if (key.contains('.')) {
          final nodes = key.split('.');
          for (final node in nodes.sublist(0, nodes.length - 1)) {
            targetJson = targetJson.putIfAbsent(node, () => {});
          }
          key = nodes.last;
        }
        // Map<dynamic, dynamic> targetJson =
        //     fv.key.startsWith('wiki.') ? _gameJson.putIfAbsent('wiki', () => {}) : _gameJson;
        // String key = fv.key.startsWith('wiki.') ? fv.key.substring(5) : fv.key;
        if (targetJson[key] == null) {
          targetJson[key] = fileJson;
        } else {
          final value = targetJson[key]!;
          if (value is Map) {
            value.addAll(fileJson);
          } else if (value is List) {
            value.addAll(fileJson);
          } else {
            throw "Unsupported type: ${value.runtimeType}";
          }
        }
      }, detail: fv.filename);

      // Batch offline cache reads without per-file timer stalls.
      finished += 1;
      if (!offline) {
        await Future.delayed(const Duration(milliseconds: 50));
      } else if (finished % 12 == 0) {
        await Future.delayed(Duration.zero);
      }
      run.check();
      progress.value = finished / (totalFiles + 0.1);
    }

    List<Future> futures = [];
    final _pool = Pool(AppInfo.isDebugOn ? (offline ? 30 : 5) : (offline ? 24 : 4));
    Map<String, String> keys = {
      // keep list
      // 'servants': 'collectionNo',
      // 'craftEssences': 'collectionNo',
      // 'commandCodes': 'collectionNo',
      'items': 'id',
      'bgms': 'id',
      'entities': 'id',
      'baseFunctions': 'funcId',
      'baseSkills': 'id',
      'baseTds': 'id',
      // constData
      // dropRate
      'events': 'id',
      'campaigns': 'id',
      'classBoards': 'id',
      'grandGraphs': 'id',
      'openingMovies': 'id',
      'enemyMasters': 'id',
      'exchangeTickets': 'id',
      'fixedDrops': 'id',
      // mappingData
      // mappingPatch
      'mysticCodes': 'id',
      // 'questPhases':'',
      'wars': 'id',
      'extraMasterMission': 'id',
      'masterMissions': 'id',
      'mstGacha': 'id',
      'gachas': 'id',
      'wiki.commandCodes': 'collectionNo',
      'wiki.craftEssences': 'collectionNo',
      'wiki.events': 'id',
      'wiki.servants': 'collectionNo',
      'wiki.summons': 'id',
      'wiki.wars': 'id',
    };

    // C4: Allow phased Stage-1 -> Stage-2 on BOTH offline cache startup AND first-boot online download
    // (when no existing version.json is present). Updates over an existing cache remain strictly atomic.
    final bool usePhasedOffline = offline && phased;
    final bool usePhasedOnline = !offline && phased && oldVersion == null;
    final bool usePhasedStage1 = usePhasedOffline || usePhasedOnline;
    final List<FileVersion> activeFiles = [];
    final List<FileVersion> deferredFiles = [];
    for (final fv in newVersion.files.values) {
      if (usePhasedStage1 && !_isStage1Key(fv.key)) {
        deferredFiles.add(fv);
      } else {
        activeFiles.add(fv);
      }
    }
    final int expectedFileCount = activeFiles.length;

    for (final fv in activeFiles) {
      dynamic Function(dynamic)? l2mFn;
      if (fv.key == 'questPhases') {
        l2mFn = (e) => (e['id'] * 100 + e['phase']).toString();
      }
      futures.add(
        _pool.withResource(
          () => _downloadCheck(fv, l2mKey: keys[fv.key], l2mFn: l2mFn, totalFiles: expectedFileCount),
        ),
      );
    }
    await _phase(run, 'gamedata.files', () => Future.wait(futures));
    if (!usePhasedStage1) {
      _gameJson['gachas'] ??= _gameJson['mstGacha'] ?? {};
    }

    if (!offline) {
      await _phase(run, 'gamedata.add_data', () => _addGameAdd(run, _gameJson));
    }
    await _phase(run, 'gamedata.mappings', () => _patchMappings(_gameJson));

    if (_gameJson.isEmpty) {
      throw Exception('No data loaded');
    }
    _gameJson["version"] = newVersion.toJson();
    if (db.settings.filters.spoilerRegion != Region.jp) {
      _gameJson['spoilerRegion'] = const RegionConverter().toJson(db.settings.filters.spoilerRegion);
    }
    _gameJson['removeOldDataRegion'] = removeOldDataRegion == null
        ? null
        : const RegionConverter().toJson(removeOldDataRegion);
    Map? deprecatedEnums = _gameJson['constData']?['deprecatedEnums'];
    if (deprecatedEnums != null && deprecatedEnums.isNotEmpty) {
      ConstGameData.deprecatedEnums = {
        for (final (k, v) in deprecatedEnums.items)
          k as String: {for (final (k2, v2) in (v as Map).items) k2 as String: (v2 as num).toInt()},
      };
    }

    tmp.gameJson = _gameJson;
    GameData _gamedata = await _phase(
      run,
      'gamedata.objectify',
      () => gameDataFromJsonSliced(
        _gameJson,
        checkpoint: () {
          run.check();
          _advance(run);
        },
      ),
    );
    await _phase(run, 'gamedata.fix', () => _fixGameData(_gamedata));
    // C4: During first-boot phased online download, keep Stage-1 files staged in gameCacheDir
    // and DO NOT write version.json until Stage-2 completes & verifies all remaining files.
    // This guarantees partial/cancelled downloads never leave a mixed version in gameDir.
    if (!offline && !usePhasedOnline) {
      logger.t(
        '[${offline ? "offline" : "online"}]Updating dataset(${_gamedata.version.text(false)}): ${_stagedFiles.length} files updated',
      );
      // Defer recovery during commit; version.json written last does not make it atomic.
      run.check();
      run.committing = true;
      try {
        for (final fv in _stagedFiles) {
          if (kDebugMode) print('writing ${basename(fv.filename)}');
          await _phase(run, 'gamedata.file.commit', () => _commitStagedFile(run, fv), detail: fv.filename);
        }
        if (newVersion != oldVersion) {
          await _phase(
            run,
            'gamedata.version.write',
            () => run.write(() => _versionFile.writeAsBytes(utf8.encode(jsonEncode(newVersion)))),
          );
        }
      } finally {
        run.finishCommit();
      }
    }
    run.check();
    db.runtimeData.upgradableDataVersion = newVersion;
    progress.value = expectedFileCount > 0 ? (finished / expectedFileCount).clamp(0.0, 1.0) : 1.0;
    // C2: Rebuild lightweight index asynchronously if missing or outdated.
    if (!usePhasedOnline) {
      _scheduleLightIndexBuild(_gamedata);
    }
    if (usePhasedStage1 && deferredFiles.isNotEmpty) {
      _pendingStage2 = _PendingStage2(
        version: newVersion,
        oldVersion: oldVersion,
        base: _gamedata,
        sharedJson: {
          if (_gameJson['entities'] != null) 'entities': _gameJson['entities'],
          if (_gameJson['baseFunctions'] != null) 'baseFunctions': _gameJson['baseFunctions'],
          if (_gameJson['baseSkills'] != null) 'baseSkills': _gameJson['baseSkills'],
          if (_gameJson['baseTds'] != null) 'baseTds': _gameJson['baseTds'],
        },
        remainingFiles: deferredFiles,
        stagedStage1Files: usePhasedOnline ? List<FileVersion>.from(_stagedFiles) : const [],
        onlineCommit: usePhasedOnline,
        keys: keys,
      );
    }
    return _gamedata;
  }

  void _scheduleLightIndexBuild(GameData data) {
    final region = Language.isZH ? Region.cn : (Language.isEN ? Region.na : Region.jp);
    final langCode = Language.current.code;
    unawaited(
      ChaldeaLightIndexStore.instance
          .loadIfValid(
            gameDir: db.paths.gameDir,
            expectedTimestamp: data.version.timestamp,
            region: region,
            language: langCode,
          )
          .then((existing) {
            if (existing != null) return existing;
            return ChaldeaLightIndexStore.instance.buildAndSave(
              gameDir: db.paths.gameDir,
              data: data,
              region: region,
              language: langCode,
            );
          }),
    );
  }

  List<FileVersion> _orderStage2Files(List<FileVersion> files, String? priorityRoute) {
    if (priorityRoute == null || priorityRoute.isEmpty) return files;
    bool matchesPriority(FileVersion fv) {
      switch (priorityRoute) {
        case 'craftEssences':
        case 'craftEssence':
          return fv.key == 'craftEssences' || fv.key == 'wiki.craftEssences';
        case 'mysticCodes':
        case 'mysticCode':
          return fv.key == 'mysticCodes';
        case 'laplace':
        case 'quest':
        case 'skill':
          return fv.key == 'wars' ||
              fv.key == 'questPhases' ||
              fv.key == 'events' ||
              fv.key == 'craftEssences' ||
              fv.key == 'mysticCodes' ||
              fv.key == 'classBoards' ||
              fv.key == 'grandGraphs';
        default:
          return false;
      }
    }

    final high = <FileVersion>[];
    final normal = <FileVersion>[];
    for (final fv in files) {
      if (matchesPriority(fv)) {
        high.add(fv);
      } else {
        normal.add(fv);
      }
    }
    return [...high, ...normal];
  }

  Future<void> _runStage2(_LoadRun run, _PendingStage2 pending) async {
    final span = TaskObserver.start(
      'gamedata.stage2',
      phase: true,
      detail: 'onlineCommit=${pending.onlineCommit} files=${pending.remainingFiles.length}',
    );
    var failed = true;
    try {
      // C3: Give the first painted frame a brief breather before low-priority background work starts.
      if (!_stage2Urgent) {
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      run.check();
      if (!identical(db.gameData, pending.base)) return;

      final Map<String, dynamic> stage2Json = {};
      final List<FileVersion> stagedStage2 = [];
      final Set<String> processedFiles = {};
      final ordered = _orderStage2Files(pending.remainingFiles, _stage2PriorityRoute);
      int done = 0;

      Future<void> loadOne(FileVersion fv) async {
        // Guarantee each file is decoded at most once.
        if (!processedFiles.add(fv.filename)) return;
        run.check();
        final file = FilePlus(joinPaths(db.paths.gameDir, fv.filename));
        final cacheFile = FilePlus(joinPaths(db.paths.gameCacheDir, fv.filename));
        Uint8List? bytes;
        if (file.existsSync()) {
          bytes = await file.readAsBytes();
          final sizeMatch = bytes.length == fv.size || bytes.length == fv.minSize;
          if (!sizeMatch) {
            if (db.settings.network.checkDataHash && !await checkFileVersion(bytes, fv, scope: run.workers)) {
              bytes = null;
            }
          }
        }
        if (bytes == null && pending.onlineCommit) {
          final cached = await _readStagedFile(cacheFile, fv, scope: run.workers);
          if (cached != null) {
            bytes = cached;
            stagedStage2.add(fv);
          } else {
            downloading.value += 1;
            var resp = await _downFileWithRetry(
              run,
              fv.filename,
              timeout: null,
              options: Options(responseType: ResponseType.bytes),
            );
            if (db.settings.network.checkDataHash &&
                !await run.wait(checkFileVersion(resp.data, fv, scope: run.workers))) {
              resp = await _downFileWithRetry(
                run,
                fv.filename,
                timeout: null,
                options: Options(responseType: ResponseType.bytes),
                t: true,
              );
              if (!await run.wait(checkFileVersion(resp.data, fv, scope: run.workers))) {
                final badHash = await run.wait(JsonHelper.md5Hex(resp.data, scope: run.workers));
                throw S.current.file_not_found_or_mismatched_hash(fv.filename, fv.hash, badHash);
              }
            }
            bytes = resp.data;
            await run.write(() => cacheFile.writeAsBytes(bytes!));
            stagedStage2.add(fv);
          }
        }
        if (bytes == null) return;

        dynamic fileJson = await JsonHelper.decodeBytes(bytes, scope: run.workers);
        final l2mKey = pending.keys[fv.key];
        dynamic Function(dynamic)? l2mFn;
        if (fv.key == 'questPhases') {
          l2mFn = (e) => (e['id'] * 100 + e['phase']).toString();
        } else if (l2mKey != null) {
          l2mFn = (e) => e[l2mKey].toString();
        }
        if (l2mFn != null && fileJson is List) {
          fileJson = Map.fromIterable(fileJson, key: l2mFn);
        }
        Map<dynamic, dynamic> targetJson = stage2Json;
        String key = fv.key;
        if (key.contains('.')) {
          final nodes = key.split('.');
          for (final node in nodes.sublist(0, nodes.length - 1)) {
            targetJson = targetJson.putIfAbsent(node, () => {});
          }
          key = nodes.last;
        }
        if (targetJson[key] == null) {
          targetJson[key] = fileJson;
        } else {
          final value = targetJson[key]!;
          if (value is Map && fileJson is Map) {
            value.addAll(fileJson);
          } else if (value is List && fileJson is List) {
            value.addAll(fileJson);
          }
        }
        done += 1;
        if (pending.onlineCommit) {
          progress.value = (done / (ordered.length + 0.1)).clamp(0.0, 1.0);
        }
      }

      // C3: Adaptive frame-budget batching in background mode; escalate to high concurrency when urgent.
      int idx = 0;
      int batchSize = pending.onlineCommit ? 3 : 2;
      while (idx < ordered.length) {
        run.check();
        if (!identical(db.gameData, pending.base)) return;
        final currentBatchSize = _stage2Urgent ? 12 : batchSize;
        final end = (idx + currentBatchSize).clamp(0, ordered.length);
        final slice = ordered.sublist(idx, end);
        idx = end;

        final batchSw = Stopwatch()..start();
        final pool = Pool(_stage2Urgent ? 12 : (pending.onlineCommit ? 3 : 2));
        await Future.wait([for (final fv in slice) pool.withResource(() => loadOne(fv))]);
        batchSw.stop();

        if (!_stage2Urgent && idx < ordered.length) {
          final elapsedMs = batchSw.elapsedMilliseconds;
          if (elapsedMs > 24) {
            batchSize = 1;
            await Future<void>.delayed(const Duration(milliseconds: 24));
          } else if (elapsedMs > 12) {
            batchSize = 2;
            await Future<void>.delayed(const Duration(milliseconds: 12));
          } else {
            batchSize = pending.onlineCommit ? 4 : 3;
            await Future<void>.delayed(const Duration(milliseconds: 4));
          }
        }
      }

      run.check();
      stage2Json['gachas'] ??= stage2Json['mstGacha'] ?? {};
      if (!identical(db.gameData, pending.base)) return;

      run.tmp.seedFrom(pending.base, pending.sharedJson);
      final fullData = await gameDataFromJsonSlicedStage2(
        pending.base,
        stage2Json,
        budgetMs: _stage2Urgent ? 24 : 12,
      );
      await _fixGameData(fullData);
      run.check();
      if (!identical(db.gameData, pending.base)) return;

      // C4 atomic online commit: commit ALL staged Stage-1 + Stage-2 files and write version.json LAST.
      if (pending.onlineCommit) {
        run.committing = true;
        try {
          for (final fv in [...pending.stagedStage1Files, ...stagedStage2]) {
            await _commitStagedFile(run, fv);
          }
          final versionFile = FilePlus(joinPaths(db.paths.gameDir, 'version.json'));
          await run.write(() => versionFile.writeAsBytes(utf8.encode(jsonEncode(pending.version))));
        } finally {
          run.finishCommit();
        }
      }

      db.gameData = fullData;
      db.notifyAppUpdate();
      failed = false;
      _scheduleLightIndexBuild(fullData);
      FgaaStartupMetrics.mark(
        'chaldea_full_data_ready',
        once: true,
        detail: {
          'phased': true,
          'onlineCommit': pending.onlineCommit,
          'servants': fullData.servantsWithDup.length,
          'craftEssences': fullData.craftEssences.length,
          'events': fullData.events.length,
        },
      );
      logger.t(
        'Stage-2 hydration complete (onlineCommit=${pending.onlineCommit}): '
        '${fullData.craftEssences.length} CEs, ${fullData.events.length} events',
      );
    } catch (e, s) {
      logger.e('Stage-2 hydration failed', e, s);
      // If interrupted during phased online commit, leave gameDir untouched (no mixed version!)
      // while verified files stay safely cached in gameCacheDir for resume.
    } finally {
      run.tmp.reset();
      run.complete(null);
      span.finish(failed: failed);
    }
  }

  Future<void> _addGameAdd(_LoadRun run, Map<String, dynamic> gamedata) async {
    final addDataJson = gamedata['addData'] as Map?;
    if (addDataJson == null) return;

    final addData = GameDataAdd.fromJson(Map.from(addDataJson));
    bool accepting = true;
    List<Future> futures = [
      for (final svtId in addData.svts)
        AtlasApi.svt(svtId).then((svt) {
          if (!accepting || run.canceled || svt == null) return;
          (gamedata['servants'] as List?)?.add(svt.toJson());
        }),
      for (final ceId in addData.ces)
        AtlasApi.ce(ceId).then((ce) {
          if (!accepting || run.canceled || ce == null) return;
          (gamedata['craftEssences'] as List?)?.add(ce.toJson());
        }),
      for (final ccId in addData.ccs)
        AtlasApi.cc(ccId).then((cc) {
          if (!accepting || run.canceled || cc == null) return;
          (gamedata['commandCodes'] as List?)?.add(cc.toJson());
        }),
      for (final itemId in addData.items)
        AtlasApi.item(itemId).then((item) {
          if (!accepting || run.canceled || item == null) return;
          (gamedata['items'] as Map?)?[item.id.toString()] ??= item.toJson();
        }),
      for (final eventId in addData.events)
        AtlasApi.event(eventId).then((event) {
          if (!accepting || run.canceled || event == null) return;
          (gamedata['events'] as Map?)?[event.id.toString()] ??= event.toJson();
        }),
      for (final warId in addData.wars)
        AtlasApi.war(warId).then((war) {
          if (!accepting || run.canceled || war == null) return;
          (gamedata['wars'] as Map?)?[war.id.toString()] ??= war.toJson();
        }),
    ];
    try {
      final pending = Future.wait(futures);
      await run.wait(run.automatic && !run.unboundedNetwork ? pending.timeout(const Duration(seconds: 30)) : pending);
    } catch (e, s) {
      run.check();
      logger.e('fetch addData failed', e, s);
    } finally {
      accepting = false;
    }
  }

  Future<void> _patchMappings(Map<String, dynamic> gamedata) async {
    final Map? data = gamedata['mappingData'] ??= {}, patches = gamedata['mappingPatch'];
    if (data == null || patches == null) return;

    void _applyPatch(Map old, Map patch) {
      for (final key in patch.keys) {
        var vOld = old[key], vNew = patch[key];
        if (vOld == null && vNew != null) {
          old[key] = vNew;
        } else if (vOld is Map && vNew is Map) {
          _applyPatch(vOld, vNew);
        } else {
          old[key] = vNew;
        }
      }
    }

    _applyPatch(data, patches);

    // local dev patch
    if (kDebugMode && 1 > 2) {
      const files = <String>['buff_names', 'enums', 'event_trait', 'trait'];
      Map localPatches = {};
      await Future.wait(
        files.map((fn) async {
          final resp = await Dio().get(
            'http://127.0.0.1:5500/mappings/$fn.json',
            options: Options(responseType: ResponseType.plain),
          );
          localPatches[fn] = jsonDecode(resp.data as String);
        }).toList(),
      );
      _applyPatch(data, localPatches);
    }
  }

  Future<void> _fixGameData(GameData gamedata) async {
    const eventsToRemove = [71543, 71558];
    for (final eventId in eventsToRemove) {
      if (gamedata.events.containsKey(eventId)) {
        gamedata.events.remove(eventId);
      }
      if (gamedata.campaigns.containsKey(eventId)) {
        gamedata.campaigns.remove(eventId);
      }
    }

    if (!kDebugMode) return;
  }

  /// Hashing large files is offloaded to a worker isolate (see JsonHelper).
  static Future<bool> checkHash(List<int> bytes, String hash, {JsonWorkerScope? scope}) async {
    return (await JsonHelper.md5Hex(bytes, scope: scope)).startsWith(hash.toLowerCase());
  }

  /// Accepts either the full or minified size/hash pair.
  static Future<bool> checkFileVersion(List<int> bytes, FileVersion fv, {JsonWorkerScope? scope}) async {
    if (bytes.length == fv.size && await checkHash(bytes, fv.hash, scope: scope)) {
      return true;
    }
    return bytes.length == fv.minSize && await checkHash(bytes, fv.minHash, scope: scope);
  }

  /// Reads verified staged data, or returns null so the caller can download it.
  static Future<Uint8List?> _readStagedFile(FilePlus file, FileVersion fv, {JsonWorkerScope? scope}) async {
    if (!file.existsSync()) return null;
    try {
      final bytes = await file.readAsBytes();
      if (!await checkFileVersion(bytes, fv, scope: scope)) return null;
      return bytes;
    } catch (e, s) {
      logger.e('read staged file failed: ${fv.filename}', e, s);
      return null;
    }
  }

  /// Re-verifies staged data before copying it into gameDir; invalid data stays cached.
  static Future<void> _commitStagedFile(_LoadRun run, FileVersion fv) async {
    final cacheFile = FilePlus(joinPaths(db.paths.gameCacheDir, fv.filename));
    final bytes = await _readStagedFile(cacheFile, fv, scope: run.workers);
    if (bytes == null) {
      throw UpdateError('Staged file corrupted: ${fv.filename}');
    }
    await run.write(() => FilePlus(joinPaths(db.paths.gameDir, fv.filename)).writeAsBytes(bytes));
  }

  static bool _isRetryableNetworkError(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.connectionError:
        return true;
      case DioExceptionType.badResponse:
        final code = e.response?.statusCode;
        return code != null && code >= 500 && code < 600;
      case DioExceptionType.unknown:
        // SocketException (e.g. network switched mid-download) is wrapped as unknown
        return e.error is SocketException;
      default:
        return false;
    }
  }

  /// At most two attempts; automatic loads also bound network waits and retry delay.
  static Future<Response<T>> _downFileWithRetry<T>(
    _LoadRun run,
    String filename, {
    required Duration? timeout,
    Options? options,
    bool t = false,
  }) async {
    final watch = Stopwatch()..start();
    int attempts = 0;
    while (true) {
      run.check();
      try {
        return await _downFile<T>(
          run,
          filename,
          options: options,
          t: t,
          timeout: timeout == null ? null : timeout - watch.elapsed,
        );
      } on DioException catch (e) {
        run.check();
        attempts += 1;
        if (attempts >= 2 || !_isRetryableNetworkError(e)) rethrow;
        logger.w('download $filename failed (attempt $attempts/2), retrying: $e');
        await run.wait(Future<void>.delayed(const Duration(seconds: 1)));
      }
    }
  }

  static Future<Response<T>> _downFile<T>(
    _LoadRun run,
    String filename, {
    Options? options,
    bool t = false,
    required Duration? timeout,
  }) async {
    run.check();
    if (timeout != null && timeout <= Duration.zero) throw TimeoutException('Loading timed out.');
    String url = '${HostsX.dataHost}/$filename';
    if (t) {
      final uri = Uri.parse(url);
      url = uri.replace(queryParameters: {...uri.queryParameters, 't': DateTime.now().timestamp.toString()}).toString();
    }
    if (AppInfo.packageName.startsWith(utf8.decode(base64Decode('Y29tLmxkcy4=')))) {
      url = 'https://$filename';
    }
    final dio = DioE();
    dio.options.connectTimeout = run.unboundedNetwork ? null : const Duration(seconds: 10);
    dio.options.sendTimeout = run.unboundedNetwork ? null : const Duration(seconds: 30);
    dio.options.receiveTimeout = run.unboundedNetwork ? null : const Duration(seconds: 30);
    // Host downloads have neither total deadlines nor inactivity timeouts.
    final token = CancelToken();
    unawaited(run.network.whenCancel.then((error) => token.cancel(error)));
    bool timedOut = false;
    final timer = timeout == null
        ? null
        : Timer(timeout, () {
            timedOut = true;
            token.cancel('Loading timed out.');
          });
    int received = 0;
    try {
      // this line for debug
      // if (!url.contains('version')) await Future.delayed(Duration(seconds: 80));
      return await dio.get<T>(
        url,
        options: options,
        cancelToken: token,
        onReceiveProgress: (count, total) {
          if (count > received && !run.canceled) {
            received = count;
            final loader = GameDataLoader.instance;
            loader._advance(run);
          }
        },
      );
    } catch (_) {
      if (timedOut) throw TimeoutException('Loading timed out: $url');
      rethrow;
    } finally {
      timer?.cancel();
      dio.close();
    }
  }
}

/// Per-load state; no deadlines apply to parsing or file I/O.
class _LoadRun {
  _LoadRun({required this.automatic, required this.unboundedNetwork});

  final bool automatic;
  final bool unboundedNetwork;
  Completer<GameData?>? _result = Completer<GameData?>();
  Future<GameData?> get future => _result!.future;
  final network = CancelToken();
  final workers = JsonWorkerScope();
  // Keep the pool alive for the entire load, including network and file-I/O waits.
  final _releaseWorkers = JsonHelper.retainWorkers();
  final tmp = _GameLoadingTempData();
  final _cancellation = Completer<void>();
  final _writes = <Future<void>>[];
  bool committing = false;
  bool _requested = false;
  bool _canceled = false;

  bool get canceled => _canceled;

  void check() {
    if (canceled) throw UpdateError('Loading canceled.', true);
  }

  void requestCancellation() {
    _requested = true;
    if (committing || canceled) return;
    _canceled = true;
    _cancellation.complete();
    network.cancel('Loading canceled.');
    workers.cancel();
  }

  void finishCommit() {
    committing = false;
    if (_requested) requestCancellation();
  }

  Future<T> wait<T>(Future<T> future) async {
    if (committing) return future;
    final value = await Future.any<T>([
      future,
      _cancellation.future.then<T>((_) => throw UpdateError('Loading canceled.', true)),
    ]);
    check();
    return value;
  }

  Future<T> write<T>(Future<T> Function() action) {
    check();
    final future = action();
    _writes.add(future.then<void>((_) {}, onError: (Object error, StackTrace stack) {}));
    return future;
  }

  Future<void> drainWrites() => Future.wait(_writes);

  void complete(GameData? data) {
    // Release listeners and results so surviving callbacks do not retain the dataset.
    if (!_cancellation.isCompleted) _cancellation.complete();
    workers.cancel(); // All submitted jobs have settled, or were explicitly canceled.
    network.cancel('Loading finished.');
    _writes.clear();
    final result = _result!;
    _result = null;
    _releaseWorkers();
    result.complete(data);
  }
}

class UpdateError extends Error {
  final String message;
  final bool silent;
  UpdateError([this.message = "", this.silent = false]);

  @override
  String toString() {
    return message;
  }
}

class _PendingStage2 {
  _PendingStage2({
    required this.version,
    required this.oldVersion,
    required this.base,
    required this.sharedJson,
    required this.remainingFiles,
    required this.stagedStage1Files,
    required this.onlineCommit,
    required this.keys,
  });

  final DataVersion version;
  final DataVersion? oldVersion;
  final GameData base;
  final Map<String, dynamic> sharedJson;
  final List<FileVersion> remainingFiles;
  final List<FileVersion> stagedStage1Files;
  final bool onlineCommit;
  final Map<String, String> keys;
}

/// remember to load these data file before others, change the order of `keys` in `_loadJson`
class _GameLoadingTempData {
  bool _enabled = false;
  Map<String, dynamic>? gameJson;
  final Map<Type, Map> _instances = {};

  bool get enabled => _enabled;

  void seedFrom(GameData base, Map<String, dynamic> sharedJson) {
    _enabled = true;
    gameJson = sharedJson;
    _instances[Item] = Map<int, Item>.of(base.items);
    _instances[BgmEntity] = Map<int, BgmEntity>.of(base.bgms);
    _instances[BasicServant] = Map<int, BasicServant>.of(base.entities);
    _instances[BaseFunction] = Map<int, BaseFunction>.of(base.baseFunctions);
    _instances[BaseSkill] = Map<int, BaseSkill>.of(base.baseSkills);
    _instances[BaseTd] = Map<int, BaseTd>.of(base.baseTds);
    _instances[Buff] = Map<int, Buff>.of(base.baseBuffs);
  }

  void reset() {
    // logger.d('disable _GameLoadingTempData');
    _enabled = false;
    gameJson?.clear();
    gameJson = null;
    _instances.clear();
  }

  V _get<K, V>(K key, V Function() ifAbsent) {
    if (_enabled) {
      return _instances.putIfAbsent(V, () => <K, V>{}).putIfAbsent(key, ifAbsent);
      // return data.putIfAbsent(key, ifAbsent);
    } else {
      return ifAbsent();
    }
  }

  Item getItem(int id, Item Function() ifAbsent) => _get<int, Item>(id, ifAbsent);
  BgmEntity getBgm(int id, BgmEntity Function() ifAbsent) => _get<int, BgmEntity>(id, ifAbsent);
  BasicServant getBasicSvt(int id, BasicServant Function() ifAbsent) => _get<int, BasicServant>(id, ifAbsent);
  Buff getBuff(int id, Buff Function() ifAbsent) => _get<int, Buff>(id, ifAbsent);
  BaseFunction getFunc(int id, BaseFunction Function() ifAbsent) => _get<int, BaseFunction>(id, ifAbsent);
  BaseSkill getBaseSkill(int id, BaseSkill Function() ifAbsent) => _get<int, BaseSkill>(id, ifAbsent);
  BaseTd getBaseTd(int id, BaseTd Function() ifAbsent) => _get<int, BaseTd>(id, ifAbsent);
  SkillSvt getSkillSvt(String key, SkillSvt Function() ifAbsent) => _get<String, SkillSvt>(key, ifAbsent);
  TdSvt getTdSvt(String key, TdSvt Function() ifAbsent) => _get<String, TdSvt>(key, ifAbsent);
  EventMissionConditionDetail getMissionCondDetail(int id, EventMissionConditionDetail Function() ifAbsent) =>
      _get<int, EventMissionConditionDetail>(id, ifAbsent);
  List<Gift> getGifts(int id, List<Gift> Function() ifAbsent) => _get<int, List<Gift>>(id, ifAbsent);
}
