import 'dart:convert';

import 'package:crypto/crypto.dart';
import '../app/api/atlas.dart';
import '../app/battle/models/battle.dart';
import '../models/models.dart';
import '../utils/atlas.dart';
import 'formation.dart';
import 'simulation.dart';

String hostSimulationErrorCode(Object error) {
  if (error is StateError) return error.message;
  if (error is FormatException) return error.message;
  if (error is UnsupportedError && const {
    'act_weight_choice', 'skill_branch_choice', 'np_type_choice',
    'random_target_choice', 'order_change_choice',
  }.contains(error.message)) return error.message!;
  return 'simulation_failed';
}

/// Same eligibility rule as the upstream event preview: CE encounter-copy functions.
Set<int> hostEnemyCopyTraits(GameData data, QuestPhase quest) {
  final eventId=quest.war?.event?.id;
  if(eventId==null) return {};
  return {for(final ce in data.craftEssencesById.values) for(final skill in ce.skills) for(final func in skill.functions)
    if(func.funcType==FuncType.enemyEncountCopyRateUp && func.svals.firstOrNull?.EventId==eventId && (func.svals.firstOrNull?.Individuality??0)!=0)
      func.svals.first.Individuality!};
}

typedef HostQuestLoader = Future<QuestPhase?> Function(int id, int phase, Region region, String? hash);

/// One explicit, immutable prepared snapshot per embedded module. Does not write user data.
class HostSimulationHost {
  final GameData Function() gameData;
  final HostQuestLoader loadQuest;
  final String Function(String)? assetUrl;
  HostSimulationHost({required this.gameData, HostQuestLoader? loadQuest, this.assetUrl})
      : loadQuest = loadQuest ?? ((id, phase, region, hash) => AtlasApi.questPhase(id, phase, region: region, hash: hash));
  int _generation = 0;
  _Prepared? _prepared;
  HostSimulationSession? _session;
  Future<void> _pending = Future.value();
  final Map<String, Future<Map<String, dynamic>>> _requests = {};
  final Map<String, String> _requestBodies = {};
  Map<String, dynamic> _copy(Map<String, dynamic> value) => jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

  Future<Map<String, dynamic>> request(Map<String, dynamic> input) {
    final id = input['id'];
    if (id is! String || id.isEmpty || id.length > 80) return Future.error(const FormatException('request_id'));
    final previous = _requests[id];
    final body = jsonEncode(input);
    if (previous != null) {
      if (_requestBodies[id] != body) return Future.error(StateError('request_id_reused'));
      return previous.then(_copy); // Retry of a mutating request never executes twice.
    }
    if (_requests.length >= 4096) return Future.error(StateError('simulation_request_limit'));
    final copy = jsonDecode(jsonEncode(input)) as Map<String, dynamic>;
    Future<Map<String, dynamic>> operation;
    if (copy['operation'] == 'cancel') {
      _generation++; _prepared = null; _session = null;
      // A canceled download may remain pending. New work must not queue behind it.
      // Generation checks prevent its eventual response from publishing stale state.
      _pending = Future.value();
      operation = Future.value({'cancelled': true});
    } else {
      final generation = _generation;
      operation = _pending.then((_) {
        if (generation != _generation) throw StateError('simulation_cancelled');
        return _dispatch(copy, generation);
      });
      _pending = operation.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    }
    _requests[id] = operation;
    _requestBodies[id] = body;
    return operation.then(_copy);
  }

