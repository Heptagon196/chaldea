import '../models/gamedata/gamedata.dart';

const hostCatalogKinds = {'servant', 'craftEssence', 'commandCode', 'item', 'mysticCode', 'quest', 'skill'};

/// Read-only projection of the loaded dataset. Entity IDs are never collectionNo.
Map<String, dynamic> queryHostCatalog(
  GameData data,
  Map<String, dynamic> request, {
  String Function(String)? assetUrl,
}) {
  if (!data.isValid) throw StateError('data_unavailable');
  final kind = request['kind'];
  if (!hostCatalogKinds.contains(kind)) throw const FormatException('kind');
  final region = Region.values.where((r) => r.name == request['region']).firstOrNull;
  if (region == null) throw const FormatException('region');
  Map<String, dynamic> row(int id, String name, Transl<String, String> translated, String? icon,
      Map<String, dynamic> extra) => {
    'id': id,
    'name': translated.of(region),
    'originalName': name,
    'translated': translated.maybeOf(region) != null,
    'aliases': translated.all.whereType<String>().toSet().toList(),
    'icon': icon == null || icon.isEmpty ? null : (assetUrl?.call(icon) ?? icon),
    ...extra,
  };
  List<Map<String,dynamic>> boards(int classId) {
    final grandClass=data.grandGraphDetails[classId]?.grandClassId;
    return [for(final board in data.classBoards.values)
      if(board.classes.any((c)=>c.classId==classId || c.classId==grandClass)) {
        'id':board.id,'name':board.name,'grand':board.isGrand,
        'squares':[for(final square in board.getSkillSquares()) {
          'id':square.id,'name':square.targetSkill?.lName.of(region) ?? square.targetCommandSpell?.name ?? '${square.id}',
          'level':square.upSkillLv,
        }],
      }];
  }
  final rows = switch (kind) {
    'servant' => data.servantsById.values.map((s) => row(s.id, s.name, s.lName, s.icon,
      {'collectionNo': s.collectionNo, 'rarity': s.rarity, 'classId': s.classId,
       'transformId': s.script?.transformInfo?.saveTransform ?? 0,
       if (request['ids'] is List && (request['ids'] as List).contains(s.id)) ...{
         'classBoards': boards(s.classId),
         'allowedExtraSkills':[for(final rule in data.constData.svtAllowedExtraPassives)
           if((rule.svtIds.contains(0)||rule.svtIds.contains(s.id)) && (!rule.fromPassive||s.extraPassive.any((skill)=>skill.id==rule.skillId))) {
             'id':rule.skillId,'name':data.baseSkills[rule.skillId]?.lName.of(region) ?? 'ID ${rule.skillId}',
             'eventId':rule.eventId,'eventName':data.events[rule.eventId]?.lName.of(region) ?? 'ID ${rule.eventId}',
             'groupId':rule.groupId,
           }],
         'extraPassives':[for(final skill in s.extraPassive) {
           'id':skill.id,'name':skill.lName.of(region),'hidden':data.constData.getSvtLimitHides(s.id,null).any((h)=>h.addPassives.contains(skill.id)),
           'events':{for(final rule in skill.extraPassive) for(final eventId in rule.getValidEventIds()) data.events[eventId]?.lName.of(region) ?? 'ID $eventId'}.toList(),
           'minBond':skill.extraPassive.isEmpty?0:skill.extraPassive.map((r)=>r.condFriendshipRank).reduce((a,b)=>a<b?a:b),
         }],
         'skillChoices': [for (final group in s.groupedActiveSkills.entries)
           for (final skill in group.value) {'id': skill.id, 'slot': group.key,
             'name': skill.lName.of(region), 'strengthStatus': skill.strengthStatus}],
         'npChoices': [for (final group in s.groupedNoblePhantasms.entries)
           for (final np in group.value) {'id': np.id, 'slot': group.key,
             'name': np.lName.of(region), 'strengthStatus': np.strengthStatus}],
       }})),
    'craftEssence' => data.craftEssencesById.values.map((s) => row(s.id, s.name, s.lName, s.icon,
      {'collectionNo': s.collectionNo, 'rarity': s.rarity})),
    'commandCode' => data.commandCodesById.values.map((s) => row(s.id, s.name, s.lName, s.icon,
      {'collectionNo': s.collectionNo, 'rarity': s.rarity})),
    'item' => data.items.values.map((s) => row(s.id, s.name, s.lName, s.icon,
      {'rarity': s.rarity, 'category': s.category.name})),
    'mysticCode' => data.mysticCodes.values.map((s) => row(s.id, s.name, s.lName, s.icon, {})),
    'skill' => data.baseSkills.values.map((s) => row(s.id,s.name,s.lName,s.icon,{'maxLevel':s.maxLv,'skillType':s.type.name})),
    'quest' => data.quests.values.map((s) => row(s.id, s.name, s.lName, s.giftIcon,
      {'warId': s.warId, 'questType': s.type.name, 'phases': s.phases,
       'phasesWithEnemies': s.phasesWithEnemies})),
    _ => throw const FormatException('kind'),
  };
  return {
    ...filterHostCatalog(rows, request),
    'kind': kind,
    'region': region.name,
    'dataVersion': data.version.timestamp,
  };
}

