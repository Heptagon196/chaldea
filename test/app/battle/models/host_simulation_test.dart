import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/fgaa/simulation.dart';
import 'package:chaldea/fgaa/simulation_host.dart';
import 'package:chaldea/app/battle/models/battle.dart';
import 'package:chaldea/models/models.dart';
import '../../../test_init.dart';

void main() async {
  await initiateForTest();
  Future<HostSimulationSession> create() => HostSimulationSession.start(
    snapshotId: 'confirmed-test-snapshot', dataVersion: db.gameData.version.timestamp,
    quest: db.gameData.questPhases[9305010103]!,
    party: [PlayerSvtData.id(406000)..lv=90..tdLv=1..atkFou=1000..hpFou=1000, null, null, null, null, null],
    mysticCode: null, options: BattleOptionsRuntime(),
  );
  test('host session runs the same real BAA scenario as upstream parity test', () async {
    final session = await create();
    final actor = session.battle.targetedPlayer!;
    final cards = actor.getCards();
    final buster = cards.indexWhere((c) => c.cardType == CardType.buster.value);
    final arts = cards.indexed.where((c) => c.$2.cardType == CardType.arts.value).map((c) => c.$1).toList();
    final result = await session.execute({'type':'attack','cards':[
      for (final index in [buster, arts[0], arts[1]]) {'actor':0,'card':index,'critical':false},
    ]});
    expect((result['enemies'] as List).first['hp'], 1561);
    expect((result['allies'] as List).first['np'], 2130);
    expect(result['stars'], closeTo(10.396, 0.000001));
    expect(result['turn'], 2);
    expect(result['snapshotId'], 'confirmed-test-snapshot');
    expect(result['records'], isNotEmpty);
    expect(result['won'], false);
    expect(result['failed'], false);
    expect((result['trace'] as List).single['wave'], 1);
    expect((result['trace'] as List).single['turn'], 1);
    expect((result['trace'] as List).single['afterTurn'], 2);
    ((result['actions'] as List).single['cards'] as List).clear();
    expect(((session.result()['actions'] as List).single['cards'] as List), hasLength(3));
  });
  test('command spell uses upstream NP effect on the chosen ally and cannot exceed the confirmed budget', () async {
    final session = await HostSimulationSession.start(
      snapshotId:'command-spell',dataVersion:db.gameData.version.timestamp,
      quest:db.gameData.questPhases[9305010103]!,
      party:[PlayerSvtData.id(406000)..lv=90,PlayerSvtData.id(504500)..lv=90,null,null,null,null],
      mysticCode:null,options:BattleOptionsRuntime(),commandSpells:1,
    );
    final result=await session.execute({'type':'commandSpell','effect':'np','ally':1});
    expect(session.battle.onFieldAllyServants[0]!.np,0);
    expect(session.battle.onFieldAllyServants[1]!.np,10000);
    expect(result['commandSpells'],0);
    expect(session.trace.single['action'],{'type':'commandSpell','effect':'np','ally':1});
    expect(session.battle.turnCount,1);
    await expectLater(session.execute({'type':'commandSpell','effect':'np','ally':0}),throwsStateError);
    expect(session.battle.onFieldAllyServants[0]!.np,0);
    expect(session.trace,hasLength(1));
    expect(session.failed,true);
  });
  test('a command spell without an explicit target is never assigned automatically', () async {
    final session=await create();
    await expectLater(session.execute({'type':'commandSpell','effect':'np'}),throwsFormatException);
    expect(session.trace,isEmpty);
    expect(session.battle.onFieldAllyServants[0]!.np,0);
  });
  test('unavailable NP is rejected without advancing and a failed session cannot continue', () async {
    final session = await create();
    await expectLater(session.execute({'type':'attack','cards':[{'actor':0,'card':'np','critical':false}]}), throwsStateError);
    expect(session.battle.turnCount, 1);
    expect(session.failed, true);
    expect(session.actions, isEmpty);
    await expectLater(session.execute({'type':'target','enemy':0}), throwsStateError);
  });
  test('unsupported and duplicate-card actions never become successful records', () async {
    final first = await create();
    await expectLater(first.execute({'type':'unrepresentable'}), throwsUnsupportedError);
    expect(first.actions, isEmpty);
    final second = await create();
    await expectLater(second.execute({'type':'attack','cards':[
      {'actor':0,'card':0,'critical':false}, {'actor':0,'card':0,'critical':false},
    ]}), throwsStateError);
    expect(second.battle.turnCount, 1);
  });
  test('original mystic code skill performs an explicit front/back exchange', () async {
    final master = MysticCodeData()..mysticCode = db.gameData.mysticCodes[20]!..level = 10;
    final session = await HostSimulationSession.start(
      snapshotId: 'order-change', dataVersion: db.gameData.version.timestamp,
      quest: db.gameData.questPhases[9305010103]!,
      party: [for (final id in [406000, 504500, 100100, 500300, 604200, 503900]) PlayerSvtData.id(id)..lv=90],
      mysticCode: master, options: BattleOptionsRuntime(),
    );
    final front = session.battle.onFieldAllyServants[0]!.svtId;
    final rear = session.battle.backupAllyServants[1]!.svtId;
    await session.execute({'type':'orderChange','starting':0,'backup':1});
    expect(session.battle.onFieldAllyServants[0]!.svtId, rear);
    expect(session.battle.backupAllyServants[1]!.svtId, front);
    expect(session.trace.single['action']['type'], 'orderChange');
  });
  test('explicit FGA branches execute real two/three-option skills and enforce availability', () async {
    Future<HostSimulationSession> branch(int svtId, int skillId, int slot) async {
      final player=PlayerSvtData.id(svtId)..lv=90;
      player.skills[slot]=db.gameData.servantsById[svtId]!.skills.firstWhere((s)=>s.id==skillId);
      return HostSimulationSession.start(snapshotId:'branch-$svtId',dataVersion:db.gameData.version.timestamp,
        quest:db.gameData.questPhases[9305010103]!,party:[player,null,null,null,null,null],
        mysticCode:null,options:BattleOptionsRuntime());
    }
    final branchEffects=<String>{};
    for(final token in ['Ch3A','Ch3B','Ch3C']) {
      final session=await branch(603800,2379350,2);
      final action={'type':'skill','actor':0,'skill':2,'targets':[token]};
      final result=await session.execute(action);
      expect(result['failed'],false);
      expect(session.trace.single['action'],action);
      expect(session.battle.onFieldAllyServants[0]!.skillInfoList[2].chargeTurn,greaterThan(0));
      final effects=session.battle.onFieldAllyServants[0]!.battleBuff.validBuffs;
      expect(effects, isNotEmpty);
      branchEffects.add(effects.map((e)=>e.buff.id).join(','));
    }
    expect(branchEffects,hasLength(3));
    for(final token in ['Ch2A','Ch2B','K','U']) {
      final session=await branch(2501100,2189551,0);
      session.battle.criticalStars=10;
      await session.execute({'type':'skill','actor':0,'skill':0,'targets':[token]});
      expect(session.battle.criticalStars,token=='Ch2B'||token=='U'?0:10);
    }
    final unavailable=await branch(2501100,2189551,0);
    unavailable.battle.criticalStars=0;
    await expectLater(unavailable.execute({'type':'skill','actor':0,'skill':0,'targets':['Ch2B']}),throwsStateError);
    expect(unavailable.trace,isEmpty);
    for(final targets in [null,[],['Ch3A'],['Ch2A','Ch2B'],['1','1','Ch2A']]) {
      final invalid=await branch(2501100,2189551,0);
      await expectLater(invalid.execute({'type':'skill','actor':0,'skill':0,'targets':targets}),throwsA(anyOf(isA<FormatException>(),isA<StateError>())));
      expect(invalid.trace,isEmpty);
    }
  });

  test('Emiya explicit left and right choices change the actual NP card and preserve the FGA token', () async {
    for (final token in ['7','8']) {
      final servant=db.gameData.servantsById[200100]!;
      final player=PlayerSvtData.id(200100)..lv=80..tdLv=1;
      player.skills[2]=servant.skills.firstWhere((s)=>s.id==754650);
      player.td=servant.noblePhantasms.firstWhere((t)=>t.id==200102);
      final session=await HostSimulationSession.start(snapshotId:'np-choice-$token',dataVersion:db.gameData.version.timestamp,
        quest:db.gameData.questPhases[9305010103]!,party:[player,null,null,null,null,null],
        mysticCode:null,options:BattleOptionsRuntime());
      final action={'type':'skill','actor':0,'skill':2,'targets':[token]};
      await session.execute(action);
      expect(session.battle.onFieldAllyServants[0]!.getNPCard()!.cardType,
        token=='7'?CardType.arts.value:CardType.buster.value);
      expect(session.trace.single['action'],action);
      expect(session.failed,false);
    }
    final mismatch=await create();
    await expectLater(mismatch.execute({'type':'skill','actor':0,'skill':0,'targets':['7']}),throwsStateError);
    expect(mismatch.trace,isEmpty);
    expect(mismatch.failed,true);
  });
  test('FGA M marker preserves real Melusine transformation without inventing a selection', () async {
    final servant=db.gameData.servantsById[304800]!;
    final player=PlayerSvtData.id(304800)..lv=90..limitCount=2..tdLv=1;
    player.skills[2]=servant.skills.firstWhere((s)=>s.id==888550);
    player.td=servant.noblePhantasms.firstWhere((t)=>t.id==304801);
    final session=await HostSimulationSession.start(snapshotId:'transform-marker',dataVersion:db.gameData.version.timestamp,
      quest:db.gameData.questPhases[9305010103]!,party:[player,null,null,null,null,null],
      mysticCode:null,options:BattleOptionsRuntime());
    expect(session.battle.onFieldAllyServants[0]!.getNPCard()!.cardType,CardType.arts.value);
    final action={'type':'skill','actor':0,'skill':2,'targets':['M']};
    await session.execute(action);
    final actor=session.battle.onFieldAllyServants[0]!;
    expect(actor.playerSvtData!.limitCount,3);
    expect(actor.getNPCard()!.cardType,CardType.buster.value);
    expect(actor.np,10000);
    expect(session.trace.single['action'],action);
    expect(player.limitCount,2,reason:'Confirmed source formation is not mutated');
    expect(session.failed,false);
  });
  test('M respects current form and Ptolemaios reversible skill variants', () async {
    for(final scenario in [
      (304800,888575,304802,3,3,CardType.buster,0),
      (205000,2281650,205001,2,3,CardType.arts,3000),
      (205000,2281675,205002,3,1,CardType.buster,0),
    ]) {
      final (id,skillId,tdId,before,after,card,np)=scenario;
      final servant=db.gameData.servantsById[id]!;
      final player=PlayerSvtData.id(id)..lv=90..limitCount=before..tdLv=1;
      player.skills[2]=servant.skills.firstWhere((s)=>s.id==skillId);
      player.td=servant.noblePhantasms.firstWhere((t)=>t.id==tdId);
      final session=await HostSimulationSession.start(snapshotId:'marker-$skillId',dataVersion:db.gameData.version.timestamp,
        quest:db.gameData.questPhases[9305010103]!,party:[player,null,null,null,null,null],
        mysticCode:null,options:BattleOptionsRuntime());
      await session.execute({'type':'skill','actor':0,'skill':2,'targets':['M']});
      final actor=session.battle.onFieldAllyServants[0]!;
      expect(actor.playerSvtData!.limitCount,after);
      expect(actor.getNPCard()!.cardType,card.value);
      expect(actor.np,np);
      expect(session.trace.single['action']['targets'],['M']);
      expect(player.limitCount,before);
    }
  });
  test('real random effects stop with an explicit host error and no successful trace', () async {
    for(final scenario in [(300800,308550,'act_weight_choice'),(704600,2231449,'random_target_choice')]) {
      final (id,skillId,code)=scenario;
      final servant=db.gameData.servantsById[id]!;
      final player=PlayerSvtData.id(id)..lv=90;
      player.skills[0]=servant.skills.firstWhere((s)=>s.id==skillId);
      final session=await HostSimulationSession.start(snapshotId:'random-$skillId',dataVersion:db.gameData.version.timestamp,
        quest:db.gameData.questPhases[9305010103]!,party:[player,PlayerSvtData.id(406000)..lv=90,null,null,null,null],
        mysticCode:null,options:BattleOptionsRuntime());
      await expectLater(session.execute({'type':'skill','actor':0,'skill':0}),throwsA(
        isA<UnsupportedError>().having(hostSimulationErrorCode,'host code',code)));
      expect(session.failed,true);
      expect(session.trace,isEmpty);
      expect(session.actions,isEmpty);
      await expectLater(session.execute({'type':'target','enemy':0}),throwsStateError);
    }
    expect(hostSimulationErrorCode(UnsupportedError('internal detail')),'simulation_failed');
  });
}
