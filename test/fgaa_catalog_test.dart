import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/fgaa/catalog.dart';

void main() {
  final rows = [
    {'id': 406000, 'collectionNo': 106, 'name': '弓从者', 'originalName': 'Archer', 'aliases': ['archer'], 'rarity': 5, 'classId': 2},
    {'id': 100100, 'collectionNo': 1, 'name': '剑从者', 'originalName': 'Saber', 'aliases': <String>[], 'rarity': 4, 'classId': 1},
  ];
  test('catalog searches localized/original names and pages by stable entity ID', () {
    final result = filterHostCatalog(rows, {'kind': 'servant', 'limit': 1});
    expect(result['total'], 2);
    expect((result['entries'] as List).single['id'], 100100);
    expect(result['nextOffset'], 1);
    expect(filterHostCatalog(rows, {'kind': 'servant', 'search': 'ARCHER'})['total'], 1);
    expect(filterHostCatalog(rows, {'kind': 'servant', 'search': '弓'})['total'], 1);
    expect(filterHostCatalog(rows, {'kind': 'servant', 'filters': {'rarity': 4}})['total'], 1);
    expect((result['facets'] as Map)['classId'], [1, 2]);
  });
  test('unresolved entity IDs are reported rather than replaced by collection numbers', () {
    final result = filterHostCatalog(rows, {'kind': 'servant', 'ids': [106, 406000, 99999999]});
    expect(result['missingIds'], [106, 99999999]);
    expect((result['entries'] as List).single['id'], 406000);
  });
  test('invalid filters, unbounded queries and malformed IDs fail explicitly', () {
    for (final patch in [
      {'limit': 101}, {'offset': -1}, {'ids': ['406000']},
      {'filters': {'unrecognized': 1}}, {'filters': {'classId': true}},
    ]) {
      expect(() => filterHostCatalog(rows, {'kind': 'servant', ...patch}), throwsFormatException);
    }
  });
}
