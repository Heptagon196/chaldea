import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/fgaa/catalog.dart';
import 'package:chaldea/models/db.dart';
import '../../../test_init.dart';

void main() async {
  await initiateForTest();
  test('host catalog projects real loaded entities, IDs, translations and quest phases', () {
    for (final kind in hostCatalogKinds) {
      final result = queryHostCatalog(db.gameData, {'kind': kind, 'region': 'cn', 'limit': 3});
      expect(result['dataVersion'], db.gameData.version.timestamp);
      expect(result['total'], greaterThan(0));
      expect((result['entries'] as List).length, lessThanOrEqualTo(3));
    }
    final servant = queryHostCatalog(db.gameData, {'kind': 'servant', 'region': 'cn', 'ids': [406000]});
    final row = (servant['entries'] as List).single;
    expect(row['id'], db.gameData.servantsById[406000]!.id);
    expect(row['collectionNo'], db.gameData.servantsById[406000]!.collectionNo);
    expect(row['name'], db.gameData.servantsById[406000]!.lName.cn);
    expect(row['id'], isNot(row['collectionNo']));
    final svt = db.gameData.servantsById[406000]!;
    expect((row['skillChoices'] as List).map((e) => e['id']),
      svt.groupedActiveSkills.values.expand((v) => v).map((e) => e.id));
    expect((row['npChoices'] as List).map((e) => e['id']),
      svt.groupedNoblePhantasms.values.expand((v) => v).map((e) => e.id));
    final ce = queryHostCatalog(db.gameData, {'kind': 'craftEssence', 'region': 'na', 'ids': [9400340]});
    expect((ce['entries'] as List).single['id'], 9400340);
    final quest = queryHostCatalog(db.gameData, {'kind': 'quest', 'region': 'cn', 'ids': [93050101]});
    expect((quest['entries'] as List).single['phases'], contains(3));
    expect(quest['missingIds'], isEmpty);
  });
}
