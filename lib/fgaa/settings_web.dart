import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import '../models/db.dart';
import '../app/tools/gamedata_loader.dart';
import 'settings.dart';
import 'appearance.dart';
import 'catalog.dart';
import 'simulation_host.dart';
import '../app/tools/icon_cache_manager.dart';

/// Only the same-origin embedding parent can read/update the public settings subset.
void installHostSettingsBridge() {
  Future<void> pending = Future.value();
  final simulation = HostSimulationHost(gameData: () => db.gameData, assetUrl: AtlasIconLoader.i.proxyAssetUrl);
  hostOpenDrawer = () {
    web.window.parent?.postMessage(
      jsonEncode({'type': 'fgaa.chaldea.openDrawer', 'version': 1}).toJS,
      web.window.location.origin.toJS,
    );
  };
  hostReportRoute = (String route) {
    web.window.parent?.postMessage(
      jsonEncode({'type': 'fgaa.chaldea.route', 'version': 1, 'route': route}).toJS,
      web.window.location.origin.toJS,
    );
  };
  hostReportDataState = (String phase, {double? progress, String detail = '', bool? mirror}) {
    web.window.parent?.postMessage(
      jsonEncode({
        'type': 'fgaa.chaldea.data.state',
        'version': 1,
        'phase': phase,
        if (progress != null) 'progress': progress,
        if (detail.isNotEmpty) 'detail': detail,
        if (mirror != null) 'mirror': mirror,
      }).toJS,
      web.window.location.origin.toJS,
    );
  };
  web.window.addEventListener(
    'message',
    ((web.MessageEvent event) {
      if (event.source != web.window.parent || event.origin != web.window.location.origin) return;
      final data = event.data.dartify();
      if (data is! String || data.length > 1048576) return;
      dynamic request;
      try {
        request = jsonDecode(data);
      } catch (_) {
        return;
      }
      if (request is Map<String, dynamic> && request['type'] == 'fgaa.chaldea.simulation' && request['version'] == 1) {
        void reply(Map<String, dynamic> payload) => web.window.parent?.postMessage(jsonEncode({
          'type':'fgaa.chaldea.simulation.result','version':1,'id':request['id'],...payload,
        }).toJS, web.window.location.origin.toJS);
        simulation.request(request).then((value) => reply({'result':value}), onError: (Object error, StackTrace _) {
          reply({'error':hostSimulationErrorCode(error)});
        });
        return;
      }
      if (data.length > 16384) return;
      if (request is Map<String, dynamic> && request['type'] == 'fgaa.chaldea.catalog' &&
          request['version'] == 1 && request['id'] is String && (request['id'] as String).length <= 80) {
        Map<String, dynamic>? result;
        String? error;
        try {
          final query = request['query'];
          if (query is! Map<String, dynamic>) throw const FormatException();
          result = queryHostCatalog(db.gameData, query, assetUrl: AtlasIconLoader.i.proxyAssetUrl);
        } on StateError {
          error = 'data_unavailable';
        } on FormatException {
          error = 'invalid_query';
        } catch (_) {
          error = 'catalog_failed';
        }
        web.window.parent?.postMessage(jsonEncode({
          'type': 'fgaa.chaldea.catalog.result', 'version': 1, 'id': request['id'],
          if (error != null) 'error': error,
          if (result != null) 'result': result,
        }).toJS, web.window.location.origin.toJS);
        return;
      }
      if (request is Map<String, dynamic> && request['type'] == 'fgaa.chaldea.appearance' && request['version'] == 1) {
        try {
          final next = HostAppearance.fromJson(request);
          if (next != hostAppearance.value) {
            hostAppearance.value = next;
          }
        } catch (_) {}
        return;
      }
      if (request is Map<String, dynamic> && request['type'] == 'fgaa.chaldea.navigate' && request['version'] == 1) {
        final route = request['route'];
        if (route is String && route.isNotEmpty) {
          hostRequestedRoute.value = route;
        }
        return;
      }
      if (request is Map<String, dynamic> && request['type'] == 'fgaa.chaldea.data.action' && request['version'] == 1) {
        final action = request['action'];
        if (action is String && action.isNotEmpty) {
          final mirror = request['mirror'] is bool ? request['mirror'] as bool : null;
          final handler = hostDataActionHandler;
          if (handler != null) {
            handler(action, mirror: mirror);
          } else if (action == 'refresh') {
            GameDataLoader.instance.reloadAndUpdate();
          } else if (action == 'cancel' || action == 'skip') {
            GameDataLoader.instance.interrupt();
          } else if (action == 'setMirror' && mirror != null) {
            db.settings.network.proxy.data = mirror;
            db.saveSettings();
            GameDataLoader.instance.reloadAndUpdate();
          }
        }
        return;
      }
      if (request is! Map ||
          request['type'] != 'fgaa.chaldea.settings' ||
          request['version'] != 1 ||
          request['id'] is! String ||
          (request['id'] as String).length > 80)
        return;
      pending = pending.then((_) async {
        String? error;
        try {
          if (request['operation'] == 'patch') {
            if (request['values'] is! Map<String, dynamic>) throw const FormatException();
            final before = readHostSettings(db.settings);
            patchHostSettings(db.settings, request['values']);
            try {
              await db.saveSettings(rethrowErrors: true);
            } catch (_) {
              patchHostSettings(db.settings, before);
              rethrow;
            }
            db.notifySettings();
            db.notifyAppUpdate();
          } else if (request['operation'] != 'read') {
            throw const FormatException();
          }
        } catch (_) {
          error = 'settings_failed';
        }
        web.window.parent?.postMessage(
          jsonEncode({
            'type': 'fgaa.chaldea.settings.result',
            'version': 1,
            'id': request['id'],
            if (error != null) 'error': error,
            if (error == null) 'values': readHostSettings(db.settings),
          }).toJS,
          web.window.location.origin.toJS,
        );
      });
    }).toJS,
  );
  web.window.parent?.postMessage(
    jsonEncode({'type': 'fgaa.chaldea.ready', 'version': 1}).toJS,
    web.window.location.origin.toJS,
  );
}
