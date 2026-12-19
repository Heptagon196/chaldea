import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/fgaa/simulation_host.dart';
import 'package:chaldea/models/models.dart';
import '../../../test_init.dart';

void main() async {
  await initiateForTest();
  Map<String,dynamic> configuration() {
    final svt = db.gameData.servantsById[406000]!;
    Map<String,dynamic> slot(int? id) => {
      'svtId':id,'ceId':null,'lv':90,'limitCount':4,'tdLv':1,'atkFou':1000,'hpFou':1000,'bondLv':5,
      'ceLv':null,'ceLimitBreak':null,'commandCodeIds':[0,0,0,0,0],'skillLvs':[10,10,10],'appendLvs':[0,0,0,0,0],
      'cardStrengthens':[0,0,0,0,0],'skillIds':[for(var n=1;n<=3;n++) svt.groupedActiveSkills[n]!.first.id],
      'tdId':svt.groupedNoblePhantasms[1]!.first.id,
    };
    return {'autoskill_cmd':'a1','fgaa_chaldea':{'version':1,'region':'jp',
      'quest':{'id':93050101,'phase':3,'enemyHash':db.gameData.questPhases[9305010103]!.enemyHash},
      'formation':{'version':1,'supportSlot':0,'slots':[slot(406000),for(var i=1;i<6;i++)slot(null)],
        'mysticCode':{'id':null,'level':null}}}};
  }
  Map<String,dynamic> prepare(String id) => {'id':id,'operation':'prepare','configuration':configuration(),
    'environment':{'random':900,'threshold':1000,'simulateAi':false,'simulateEnemy':false,'disableEvent':false}};
  test('explicit enemy copy policy preserves raw data or rebuilds selected event traits', () async {
    final quest=QuestPhase.fromJson(jsonDecode(File('test/fixtures/fgaa/event-94063010-phase1.json').readAsStringSync()));
    final original=jsonEncode(quest.toJson());
    final host=HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) async=>quest);
    final metadata=await host.request({'id':'copies-meta','operation':'questEnvironment','questId':quest.id,'phase':quest.phase,'region':'jp'});
    expect((metadata['enemyCopyTraits'] as List).map((t)=>t['id']),containsAll([2806,2807,2808]));
    Map<String,dynamic> request(String id,dynamic traits) {
      final value=prepare(id);value['configuration']['fgaa_chaldea']['quest']={'id':quest.id,'phase':quest.phase,'enemyHash':quest.enemyHash};
      if(traits!=null)value['environment']['enemyRateUpIds']=traits;return value;
    }
    final cases=<List<int>?,List<int>>{null:[6,6,3],<int>[]:[3,3,2],[2808]:[6,5,3],[2806]:[3,4,2],[2806,2808]:[6,6,3]};
    var index=0;
    for(final entry in cases.entries) {
      final key='copy-${index++}';final prepared=await host.request(request(key,entry.key));
      expect(prepared['ready'],true,reason:jsonEncode(prepared));
      final assumption=(prepared['assumptions'] as List).singleWhere((a)=>a['code']=='configured_enemy_copies');
      expect(assumption['explicit'],entry.key!=null);expect(assumption['count'],entry.key?.length??0);
      final started=await host.request({'id':'$key-start','operation':'start','snapshotId':prepared['snapshotId'],'acceptedAssumptions':(prepared['assumptions'] as List).map((a)=>a['code']).toList()});
      expect(started['enemyCounts'],entry.value);
      await host.request({'id':'$key-cancel','operation':'cancel'});
    }
    expect(jsonEncode(quest.toJson()),original);
    for(final value in [[2808,2808],[-1],['2808']])expect((await host.request(request('bad-$value',value)))['ready'],false);
    final wrong=await host.request(request('wrong-copy',[1131]));expect((wrong['issues'] as List).any((i)=>i['code']=='enemy_copy_wrong_event'),true);
    final disabled=request('disabled-copy',[2808]);disabled['environment']['disableEvent']=true;
    expect(((await host.request(disabled))['issues'] as List).any((i)=>i['code']=='enemy_copy_event_disabled'),true);
  });
  test('event point metadata, permission and actual CE damage follow the chosen stage', () async {
    final quest=QuestPhase.fromJson(jsonDecode(File('test/fixtures/fgaa/event-94058113-phase1.json').readAsStringSync()));
    final host=HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) async=>quest);
    final metadata=await host.request({'id':'points','operation':'questEnvironment','questId':quest.id,'phase':quest.phase,'region':'jp','enemyHash':quest.enemyHash});
    expect(metadata['eventId'],80319);
    expect((metadata['pointBuffs'] as List).any((b)=>b['id']==80319001&&b['groupId']==8031902),true);
    Map<String,dynamic> request(String id,List<int> ids) {
      final value=prepare(id);
      value['configuration']['fgaa_chaldea']['quest']={'id':quest.id,'phase':quest.phase,'enemyHash':quest.enemyHash};
      value['configuration']['fgaa_chaldea']['formation']['slots'][0].addAll({'fixedAtk':1000,'ceId':9405160,'ceLv':1,'ceLimitBreak':false});
      value['environment']['pointBuffIds']=ids;return value;
    }
    final damage=<int>[];
    for(final ids in [<int>[],[80319001],[80319002]]) {
      final key='points-${ids.join()}';
      final prepared=await host.request(request(key,ids));expect(prepared['ready'],true,reason:jsonEncode(prepared));
      expect((prepared['assumptions'] as List).singleWhere((a)=>a['code']=='configured_point_buffs')['count'],ids.length);
      final token=prepared['snapshotId'];
      final started=await host.request({'id':'$key-start','operation':'start','snapshotId':token,'acceptedAssumptions':(prepared['assumptions'] as List).map((a)=>a['code']).toList()});
      final enemies=started['enemies'] as List, target=enemies.indexWhere((e)=>e!=null);
      await host.request({'id':'$key-target','operation':'step','snapshotId':token,'action':{'type':'target','enemy':target}});
      final attacked=await host.request({'id':'$key-attack','operation':'step','snapshotId':token,'action':{'type':'attack','cards':[{'actor':0,'card':0,'critical':false}]}});
      expect(attacked['failed'],false);damage.add(enemies[target]['hp']-((attacked['enemies'] as List)[target]?['hp']??0));
      await host.request({'id':'$key-cancel','operation':'cancel'});
    }
    expect(damage[1],greaterThan(damage[0]));expect(damage[2],greaterThan(damage[1]));
    for(final pair in [([80319001,80319002],'point_buff_group_conflict'),([999999999],'point_buff_wrong_event')]) {
      final result=await host.request(request(pair.$2,pair.$1));expect(result['ready'],false);
      expect((result['issues'] as List).any((i)=>i['code']==pair.$2),true);
    }
    final disabled=request('disabled-points',[80319001]);disabled['environment']['disableEvent']=true;
    expect(((await host.request(disabled))['issues'] as List).any((i)=>i['code']=='point_buff_event_disabled'),true);
  });
  test('prepare pins region/phase/hash, requires assumptions and deduplicates mutating retries', () async {
    final calls = <List<dynamic>>[];
    final host = HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) async {
      calls.add([id,phase,region,hash]); return db.gameData.questPhases[9305010103];
    });
    final input = prepare('prepare');
    final result = await host.request(input);
    expect(result['ready'],true);
    expect(calls.single.take(3),[93050101,3,Region.jp]);
    final token=result['snapshotId'];
    await expectLater(host.request({'id':'unconfirmed','operation':'start','snapshotId':token}),throwsStateError);
    final codes=(result['assumptions'] as List).map((a)=>a['code']).toList();
    (result['assumptions'] as List).clear();
    input['configuration']['autoskill_cmd']='changed';
    await expectLater(host.request(input),throwsStateError);
    final started=await host.request({'id':'start','operation':'start','snapshotId':token,'acceptedAssumptions':codes});
    expect(started['snapshotId'],token);
    final step={'id':'step','operation':'step','snapshotId':token,'action':{'type':'target','enemy':0}};
    final first=await host.request(step), retry=await host.request(step);
    expect(first['trace'],hasLength(1)); expect(retry['trace'],hasLength(1));
    (first['trace'] as List).clear();
    expect((await host.request(step))['trace'],hasLength(1));
    await host.request({'id':'cancel','operation':'cancel'});
    await expectLater(host.request({...step,'id':'new-step'}),throwsStateError);
  });
  test('cancel during quest loading discards the eventual result without starting a session', () async {
    final waiting=Completer<QuestPhase?>(), entered=Completer<void>();
    final host=HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) {
      entered.complete(); return waiting.future;
    });
    final pending=host.request(prepare('prepare'));
    final assertion=expectLater(pending,throwsStateError);
    await entered.future;
    expect((await host.request({'id':'cancel','operation':'cancel'}))['cancelled'],true);
    waiting.complete(db.gameData.questPhases[9305010103]);
    await assertion;
  });
  test('incomplete formation is reported before any network lookup', () async {
    final host=HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) async => throw StateError('must_not_fetch'));
    final request=prepare('missing');
    request['configuration']['fgaa_chaldea']['formation']['slots'][0]['lv']=null;
    final result=await host.request(request);
    expect(result['ready'],false);
    expect((result['issues'] as List).any((i)=>i['path']=='formation.slots.0.lv'),true);
  });
  test('prepare rejects event-permitted skills in an unrelated quest before starting', () async {
    final host=HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) async => db.gameData.questPhases[9305010103]);
    final request=prepare('wrong-event');
    request['configuration']['fgaa_chaldea']['formation']['slots'][0]['allowedExtraSkillIds']=[940382];
    final result=await host.request(request);
    expect(result['ready'],false);
    expect(result['snapshotId'],isNull);
    expect((result['issues'] as List).single,{'path':'formation.slots.0.allowedExtraSkillIds','code':'allowed_extra_skill_wrong_event'});
  });
  test('ordinary quests explicitly reject configured Grand extra equipment', () async {
    final host=HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) async => db.gameData.questPhases[9305010103]);
    final request=prepare('grand-extra');
    request['configuration']['fgaa_chaldea']['formation']['slots'][0].addAll({
      'grandSvt':true,'bondEquip':{'id':db.gameData.craftEssencesById.keys.first,'level':1,'limitBreak':false}});
    final result=await host.request(request);
    expect(result['ready'],false);
    expect((result['issues'] as List).any((i)=>i['code']=='extra_equip_requires_grand_quest'),true);
  });
  test('ordinary quests reject Grand class board effects instead of silently ignoring them', () async {
    final host=HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) async => db.gameData.questPhases[9305010103]);
    final request=prepare('grand-board');
    final slot=request['configuration']['fgaa_chaldea']['formation']['slots'][0];
    final classId=db.gameData.servantsById[slot['svtId']]!.classId;
    final grandClass=db.gameData.grandGraphDetails[classId]!.grandClassId;
    final board=db.gameData.classBoards.values.firstWhere((b)=>b.classes.any((c)=>c.classId==grandClass));
    slot.addAll({'grandSvt':true,'grandClassBoardSquares':[board.getSkillSquares().first.id]});
    final result=await host.request(request);
    expect(result['ready'],false);
    expect((result['issues'] as List).any((i)=>i['code']=='class_board_requires_grand_quest'),true);
  });
  test('variant lookup uses explicit region and phase without requiring formation', () async {
    final calls = <List<dynamic>>[];
    final host = HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) async {
      calls.add([id,phase,region,hash]); return db.gameData.questPhases[9305010103];
    });
    final response = await host.request({'id':'variants','operation':'questVariants','questId':93050101,'phase':3,'region':'cn'});
    expect(calls.single,[93050101,3,Region.cn,null]);
    expect(response['region'],'cn');
    expect(response['enemyHashes'],contains(db.gameData.questPhases[9305010103]!.enemyHash));
    await expectLater(host.request({'id':'bad','operation':'questVariants','questId':93050101,'phase':null,'region':'cn'}),throwsFormatException);
    expect(calls,hasLength(1));
    final wrong = await host.request({'id':'mismatch','operation':'questVariants','questId':93050101,'phase':2,'region':'cn'}).then<Object?>((v)=>v,onError:(Object e)=>e);
    expect(wrong,isA<StateError>());
  });
  test('cancel releases the queue even if the previous download never resolves', () async {
    final waiting = Completer<QuestPhase?>(), entered = Completer<void>();
    var calls = 0;
    final host = HostSimulationHost(gameData:()=>db.gameData,loadQuest:(id,phase,region,hash) {
      if (calls++ == 0) { entered.complete(); return waiting.future; }
      return Future.value(db.gameData.questPhases[9305010103]);
    });
    final lookup = {'operation':'questVariants','questId':93050101,'phase':3,'region':'jp'};
    final first = host.request({...lookup,'id':'first'});
    final rejected = expectLater(first,throwsStateError);
    await entered.future;
    await host.request({'operation':'cancel','id':'cancel'});
    final next = await host.request({...lookup,'id':'second'}).timeout(const Duration(seconds:2));
    expect(next['questId'],93050101);
    waiting.complete(db.gameData.questPhases[9305010103]);
    await rejected;
  });
}
