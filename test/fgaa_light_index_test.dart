import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/fgaa/catalog.dart';
import 'package:chaldea/fgaa/light_index.dart';

void main() {
  List<Map<String, dynamic>> sampleServants() => [
        {
          'id': 100100,
          'collectionNo': 2,
          'name': '阿尔托莉雅·潘德拉贡',
          'originalName': 'アルトリア・ペンドラゴン',
          'translated': true,
          'aliases': ['阿尔托莉雅·潘德拉贡', 'Altria Pendragon', '呆毛王'],
          'icon': 'https://example.invalid/s100100.png',
          'rarity': 5,
          'cost': 16,
          'classId': 1,
          'classIcon': 'https://example.invalid/c1.png',
          'transformId': 0,
        },
        {
          'id': 105600,
          'collectionNo': 380,
          'name': '美杜莎',
          'originalName': 'メドゥーサ',
          'translated': true,
          'aliases': ['美杜莎', 'Medusa', '剑R姐'],
          'icon': 'https://example.invalid/s105600.png',
          'rarity': 5,
          'cost': 16,
          'classId': 1,
          'classIcon': 'https://example.invalid/c1.png',
          'transformId': 0,
        },
        {
          'id': 400100,
          'collectionNo': 23,
          'name': '美杜莎',
          'originalName': 'メドゥーサ',
          'translated': true,
          'aliases': ['美杜莎', 'Medusa', 'R姐'],
          'icon': 'https://example.invalid/s400100.png',
          'rarity': 3,
          'cost': 7,
          'classId': 4,
          'classIcon': 'https://example.invalid/c4.png',
          'transformId': 0,
        },
      ];

  List<Map<String, dynamic>> sampleItems() => [
        {
          'id': 6501,
          'name': '英雄之证',
          'originalName': '英雄の証',
          'translated': true,
          'aliases': ['英雄之证', 'Proof of Hero'],
          'icon': 'https://example.invalid/i6501.png',
          'rarity': 1,
          'category': 'bronze',
        },
      ];

  ChaldeaLightIndex makeIndex({
    int timestamp = 1760000000,
    String region = 'cn',
    String language = 'zh_CN',
  }) {
    final svts = sampleServants();
    final items = sampleItems();
    return ChaldeaLightIndex(
      schemaVersion: ChaldeaLightIndex.currentSchemaVersion,
      dataTimestamp: timestamp,
      region: region,
      language: language,
      servants: svts,
      items: items,
      checksum: ChaldeaLightIndex.computeChecksum(svts, items),
    );
  }

  test('validates schema, version, region, language, and checksum; rejects corrupt payloads', () {
    final idx = makeIndex();
    final raw = jsonEncode(idx.toJson());

    final parsed = ChaldeaLightIndex.tryParseValidated(
      raw,
      expectedTimestamp: 1760000000,
      expectedRegion: 'cn',
      expectedLanguage: 'zh_CN',
    );
    expect(parsed, isNotNull);
    expect(parsed!.servants.length, 3);
    expect(parsed.items.length, 1);

    // Version mismatch -> null (forces index rebuild without touching full data)
    expect(
      ChaldeaLightIndex.tryParseValidated(
        raw,
        expectedTimestamp: 1760000001,
        expectedRegion: 'cn',
        expectedLanguage: 'zh_CN',
      ),
      isNull,
    );

    // Region / language switch -> null
    expect(
      ChaldeaLightIndex.tryParseValidated(
        raw,
        expectedTimestamp: 1760000000,
        expectedRegion: 'jp',
        expectedLanguage: 'zh_CN',
      ),
      isNull,
    );
    expect(
      ChaldeaLightIndex.tryParseValidated(
        raw,
        expectedTimestamp: 1760000000,
        expectedRegion: 'cn',
        expectedLanguage: 'en_US',
      ),
      isNull,
    );

    // Corrupt payload / tampered entry -> checksum mismatch -> null
    final tampered = Map<String, dynamic>.from(idx.toJson());
    (tampered['servants'] as List)[0]['name'] = 'TAMPERED';
    expect(
      ChaldeaLightIndex.tryParseValidated(
        jsonEncode(tampered),
        expectedTimestamp: 1760000000,
        expectedRegion: 'cn',
        expectedLanguage: 'zh_CN',
      ),
      isNull,
    );
    expect(
      ChaldeaLightIndex.tryParseValidated(
        '{not valid json',
        expectedTimestamp: 1760000000,
        expectedRegion: 'cn',
        expectedLanguage: 'zh_CN',
      ),
      isNull,
    );
  });

  test('preserves same-name forms by distinct entity IDs and matches aliases', () {
    final idx = makeIndex();
    final medusaMatches = idx.searchServants('美杜莎');
    expect(medusaMatches.map((r) => r['id']).toList(), [105600, 400100]);

    final aliasMatches = idx.searchServants('呆毛王');
    expect(aliasMatches.map((r) => r['id']).toList(), [100100]);

    final idMatches = idx.searchServants('400100');
    expect(idMatches.map((r) => r['id']).toList(), [400100]);
  });

  test('matches queryHostCatalog output for basic list queries and rejects detail/secondary queries', () {
    final idx = makeIndex();
    final request = {
      'kind': 'servant',
      'region': 'cn',
      'search': 'Medusa',
      'filters': {'classId': 1},
      'limit': 10,
      'offset': 0,
    };
    final lightResult = idx.tryQueryBasicCatalog(request, assetUrl: (u) => 'proxy:$u');
    expect(lightResult, isNotNull);

    final proxiedExpectedRows = [
      for (final r in sampleServants())
        {...r, 'icon': 'proxy:${r['icon']}', 'classIcon': 'proxy:${r['classIcon']}'},
    ];
    final expected = {
      ...filterHostCatalog(proxiedExpectedRows, request),
      'kind': 'servant',
      'region': 'cn',
      'dataVersion': 1760000000,
    };
    expect(lightResult, expected);

    // Detail queries (with ids) MUST return null so caller hydrates full GameData.
    expect(
      idx.tryQueryBasicCatalog({'kind': 'servant', 'region': 'cn', 'ids': [105600]}),
      isNull,
    );
    // Secondary kinds (craftEssence / mysticCode / quest / skill) MUST return null.
    for (final kind in ['craftEssence', 'mysticCode', 'quest', 'skill']) {
      expect(idx.tryQueryBasicCatalog({'kind': kind, 'region': 'cn'}), isNull);
    }
    // Mismatched region MUST return null.
    expect(idx.tryQueryBasicCatalog({'kind': 'servant', 'region': 'jp'}), isNull);
  });
}
