import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/fgaa/formation.dart';
import 'package:chaldea/fgaa/simulation.dart';
import 'package:chaldea/fgaa/catalog.dart';
import 'package:chaldea/app/battle/models/battle.dart';
import 'package:chaldea/models/models.dart';
import '../../../test_init.dart';

void main() async {
  await initiateForTest();
  Map<String, dynamic> slot(int? id) {
    final svt = db.gameData.servantsById[id];
    return {
      'svtId': id, 'ceId': null, 'lv': id == null ? null : 90,
      'limitCount': 4, 'tdLv': 1, 'atkFou': 0, 'hpFou': 0, 'bondLv': 16,
      'ceLv': null, 'ceLimitBreak': null, 'commandCodeIds': [0,0,0,0,0],
      'skillLvs': [10,10,10], 'appendLvs': [0,0,0,0,0], 'cardStrengthens': [0,0,0,0,0],
      // Tests explicitly choose known IDs; production never takes the first variant implicitly.
      'skillIds': [for (var n=1; n<=3; n++) svt?.groupedActiveSkills[n]?.first.id],
      'tdId': svt?.groupedNoblePhantasms[1]?.first.id,
    };
  }
  Map<String, dynamic> formation() => {
    'version':1, 'supportSlot':1,
    'slots':[slot(406000),slot(504500),slot(null),slot(null),slot(null),slot(null)],
    'mysticCode':{'id':20,'level':10},
  };
  test('event-permitted skills enforce quest, ownership, uniqueness and group exclusivity', () {
    final raw=formation();
    raw['slots'][0]['allowedExtraSkillIds']=[940382];
    final resolved=resolveHostFormation(db.gameData,raw);
    expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
    expect(resolved.party[0]!.allowedExtraSkills,{940382});
    expect(validateHostAllowedSkills(db.gameData,resolved,80514),isEmpty);
    expect(validateHostAllowedSkills(db.gameData,resolved,0).single.code,'allowed_extra_skill_wrong_event');
    raw['slots'][0]['allowedExtraSkillIds']=[940382,940383];
    final conflict=resolveHostFormation(db.gameData,raw);
    expect(validateHostAllowedSkills(db.gameData,conflict,80514).single.code,'allowed_extra_skill_group_conflict');
    raw['slots'][0]['allowedExtraSkillIds']=[940382,940382];
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.code=='invalid_value'),true);
    raw['slots'][0]['allowedExtraSkillIds']=[940474];
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.code=='allowed_extra_skill_unavailable'),true);
    final catalog=queryHostCatalog(db.gameData,{'kind':'servant','region':'jp','ids':[406000]});
    final choices=(catalog['entries'] as List).single['allowedExtraSkills'] as List;
    expect(choices.any((s)=>s['id']==940382&&s['eventId']==80514&&s['groupId']==1),true);
  });
  test('custom passive IDs and levels resolve and execute actual level-dependent effects', () async {
    final raw=formation();raw['slots'][0]['fixedAtk']=1000;
    final damage=<int>[];
    for(final level in [0,1,10]) {
      raw['slots'][0]['customPassives']=level==0?[]:[{'id':5150,'level':level}];
      final resolved=resolveHostFormation(db.gameData,raw);expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
      expect(resolved.party[0]!.customPassiveLvs,level==0?[]:[level]);
      final session=await HostSimulationSession.start(snapshotId:'custom-$level',quest:db.gameData.questPhases[9305010103]!,party:resolved.party,mysticCode:null,options:BattleOptionsRuntime(),dataVersion:db.gameData.version.timestamp);
      final initialHp=session.battle.onFieldEnemies[0]!.hp;
      final result=await session.execute({'type':'attack','cards':[{'actor':0,'card':4,'critical':false}]});
      expect(result['failed'],false);final enemy=(result['enemies'] as List).first;
      damage.add(initialHp-(enemy==null?0:enemy['hp'] as int));
    }
    expect(damage[1],greaterThan(damage[0]));expect(damage[2],greaterThan(damage[1]));
    for(final value in [null,0,11]) {
      raw['slots'][0]['customPassives']=[{'id':5150,'level':value}];
      expect(resolveHostFormation(db.gameData,raw).ready,false);
    }
    raw['slots'][0]['customPassives']=[{'id':999999999,'level':1}];
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.code=='unknown_id'),true);
    raw['slots'][0]['customPassives']=[{'id':5150,'level':1},{'id':5150,'level':10}];
    expect(resolveHostFormation(db.gameData,raw).ready,false);
    final catalog=queryHostCatalog(db.gameData,{'kind':'skill','region':'jp','ids':[5150]});
    expect((catalog['entries'] as List).single['maxLevel'],10);
    expect((catalog['facets'] as Map).containsKey('skillType'),true);
  });
  test('fixed stats reach actual engine entities, preserve zero, and leave legacy growth intact', () async {
    final raw = formation();
    raw['slots'][0]['fixedAtk'] = 0;
    raw['slots'][0]['fixedHp'] = 12345;
    final result = resolveHostFormation(db.gameData, raw);
    expect(result.ready, true);
    final entity = await BattleServantData.fromPlayerSvtData(result.party[0]!, 1, isUseGrandBoard: false);
    expect(entity.baseAtk, 0);
    expect(entity.maxHp, 12345);
    expect(resolveHostFormation(db.gameData, formation()).party[0]!.fixedHp, isNull);
    for (final value in [-1, 1.5, 2147483648, '123']) {
      raw['slots'][0]['fixedHp'] = value;
      expect(resolveHostFormation(db.gameData, raw).issues.any((i) => i.path == 'formation.slots.0.fixedHp'), true);
    }
  });
  test('Grand and additional CEs reach upstream battle entities only on Grand-enabled quests', () async {
    final raw = formation();
    final ce = db.gameData.craftEssencesById.values.firstWhere((c) => c.hpGrowth.first > 0);
    raw['slots'][0].addAll({'grandSvt':true, 'fixedAtk':10000, 'fixedHp':12000,
      'bondEquip':<String,dynamic>{'id':ce.id,'level':1,'limitBreak':true},
      'rewardEquip':<String,dynamic>{'id':ce.id,'level':1,'limitBreak':false}});
    final result = resolveHostFormation(db.gameData, raw);
    expect(result.issues.map((i)=>i.toJson()), isEmpty);
    final active = await BattleServantData.fromPlayerSvtData(result.party[0]!, 1, isUseGrandBoard:true);
    expect(active.isGrandSvt, true); expect(active.baseAtk, 11000);
    expect(active.equip2!.craftEssence.id, ce.id); expect(active.equip3!.craftEssence.id, ce.id);
    expect(active.maxHp, 13000 + active.equip2!.hp + active.equip3!.hp);
    final ordinary = await BattleServantData.fromPlayerSvtData(result.party[0]!, 1, isUseGrandBoard:false);
    expect(ordinary.maxHp,13000); expect(ordinary.equip2,isNull); expect(ordinary.equip3,isNull);
    raw['slots'][0]['grandSvt']=false;
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.code=='extra_equip_requires_grand'),true);
    raw['slots'][0]['grandSvt']=true; raw['slots'][0]['bondEquip']['level']=null;
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.path=='formation.slots.0.bondEquip.level'),true);
  });
  test('Grand Bond CE conversion reaches upstream settings and rejects missing equipment', () {
    final raw=formation();
    expect(resolveHostFormation(db.gameData,raw).party[0]!.classBoardData.grandBondEquipSkillChange,false);
    raw['slots'][0].addAll({'grandSvt':true,'grandBondEquipSkillChange':true});
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.code=='grand_bond_conversion_requires_equip'),true);
    final ce=db.gameData.craftEssencesById.values.first;
    raw['slots'][0]['bondEquip']={'id':ce.id,'level':1,'limitBreak':true};
    final resolved=resolveHostFormation(db.gameData,raw);
    expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
    expect(resolved.party[0]!.classBoardData.grandBondEquipSkillChange,true);
    raw['slots'][0]['grandBondEquipSkillChange']='true';
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.path.endsWith('grandBondEquipSkillChange')),true);
  });
  test('Grand Bond conversion executes the actual replacement skill and grants 50 percent NP', () async {
    final quest=QuestPhase.fromJson(jsonDecode(File('test/fixtures/fgaa/grand-rider-94149801-phase1.json').readAsStringSync()));
    expect(quest.id,94149801);expect(quest.phase,1);expect(quest.isUseGrandBoard,true);
    final raw=formation();
    final svt=db.gameData.servantsById[406000]!;
    final ce=db.gameData.craftEssencesById[svt.bondEquip]!;
    raw['slots'][0].addAll({'grandSvt':true,'bondEquip':{'id':ce.id,'level':1,'limitBreak':true}});
    for(final convert in [false,true]) {
      raw['slots'][0]['grandBondEquipSkillChange']=convert;
      final resolved=resolveHostFormation(db.gameData,raw);
      expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
      final session=await HostSimulationSession.start(snapshotId:'grand-bond-$convert',
        quest:quest,party:resolved.party,mysticCode:null,options:BattleOptionsRuntime(),dataVersion:db.gameData.version.timestamp);
      // Passive CE activation does not create an active-command BattleSkillRecord.
      expect(session.battle.targetedPlayer!.playerSvtData!.classBoardData.grandBondEquipSkillChange,convert);
      expect(session.battle.targetedPlayer!.np,convert?5000:0);
    }
  });
  test('class board catalog, validation and actual BAA damage use selected square IDs', () async {
    final board=db.gameData.classBoards.values.firstWhere((b)=>b.classes.any((c)=>c.classId==4));
    final ids=board.getSkillSquares().map((s)=>s.id).toList();expect(ids,isNotEmpty);
    final catalog=queryHostCatalog(db.gameData,{'kind':'servant','region':'jp','ids':[406000]});
    final entries=catalog['entries'] as List;
    final projected=(entries.single['classBoards'] as List).firstWhere((b)=>b['grand']==false);
    expect((projected['squares'] as List).map((s)=>s['id']).toList(),ids);
    final raw=formation();final health=<int>[];
    for(final squares in [<int>[],ids]) {
      raw['slots'][0]['classBoardSquares']=squares;
      raw['slots'][0]['classStatistics']=[{'classId':4,'type':2,'typeVal':123}];
      final resolved=resolveHostFormation(db.gameData,raw);expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
      expect(resolved.party[0]!.classBoardData.classBoardSquares,squares);
      expect(resolved.party[0]!.classBoardData.classStatistics.single.typeVal,123);
      final session=await HostSimulationSession.start(snapshotId:'board-${squares.length}',quest:db.gameData.questPhases[9305010103]!,party:resolved.party,mysticCode:null,options:BattleOptionsRuntime(),dataVersion:db.gameData.version.timestamp);
      final result=await session.execute({'type':'attack','cards':[4,2,3].map((card)=>{'actor':0,'card':card,'critical':false}).toList()});
      expect(result['failed'],false);
      // Defeated enemies leave an empty on-field slot.
      final enemy=(result['enemies'] as List).first;
      health.add(enemy==null?0:enemy['hp']);
    }
    expect(health[1],lessThan(health[0]));
    raw['slots'][0]['classBoardSquares']=[99999999];
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.code=='class_board_square_unavailable'),true);
    raw['slots'][0]['classBoardSquares']=[ids.first,ids.first];
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.path.endsWith('classBoardSquares')),true);
  });
  test('Grand Rider square uses class Bond statistics to change actual starting NP', () async {
    final quest=QuestPhase.fromJson(jsonDecode(File('test/fixtures/fgaa/grand-rider-94149801-phase1.json').readAsStringSync()));
    final board=db.gameData.classBoards.values.firstWhere((b)=>b.id==10004);
    final square=board.getSkillSquares().singleWhere((s)=>s.targetSkill?.id==5083000);
    final raw=formation();raw['slots'][0].addAll({'grandSvt':true,'grandClassBoardSquares':[square.id]});
    for(final count in [0,100,200]) {
      raw['slots'][0]['classStatistics']=[{'classId':4,'type':2,'typeVal':count}];
      final resolved=resolveHostFormation(db.gameData,raw);expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
      final session=await HostSimulationSession.start(snapshotId:'grand-stat-$count',quest:quest,party:resolved.party,mysticCode:null,options:BattleOptionsRuntime(),dataVersion:db.gameData.version.timestamp);
      expect(session.battle.targetedPlayer!.np,count*5);
      expect(session.battle.targetedPlayer!.playerSvtData!.classBoardData.grandClassBoardSquares,[square.id]);
    }
    raw['slots'][0]['grandSvt']=false;
    expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.code=='class_board_requires_grand'),true);
  });
  test('selected extra passives retain upstream event, Bond and priority filtering', () {
    final raw=formation();raw['slots'][0]['extraPassiveIds']=[960502,960503,940474];
    final resolved=resolveHostFormation(db.gameData,raw);expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
    final actor=resolved.party[0]!;expect(actor.extraPassives.map((s)=>s.id).toList(),[960502,960503,940474]);
    List<int> active(int event,int bond)=>NiceSkill.getSvtEventSkills(eventSkills:actor.extraPassives,eventId:event,svtId:actor.svt!.id,includeZero:true,bondCheck:bond).map((s)=>s.id).toList();
    // These historical Bond skills are hidden in the current upstream dataset.
    expect(active(80038,4),isEmpty);expect(active(80038,6),isEmpty);expect(active(0,6),isEmpty);
    expect(active(80632,6),[940474]);
    final hidden=actor.extraPassives.where((s)=>s.id!=940474).toList();
    for(final bond in [4,5,6]) {
      final ids=NiceSkill.getSvtEventSkills(eventSkills:hidden,eventId:80038,svtId:actor.svt!.id,includeZero:true,includeHidden:true,bondCheck:bond).map((s)=>s.id).toList();
      expect(ids,bond==4?<int>[]:[bond==5?960502:960503]);
    }
    final catalog=queryHostCatalog(db.gameData,{'kind':'servant','region':'jp','ids':[406000]});
    expect(((catalog['entries'] as List).single['extraPassives'] as List).any((s)=>s['id']==960502&&s['minBond']==5),true);
    raw['slots'][0]['extraPassiveIds']=[999999999];expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.code=='extra_passive_not_owned'),true);
    raw['slots'][0]['extraPassiveIds']=[960502,960502];expect(resolveHostFormation(db.gameData,raw).issues.any((i)=>i.path.endsWith('extraPassiveIds')),true);
  });
  test('selected event passive changes actual damage only in its matching event quest', () async {
    final quest=QuestPhase.fromJson(jsonDecode(File('test/fixtures/fgaa/event-94162809-phase1.json').readAsStringSync()));
    expect(quest.war?.eventId,80632);
    final raw=formation();raw['slots'][0]['fixedAtk']=1000;final damage=<int>[];
    for(final selected in [<int>[],[940474]]) {
      raw['slots'][0]['extraPassiveIds']=selected;
      final resolved=resolveHostFormation(db.gameData,raw);expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
      final session=await HostSimulationSession.start(snapshotId:'extra-${selected.length}',quest:quest,party:resolved.party,mysticCode:null,options:BattleOptionsRuntime(),dataVersion:db.gameData.version.timestamp);
      final initialHp=session.battle.onFieldEnemies[0]!.hp;
      final result=await session.execute({'type':'attack','cards':[{'actor':0,'card':4,'critical':false}]});
      expect(result['failed'],false);final enemy=(result['enemies'] as List).first;
      damage.add(initialHp-(enemy==null?0:enemy['hp'] as int));
    }
    expect(damage[0],greaterThan(0));expect(damage[1],greaterThan(damage[0]));
  });
  test('event-permitted Buster skill changes damage in the real matching event quest', () async {
    final quest=QuestPhase.fromJson(jsonDecode(File('test/fixtures/fgaa/event-94140301-phase1.json').readAsStringSync()));
    expect(quest.war?.eventId,80514);
    final raw=formation();raw['slots'][0]['fixedAtk']=1000;final damage=<int>[];
    for(final selected in [<int>[],[940384]]) {
      raw['slots'][0]['allowedExtraSkillIds']=selected;
      final resolved=resolveHostFormation(db.gameData,raw);expect(resolved.issues.map((i)=>i.toJson()),isEmpty);
      expect(validateHostAllowedSkills(db.gameData,resolved,quest.logicEventId??0),isEmpty);
      final session=await HostSimulationSession.start(snapshotId:'extra-${selected.length}',quest:quest,party:resolved.party,mysticCode:null,options:BattleOptionsRuntime(),dataVersion:db.gameData.version.timestamp);
      final enemyIndex=session.battle.onFieldEnemies.indexWhere((e)=>e!=null);
      final initialHp=session.battle.onFieldEnemies[enemyIndex]!.hp;
      await session.execute({'type':'target','enemy':enemyIndex});
      final result=await session.execute({'type':'attack','cards':[{'actor':0,'card':4,'critical':false}]});
      expect(result['failed'],false);final enemy=(result['enemies'] as List)[enemyIndex];
      damage.add(initialHp-(enemy==null?0:enemy['hp'] as int));
    }
    expect(damage[0],greaterThan(0));expect(damage[1],greaterThan(damage[0]));
  });
  test('confirmed IDs resolve into upstream types without changing the source or defaulting growth', () {
    final raw = formation(), before = jsonEncode(formation());
    final result = resolveHostFormation(db.gameData, raw);
    expect(result.issues.map((e) => e.toJson()), isEmpty);
    expect(result.ready, true);
    expect(result.party[0]!.svt!.id, 406000);
    expect(result.party[0]!.atkFou, 0);
    expect(result.party[0]!.bondLv, 16);
    expect(result.party[1]!.supportType, SupportSvtType.friend);
    expect(result.party[0]!.supportType, SupportSvtType.none);
    expect(result.party[2], isNull);
    expect(result.mysticCode!.mysticCode!.id, 20);
    expect(jsonEncode(raw), before);
  });
  test('missing growth and foreign skill IDs produce actionable paths', () {
    final raw = formation();
    raw['slots'][0]['lv'] = null;
    raw['slots'][1]['skillIds'][0] = 99999999;
    final result = resolveHostFormation(db.gameData, raw);
    expect(result.ready, false);
    expect(result.issues.any((i) => i.path == 'formation.slots.0.lv' && i.code == 'unconfirmed'), true);
    expect(result.issues.any((i) => i.path == 'formation.slots.1.skillIds.0' && i.code == 'skill_not_owned_by_servant'), true);
  });
  test('bond is explicitly confirmed and never defaults legacy formation to five', () {
    for (final value in [null, -1, 17, 5.5, '5']) {
      final raw = formation();
      raw['slots'][0]['bondLv'] = value;
      final result = resolveHostFormation(db.gameData, raw);
      expect(result.ready, false);
      expect(result.issues.any((i) => i.path == 'formation.slots.0.bondLv'), true);
    }
    final legacy = formation();
    legacy['slots'][0].remove('bondLv');
    expect(resolveHostFormation(db.gameData, legacy).issues.any((i) =>
      i.path == 'formation.slots.0.bondLv' && i.code == 'unconfirmed'), true);
    final zero = formation();
    zero['slots'][0]['bondLv'] = 0;
    expect(resolveHostFormation(db.gameData, zero).party[0]!.bondLv, 0);
  });
  test('command code catalog uses entity IDs and formation resolves per-card effects', () {
    final code = db.gameData.commandCodesById.values.first;
    final catalog = queryHostCatalog(db.gameData, {'kind':'commandCode','region':'jp','ids':[code.id]});
    expect((catalog['entries'] as List).single['id'], code.id);
    expect((catalog['entries'] as List).single['collectionNo'], code.collectionNo);
    final raw = formation();
    raw['slots'][0]['commandCodeIds'] = [code.id,0,0,0,0];
    final result = resolveHostFormation(db.gameData, raw);
    expect(result.ready, true);
    expect(result.party[0]!.commandCodes[0]!.id, code.id);
    expect(result.party[0]!.commandCodes.skip(1), everyElement(isNull));
    for (final ids in [null, [null,0,0,0,0], [-1,0,0,0,0], [999999999,0,0,0,0], [0,0]]) {
      raw['slots'][0]['commandCodeIds'] = ids;
      expect(resolveHostFormation(db.gameData, raw).ready, false);
    }
  });
  test('declared transformation resolves actual battle entity and rejects unrelated forms', () async {
    final original = db.gameData.servantsById[505600]!;
    final target = original.script!.transformInfo!.saveTransform;
    final transformed = db.gameData.servantsById[target]!;
    final raw = formation();
    final member = raw['slots'][0] as Map<String,dynamic>;
    member['svtId'] = original.id;
    member['transformId'] = target;
    member['skillIds'] = [for (var n=1; n<=3; n++) transformed.groupedActiveSkills[n]!.first.id];
    member['tdId'] = transformed.groupedNoblePhantasms[1]!.first.id;
    final result = resolveHostFormation(db.gameData, raw);
    expect(result.ready, true);
    expect(result.party[0]!.svt!.id, original.id);
    expect(result.party[0]!.dispSvt!.id, target);
    final entity = await BattleServantData.fromPlayerSvtData(result.party[0]!, 1, isUseGrandBoard: false);
    expect(entity.svtId, target);
    final catalog = queryHostCatalog(db.gameData, {'kind':'servant','region':'jp','ids':[original.id]});
    expect((catalog['entries'] as List).single['transformId'], target);
    for (final value in [null, 406000, -1, '505700']) {
      member['transformId'] = value;
      expect(resolveHostFormation(db.gameData, raw).ready, false);
    }
    member['transformId'] = 0;
    member['skillIds'] = [for (var n=1; n<=3; n++) original.groupedActiveSkills[n]!.first.id];
    member['tdId'] = original.groupedNoblePhantasms[1]!.first.id;
    expect(resolveHostFormation(db.gameData, raw).party[0]!.transformVal, false);
  });
  test('gaps, missing support and future parameters cannot silently alter a simulation', () {
    final raw = formation();
    raw['slots'][0] = slot(null);
    raw['slots'][1]['futureBuff'] = 42;
    raw['supportSlot'] = 5;
    final result = resolveHostFormation(db.gameData, raw);
    expect(result.ready, false);
    expect(result.issues.map((i) => i.code), containsAll(['gap_before_member','unsupported_fields','support_missing']));
  });
}