  Future<Map<String, dynamic>> _dispatch(Map<String, dynamic> request, int generation) async {
    switch (request['operation']) {
      case 'questBattlePreview':
      case 'questEnvironment':
      case 'questVariants':
        final id = request['questId'], phase = request['phase'];
        final region = Region.values.where((r) => r.name == request['region']).firstOrNull;
        if (id is! int || id <= 0 || phase is! int || phase <= 0 || region == null) {
          throw const FormatException('quest_target');
        }
        final hash=request['enemyHash'];
        if(hash!=null && (hash is! String || hash.isEmpty)) throw const FormatException('quest_target');
        final quest = await loadQuest(id, phase, region, hash as String?);
        if (generation != _generation) throw StateError('simulation_cancelled');
        if (quest == null || quest.id != id || quest.phase != phase || quest.stages.isEmpty) {
          throw StateError('quest_data_unavailable');
        }
        if (request['operation'] == 'questBattlePreview') {
          String? proxy(String? url) => url == null || url.isEmpty ? null : (assetUrl?.call(url) ?? url);
          final bgId = quest.battleBg?.id ?? 0;
          final battleBgUrl = bgId > 0 ? proxy(AssetURL(Region.jp).back(bgId, true)) : null;
          String enemyNameOf(QuestEnemy enemy) {
            if (enemy.name.isEmpty || enemy.name == 'NONE') {
              return enemy.svt.lName.of(region);
            }
            final direct = Transl.svtNames(enemy.name).maybeOf(region) ?? Transl.entityNames(enemy.name).maybeOf(region);
            if (direct != null && direct.isNotEmpty) return direct;
            return enemy.name.replaceFirstMapped(RegExp(r'^(.+?)(\s*)([A-Z\uff21-\uff3a])$'), (match) {
              final a = Transl.svtNames(match.group(1)!).of(region);
              final b = match.group(2)!;
              final c = match.group(3)!;
              return '$a$b$c';
            });
          }
          return {
            'questId': id,
            'phase': phase,
            'region': region.name,
            'questName': quest.lName.of(region),
            'enemyHash': quest.enemyHash,
            'battleBgUrl': battleBgUrl,
            'stages': [
              for (final (stageIdx, stage) in quest.stages.indexed) {
                'wave': stage.wave > 0 ? stage.wave : stageIdx + 1,
                'enemies': [
                  for (final enemy in stage.enemies)
                    if (enemy.deck == DeckType.enemy) {
                      'deckId': enemy.deckId,
                      'npcId': enemy.npcId,
                      'svtId': enemy.svt.id,
                      'name': enemyNameOf(enemy),
                      'icon': proxy(enemy.svt.icon ?? Atlas.common.unknownEnemyIcon),
                      'classId': enemy.dispClassId,
                      'classIcon': proxy(SvtClassX.clsIcon(enemy.dispClassId, enemy.svt.rarity)),
                      'lv': enemy.lv,
                      'hp': enemy.hp,
                      'chargeTurn': enemy.chargeTurn,
                      'hpBars': 1 + (enemy.enemyScript.shift?.length ?? 0),
                      'isRare': enemy.isRareOrAddition,
                    },
                ],
              },
            ],
          };
        }
        if(request['operation']=='questEnvironment') {
          final event=quest.war?.event;
          return {'questId':id,'phase':phase,'region':region.name,'dataVersion':gameData().version.timestamp,
            'eventId':event?.id??0,'enemyCopyTraits':[for(final id in hostEnemyCopyTraits(gameData(),quest).toList()..sort()) {'id':id,'name':Transl.traitName(id,region:region)}],'pointBuffs':[for(final buff in event?.pointBuffs??<EventPointBuff>[]) {
              'id':buff.id,'groupId':buff.groupId,'name':Transl.itemNames(buff.name).of(region),
              'points':buff.eventPoint,'value':buff.value,'level':buff.lv,
            }]};
        }
        return {'questId':id,'phase':phase,'region':region.name,
          'enemyHashes':{...quest.enemyHashes, if (quest.enemyHash?.isNotEmpty == true) quest.enemyHash!}.toList()};
      case 'prepare': return _prepare(request, generation);
      case 'start':
        final prepared = _prepared;
        if (prepared == null || request['snapshotId'] != prepared.id) throw StateError('snapshot_missing');
        if (gameData().version.timestamp != prepared.dataVersion) throw StateError('snapshot_data_changed');
        final accepted = request['acceptedAssumptions'];
        if (accepted is! List || accepted.length != prepared.assumptions.length ||
            !prepared.assumptions.every((a) => accepted.contains(a['code']))) throw StateError('assumptions_unconfirmed');
        if (_session != null) throw StateError('simulation_already_started');
        final session = await HostSimulationSession.start(snapshotId: prepared.id, quest: prepared.quest,
          party: prepared.formation.party, mysticCode: prepared.formation.mysticCode,
          options: prepared.options, dataVersion: prepared.dataVersion, commandSpells: prepared.commandSpells,
          assetUrl: assetUrl);
        if (generation != _generation) throw StateError('simulation_cancelled');
        _session = session;
        return {...session.result(), 'assumptions': prepared.assumptions};
      case 'step':
        final session = _session;
        if (session == null || request['snapshotId'] != session.snapshotId) throw StateError('snapshot_missing');
        if (gameData().version.timestamp != session.dataVersion) throw StateError('snapshot_data_changed');
        final action = request['action'];
        if (action is! Map<String, dynamic>) throw const FormatException('action');
        final result = await session.execute(action);
        if (generation != _generation) throw StateError('simulation_cancelled');
        return result;
      default: throw const FormatException('simulation_operation');
    }
  }