/// Bounded paging and filters shared by all selectors, without dropping missing IDs.
Map<String, dynamic> filterHostCatalog(Iterable<Map<String, dynamic>> source, Map<String, dynamic> request) {
  const facetsByKind = {
    'servant': ['rarity', 'classId'], 'craftEssence': ['rarity'], 'commandCode': ['rarity'],
    'item': ['rarity', 'category'], 'mysticCode': <String>[], 'quest': ['warId', 'questType'], 'skill': ['skillType'],
  };
  final facetKeys = facetsByKind[request['kind']];
  if (facetKeys == null) throw const FormatException('kind');
  final search = request['search'] ?? '';
  final offset = request['offset'] ?? 0, limit = request['limit'] ?? 48;
  final filters = request['filters'] ?? <String, dynamic>{};
  final selectedIds = request['ids'];
  if (search is! String || search.length > 200 || offset is! int || offset < 0 ||
      limit is! int || limit < 1 || limit > 100 || filters is! Map<String, dynamic> ||
      filters.keys.any((k) => !facetKeys.contains(k)) ||
      filters.values.any((v) => v is! String && v is! int) ||
      (selectedIds != null && (selectedIds is! List || selectedIds.length > 100 ||
        selectedIds.any((v) => v is! int || v <= 0)))) {
    throw const FormatException('catalog_query');
  }
  final all = source.toList()..sort((a, b) => (a['id'] as int).compareTo(b['id'] as int));
  final query = search.trim().toLowerCase();
  final facets = <String, List<dynamic>>{
    for (final key in facetKeys) key: all.map((row) => row[key]).where((v) => v != null).toSet().toList()
      ..sort((a, b) => a is int && b is int ? a.compareTo(b) : a.toString().compareTo(b.toString())),
  };
  final results = all.where((row) {
    if (selectedIds != null && !(selectedIds as List).contains(row['id'])) return false;
    if (filters.entries.any((e) => row[e.key] != e.value)) return false;
    return query.isEmpty || [row['id'], row['collectionNo'], row['name'], row['originalName'],
      ...?(row['aliases'] as List?)].where((v) => v != null).any((v) => v.toString().toLowerCase().contains(query));
  }).toList();
  final existing = all.map((row) => row['id']).toSet();
  return {
    'entries': results.skip(offset).take(limit).toList(),
    'total': results.length, 'offset': offset,
    'nextOffset': offset + limit < results.length ? offset + limit : null,
    'facets': facets,
    'missingIds': selectedIds == null ? <int>[] : (selectedIds as List).where((id) => !existing.contains(id)).toList(),
  };
}
