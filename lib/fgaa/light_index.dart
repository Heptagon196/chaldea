import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/gamedata/gamedata.dart';
import '../packages/file_plus/file_plus.dart';
import '../packages/logger.dart';
import '../utils/utils.dart' show joinPaths;
import 'catalog.dart';

/// Versioned, checksum-verified lightweight catalog index for fast Chaldea startup search & list queries (C2).
/// Never used for battle simulation or detail views (those always hydrate full `GameData`).
class ChaldeaLightIndex {
  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final int dataTimestamp;
  final String region;
  final String language;
  final List<Map<String, dynamic>> servants;
  final List<Map<String, dynamic>> items;
  final String checksum;

  const ChaldeaLightIndex({
    required this.schemaVersion,
    required this.dataTimestamp,
    required this.region,
    required this.language,
    required this.servants,
    required this.items,
    required this.checksum,
  });

  static String computeChecksum(List<Map<String, dynamic>> servants, List<Map<String, dynamic>> items) {
    final canonical = jsonEncode({'servants': servants, 'items': items});
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  static Map<String, dynamic> _projectServant(Servant s, Region region) => {
        'id': s.id,
        'collectionNo': s.collectionNo,
        'name': s.lName.of(region),
        'originalName': s.name,
        'translated': s.lName.maybeOf(region) != null,
        'aliases': s.lName.all.whereType<String>().toSet().toList(),
        'icon': s.icon,
        'rarity': s.rarity,
        'cost': s.cost,
        'classId': s.classId,
        'classIcon': s.clsIcon,
        'transformId': s.script?.transformInfo?.saveTransform ?? 0,
      };

  static Map<String, dynamic> _projectItem(Item item, Region region) => {
        'id': item.id,
        'name': item.lName.of(region),
        'originalName': item.name,
        'translated': item.lName.maybeOf(region) != null,
        'aliases': item.lName.all.whereType<String>().toSet().toList(),
        'icon': item.icon,
        'rarity': item.rarity,
        'category': item.category.name,
      };

  factory ChaldeaLightIndex.buildSync(
    GameData data, {
    required Region region,
    required String language,
  }) {
    final servants = [for (final s in data.servantsById.values) _projectServant(s, region)];
    final items = [for (final i in data.items.values) _projectItem(i, region)];
    return ChaldeaLightIndex(
      schemaVersion: currentSchemaVersion,
      dataTimestamp: data.version.timestamp,
      region: region.name,
      language: language,
      servants: servants,
      items: items,
      checksum: computeChecksum(servants, items),
    );
  }

  /// Chunked async builder that yields between slices so background index updates never drop UI frames.
  static Future<ChaldeaLightIndex> buildChunked(
    GameData data, {
    required Region region,
    required String language,
    int chunkSize = 64,
  }) async {
    final servants = <Map<String, dynamic>>[];
    int count = 0;
    for (final s in data.servantsById.values) {
      servants.add(_projectServant(s, region));
      count++;
      if (count % chunkSize == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    final items = <Map<String, dynamic>>[];
    for (final i in data.items.values) {
      items.add(_projectItem(i, region));
      count++;
      if (count % chunkSize == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    return ChaldeaLightIndex(
      schemaVersion: currentSchemaVersion,
      dataTimestamp: data.version.timestamp,
      region: region.name,
      language: language,
      servants: servants,
      items: items,
      checksum: computeChecksum(servants, items),
    );
  }

  Map<String, dynamic> toJson() => {
        'schemaVersion': schemaVersion,
        'dataTimestamp': dataTimestamp,
        'region': region,
        'language': language,
        'checksum': checksum,
        'servants': servants,
        'items': items,
      };

  static ChaldeaLightIndex? tryParseValidated(
    String raw, {
    required int expectedTimestamp,
    required String expectedRegion,
    required String expectedLanguage,
  }) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['schemaVersion'] != currentSchemaVersion) return null;
      if (decoded['dataTimestamp'] != expectedTimestamp) return null;
      if (decoded['region'] != expectedRegion) return null;
      if (decoded['language'] != expectedLanguage) return null;
      final savedChecksum = decoded['checksum'];
      if (savedChecksum is! String || savedChecksum.isEmpty) return null;
      final rawServants = decoded['servants'];
      final rawItems = decoded['items'];
      if (rawServants is! List || rawItems is! List) return null;
      final servants = [
        for (final row in rawServants)
          if (row is Map) Map<String, dynamic>.from(row) else throw const FormatException(),
      ];
      final items = [
        for (final row in rawItems)
          if (row is Map) Map<String, dynamic>.from(row) else throw const FormatException(),
      ];
      final actualChecksum = computeChecksum(servants, items);
      if (actualChecksum != savedChecksum) return null;
      return ChaldeaLightIndex(
        schemaVersion: currentSchemaVersion,
        dataTimestamp: expectedTimestamp,
        region: expectedRegion,
        language: expectedLanguage,
        servants: servants,
        items: items,
        checksum: savedChecksum,
      );
    } catch (_) {
      return null;
    }
  }

  /// Fast local search across ID, collectionNo, localized name, original name, and all aliases.
  List<Map<String, dynamic>> searchServants(String keyword) {
    final trimmed = keyword.trim().toLowerCase();
    if (trimmed.isEmpty) return List<Map<String, dynamic>>.unmodifiable(servants);
    return [
      for (final row in servants)
        if (_matchesRow(row, trimmed)) row,
    ];
  }

  static bool _matchesRow(Map<String, dynamic> row, String needle) {
    if ('${row['id']}' == needle || '${row['collectionNo']}' == needle) return true;
    final name = (row['name'] as String?)?.toLowerCase() ?? '';
    if (name.contains(needle)) return true;
    final orig = (row['originalName'] as String?)?.toLowerCase() ?? '';
    if (orig.contains(needle)) return true;
    final aliases = row['aliases'];
    if (aliases is List) {
      for (final a in aliases) {
        if (a is String && a.toLowerCase().contains(needle)) return true;
      }
    }
    return false;
  }

  /// Serve basic list-only host catalog queries (`servant` / `item` without detail `ids`).
  /// Returns `null` if the query requires full hydrated `GameData` (detail ids, CEs, skills, quests, simulation).
  Map<String, dynamic>? tryQueryBasicCatalog(
    Map<String, dynamic> request, {
    String Function(String)? assetUrl,
  }) {
    final kind = request['kind'];
    if (kind != 'servant' && kind != 'item') return null;
    if (request['region'] != region) return null;
    final ids = request['ids'];
    if (ids is List && ids.isNotEmpty) return null;

    String? proxy(Object? url) {
      if (url is! String || url.isEmpty) return null;
      return assetUrl?.call(url) ?? url;
    }

    final source = kind == 'servant' ? servants : items;
    final rows = [
      for (final row in source)
        {
          ...row,
          'icon': proxy(row['icon']),
          if (kind == 'servant') 'classIcon': proxy(row['classIcon']),
        },
    ];
    return {
      ...filterHostCatalog(rows, request),
      'kind': kind,
      'region': region,
      'dataVersion': dataTimestamp,
    };
  }
}

/// Manages persistence and in-memory caching of versioned `ChaldeaLightIndex` snapshots.
class ChaldeaLightIndexStore {
  ChaldeaLightIndexStore._();
  static final ChaldeaLightIndexStore instance = ChaldeaLightIndexStore._();

  final Map<String, ChaldeaLightIndex> _memoryCache = {};

  static String _cacheKey(Region region, String language) => '${region.name}::$language';

  static String fileNameFor(Region region, String language) {
    final safeLang = language.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    return 'light_index_v${ChaldeaLightIndex.currentSchemaVersion}_${region.name}_$safeLang.json';
  }

  ChaldeaLightIndex? getCached({required Region region, required String language}) =>
      _memoryCache[_cacheKey(region, language)];

  void clearMemory() => _memoryCache.clear();

  Future<ChaldeaLightIndex?> loadIfValid({
    required String gameDir,
    required int expectedTimestamp,
    required Region region,
    required String language,
  }) async {
    final key = _cacheKey(region, language);
    final inMem = _memoryCache[key];
    if (inMem != null && inMem.dataTimestamp == expectedTimestamp) {
      return inMem;
    }
    try {
      final file = FilePlus(joinPaths(gameDir, fileNameFor(region, language)));
      if (!file.existsSync()) return null;
      final raw = await file.readAsString();
      final parsed = ChaldeaLightIndex.tryParseValidated(
        raw,
        expectedTimestamp: expectedTimestamp,
        expectedRegion: region.name,
        expectedLanguage: language,
      );
      if (parsed != null) {
        _memoryCache[key] = parsed;
      } else {
        // Corrupt or version-mismatched index: drop from memory; caller will rebuild only the index.
        _memoryCache.remove(key);
      }
      return parsed;
    } catch (e, s) {
      logger.w('Failed to read Chaldea light index (will rebuild): $e', e, s);
      _memoryCache.remove(key);
      return null;
    }
  }

  Future<ChaldeaLightIndex?> buildAndSave({
    required String gameDir,
    required GameData data,
    required Region region,
    required String language,
  }) async {
    if (!data.isValid || data.servantsById.isEmpty) return null;
    try {
      final index = await ChaldeaLightIndex.buildChunked(
        data,
        region: region,
        language: language,
      );
      final encoded = utf8.encode(jsonEncode(index.toJson()));
      final file = FilePlus(joinPaths(gameDir, fileNameFor(region, language)));
      await file.writeAsBytes(Uint8List.fromList(encoded));
      _memoryCache[_cacheKey(region, language)] = index;
      return index;
    } catch (e, s) {
      logger.w('Failed to persist Chaldea light index: $e', e, s);
      return null;
    }
  }
}