  Future<Map<String, dynamic>> _prepare(Map<String, dynamic> request, int generation) async {
    _prepared = null; _session = null;
    final source = request['configuration'], environment = request['environment'];
    if (source is! Map<String, dynamic> || environment is! Map<String, dynamic>) throw const FormatException('simulation_snapshot');
    final extension = source['fgaa_chaldea'];
    final issues = <Map<String, String>>[];
    void issue(String path, String code) => issues.add({'path':path,'code':code});
    if (extension is! Map<String, dynamic> || extension['version'] != 1) {
      return {'ready':false,'issues':[{'path':'fgaa_chaldea','code':'unsupported_configuration'}]};
    }
    if (extension.keys.any((k) => !{'version','region','dataVersion','itemIds','support','quest','formation'}.contains(k))) issue('fgaa_chaldea','unsupported_fields');
    final region = Region.values.where((r) => r.name == extension['region']).firstOrNull;
    if (region == null) issue('region','unconfirmed');
    final rawFormation = extension['formation'];
    final data = gameData(), version = data.version.timestamp;
    final formation = rawFormation is Map<String, dynamic> ? resolveHostFormation(data, rawFormation) : null;
    if (formation == null) issue('formation','unconfirmed');
    else issues.addAll(formation.issues.map((i) => {'path':i.path,'code':i.code}));
    final target = extension['quest'];
    int? id, phase;
    String? hash;
    if (target is Map<String, dynamic>) {
      if (target['id'] is int && target['id'] > 0) id = target['id'];
      if (target['phase'] is int && target['phase'] > 0) phase = target['phase'];
      if (target['enemyHash'] is String && (target['enemyHash'] as String).isNotEmpty) hash = target['enemyHash'];
    }
    if (id == null) issue('quest.id','unconfirmed');
    if (phase == null) issue('quest.phase','unconfirmed');
    final random = environment['random'], threshold = environment['threshold'];
    final commandSpells = environment.containsKey('commandSpells') ? environment['commandSpells'] : 0;
    if (commandSpells is! int || commandSpells < 0 || commandSpells > 3) issue('environment.commandSpells','invalid_value');
    if (random is! int || random < ConstData.constants.attackRateRandomMin || random >= ConstData.constants.attackRateRandomMax) issue('environment.random','invalid_value');
    if (threshold is! int || threshold < 0 || threshold > 1000) issue('environment.threshold','invalid_value');
    for (final key in ['simulateAi','simulateEnemy','disableEvent']) {
      if (environment[key] is! bool) issue('environment.$key','unconfirmed');
    }
    final enemyRateUpIds=environment.containsKey('enemyRateUpIds')?environment['enemyRateUpIds']:<int>[];
    if(enemyRateUpIds is! List || enemyRateUpIds.any((v)=>v is! int || v<=0) || enemyRateUpIds.toSet().length!=enemyRateUpIds.length) issue('environment.enemyRateUpIds','invalid_value');
    final pointBuffIds=environment.containsKey('pointBuffIds')?environment['pointBuffIds']:<int>[];
    if(pointBuffIds is! List || pointBuffIds.any((v)=>v is! int || v<=0) || pointBuffIds.toSet().length!=pointBuffIds.length) issue('environment.pointBuffIds','invalid_value');
    if (environment.keys.any((k) => !{'random','threshold','simulateAi','simulateEnemy','disableEvent','commandSpells','pointBuffIds','enemyRateUpIds'}.contains(k))) issue('environment','unsupported_fields');
    if (issues.isNotEmpty) return {'ready':false,'issues':issues};
    final loadedQuest = await loadQuest(id!, phase!, region!, hash);
    if (generation != _generation) throw StateError('simulation_cancelled');
    if (gameData().version.timestamp != version) throw StateError('snapshot_data_changed');
    if (loadedQuest == null || loadedQuest.id != id || loadedQuest.phase != phase || loadedQuest.stages.isEmpty) {
      return {'ready':false,'issues':[{'path':'quest','code':'quest_data_unavailable'}]};
    }
    final quest = QuestPhase.fromJson(loadedQuest.toJson());
    if ((hash != null && quest.enemyHash != hash) || (hash == null && quest.enemyHashes.length > 1)) {
      return {'ready':false,'issues':[{'path':'quest.enemyHash','code':'enemy_variant_required'}], 'enemyHashes':quest.enemyHashes};
    }
    if (!quest.isUseGrandBoard && formation!.party.any((p) => p?.equip2.ce != null || p?.equip3.ce != null)) {
      return {'ready':false,'issues':[{'path':'formation','code':'extra_equip_requires_grand_quest'}]};
    }
    if (!quest.isUseGrandBoard && formation!.party.any((p) => p?.classBoardData.grandClassBoardSquares.isNotEmpty == true)) {
      return {'ready':false,'issues':[{'path':'formation','code':'class_board_requires_grand_quest'}]};
    }
    final allowedSkillIssues=validateHostAllowedSkills(data,formation!,quest.logicEventId??0);
    if(allowedSkillIssues.isNotEmpty) return {'ready':false,'issues':allowedSkillIssues.map((i)=>i.toJson()).toList()};
    final options = BattleOptionsRuntime()
      ..random = random as int..threshold = threshold as int
      ..simulateAi = environment['simulateAi']..simulateEnemy = environment['simulateEnemy']
      ..disableEvent = environment['disableEvent']
      ..simulateEnemyCopies = environment.containsKey('enemyRateUpIds');
    final allowedTraits=hostEnemyCopyTraits(data,quest);
    for(final id in enemyRateUpIds as List) {
      if(!allowedTraits.contains(id)) issue('environment.enemyRateUpIds','enemy_copy_wrong_event');
      else if(options.disableEvent) issue('environment.enemyRateUpIds','enemy_copy_event_disabled');
      else options.enemyRateUp.add(id as int);
    }
    for(final id in pointBuffIds as List) {
      final buff=quest.war?.event?.pointBuffs.where((b)=>b.id==id).firstOrNull;
      if(buff==null) issue('environment.pointBuffIds','point_buff_wrong_event');
      else if(options.disableEvent) issue('environment.pointBuffIds','point_buff_event_disabled');
      else if(options.pointBuffs.containsKey(buff.groupId)) issue('environment.pointBuffIds','point_buff_group_conflict');
      else options.pointBuffs[buff.groupId]=buff;
    }
    if(issues.isNotEmpty) return {'ready':false,'issues':issues};
    final assumptions = <Map<String, dynamic>>[
      {'code':'fixed_random_and_threshold','random':random,'threshold':threshold},
      {'code':'explicit_cards_no_deck_prediction'},
      {'code':'command_spell_budget','count':commandSpells},
      {'code':'configured_custom_passives','count':formation!.party.fold<int>(0,(n,p)=>n+(p?.customPassives.length??0))},
      {'code':'configured_allowed_skills','count':formation!.party.fold<int>(0,(n,p)=>n+(p?.allowedExtraSkills.length??0))},
      {'code':'configured_extra_passives',
        'selected':formation!.party.fold<int>(0,(n,p)=>n+(p?.extraPassives.length??0)),
        'active':formation!.party.fold<int>(0,(n,p)=>n+(p==null?0:NiceSkill.getSvtEventSkills(eventSkills:p.extraPassives,eventId:quest.war?.eventId??0,svtId:p.dispSvt?.id,includeZero:true,bondCheck:p.bondLv).length))},
      {'code':'configured_class_boards','squares':formation!.party.fold<int>(0,(count,p)=>count+(p?.classBoardData.classBoardSquares.length??0)+(p?.classBoardData.grandClassBoardSquares.length??0))},
      {'code':'configured_grand_equipment','grand':formation!.party.where((p) => p?.grandSvt == true).length,'enabled':quest.isUseGrandBoard},
      {'code':'configured_point_buffs','count':options.pointBuffs.length},
      {'code':'configured_enemy_copies','count':options.enemyRateUp.length,'explicit':options.simulateEnemyCopies},
      {'code':'enemy_and_ai_options','simulateAi':options.simulateAi,'simulateEnemy':options.simulateEnemy,'disableEvent':options.disableEvent},
      {'code':'simulation_is_not_live_execution'},
    ];
    final snapshot = {'configuration':source,'environment':environment,'quest':quest.toJson(),'region':region.name,
      'dataVersion':version,'assumptions':assumptions};
    final snapshotId = sha256.convert(utf8.encode(jsonEncode(snapshot))).toString();
    _prepared = _Prepared(snapshotId, version, quest, formation!, options, assumptions, commandSpells as int);
    return {'ready':true,'issues':issues,'snapshotId':snapshotId,'dataVersion':version,'assumptions':assumptions,
      'region':region.name,'quest':{'id':id,'phase':phase,'enemyHash':quest.enemyHash}};
  }
}

class _Prepared {
  final String id;
  final int dataVersion;
  final QuestPhase quest;
  final HostFormationResolution formation;
  final BattleOptionsRuntime options;
  final List<Map<String, dynamic>> assumptions;
  final int commandSpells;
  const _Prepared(this.id,this.dataVersion,this.quest,this.formation,this.options,this.assumptions,this.commandSpells);
}
