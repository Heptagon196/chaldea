import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import '../models/db.dart';
import 'logger.dart';

class _NetworkStat {
  List<ConnectivityResult>? _connectivity;
  List<ConnectivityResult>? get connectivity => _connectivity;
  final Completer<void> _initialized = Completer<void>();

  /// Resolves once the initial connectivity probe completes (non-blocking for C1 embedded startup).
  Future<void> get ready => _initialized.future;
  bool get hasProbed => _initialized.isCompleted;

  bool get available =>
      db.settings.network.forceOnline ||
      (kIsWeb
          ? (_connectivity == null ||
              _connectivity!.isEmpty ||
              _connectivity!.any((e) => e != ConnectivityResult.none))
          : (_connectivity != null && _connectivity!.any((e) => e != ConnectivityResult.none)));

  bool get unavailable => !available;

  StreamSubscription<List<ConnectivityResult>>? _subscription;

  Future<void> init() async {
    try {
      await check();
      _subscription?.cancel();
      _subscription = Connectivity().onConnectivityChanged.asBroadcastStream().listen((result) {
        _connectivity = result.toList();
      });
    } finally {
      if (!_initialized.isCompleted) {
        _initialized.complete();
      }
    }
  }

  void dispose() {
    _subscription?.cancel();
  }

  Future<List<ConnectivityResult>> check() async {
    try {
      return _connectivity = await Connectivity().checkConnectivity();
    } catch (e, s) {
      logger.e('check network connectivity failed', e, s);
      return [];
    }
  }
}

final network = _NetworkStat();

bool get hasNetwork => network.available;
