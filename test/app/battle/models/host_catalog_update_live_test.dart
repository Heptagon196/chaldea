import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/app/tools/gamedata_loader.dart';
import 'package:chaldea/fgaa/catalog.dart';
import 'package:chaldea/models/db.dart';
import '../../../test_init.dart';

// Opt-in integration check against a real source, in a disposable APP_PATH.
// Never run against a player's app directory or the pinned offline fixtures.
void main() async {
  const enabled = bool.fromEnvironment('FGAA_LIVE_DATA_UPDATE');
  if (!enabled) {
    test('real dataset update (opt-in)', () {}, skip: 'Requires FGAA_LIVE_DATA_UPDATE and an isolated APP_PATH');
    return;
  }
  const appPath = String.fromEnvironment('APP_PATH');
  if (!appPath.replaceAll('\\', '/').endsWith('/chaldea-update-verification')) {
    throw StateError('Live update requires its isolated test directory');
  }
  await initiateForTest();
  test('real dataset update keeps catalog IDs stable without rewriting the source file', () async {
    final configuration = File('$appPath/configuration.fga');
    final original = await configuration.readAsString();
    final source = jsonDecode(original) as Map<String, dynamic>;
    final queries = <String, List<int>>{
      'servant': [406000, 999999998],
      'craftEssence': [9312620, 999999997],
      'item': [6516, 999999999],
      'mysticCode': [20],
      'quest': [93050101],
    };
    Map<String, dynamic> readCatalogs() => {
      for (final entry in queries.entries)
        entry.key: queryHostCatalog(db.gameData, {
          'kind': entry.key, 'region': 'jp', 'ids': entry.value,
        }),
    };
    final before = readCatalogs();
    final oldVersion = db.gameData.version.timestamp;
    db.settings.network.forceOnline = true;
    db.settings.network.proxy.data = true;
    db.settings.network.checkDataHash = true;
    final loader = GameDataLoader.instance..hostManagedDownloads = true;
    final updated = await loader.reload(silent: true);
    expect(updated, isNotNull, reason: '${loader.error}');
    expect(updated!.version.timestamp, greaterThan(oldVersion),
        reason: 'An unchanged version is not evidence of an update');
    db.gameData = updated;
    final after = readCatalogs();
    for (final kind in queries.keys) {
      expect((after[kind]['entries'] as List).map((e) => e['id']),
          (before[kind]['entries'] as List).map((e) => e['id']));
      expect(after[kind]['missingIds'], before[kind]['missingIds']);
      expect(after[kind]['dataVersion'], updated.version.timestamp);
    }
    expect(await configuration.readAsString(), original);
    expect(jsonDecode(await configuration.readAsString()), source);
    Map<String, dynamic> summarize(Map<String, dynamic> catalogs) => {
      for (final entry in catalogs.entries) entry.key: {
        'dataVersion': entry.value['dataVersion'],
        'ids': (entry.value['entries'] as List).map((e) => e['id']).toList(),
        'missingIds': entry.value['missingIds'],
      },
    };
    print('REAL_DATA_UPDATE=${jsonEncode({
      'before': oldVersion, 'after': updated.version.timestamp,
      'catalogsBefore': summarize(before), 'catalogsAfter': summarize(after),
      'configurationUnchanged': true,
    })}');
  }, timeout: Timeout.none);
}
