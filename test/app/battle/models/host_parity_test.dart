import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/app/battle/models/battle.dart';
import 'package:chaldea/models/models.dart';

import '../../../test_init.dart';

// Same scenario exercised through the Android and Windows embedded UI.
// Run this file unchanged against the pinned independent upstream export too.
void main() async {
  await initiateForTest();

  test('Tamamo Aria BAA brave chain and undo match both host UIs', () async {
    final battle = BattleData();
    await battle.init(db.gameData.questPhases[9305010103]!, [
      PlayerSvtData.id(406000)
        ..lv = 90
        ..tdLv = 1
        ..atkFou = 1000
        ..hpFou = 1000,
    ], null);
    final actor = battle.targetedPlayer!;
    final cards = actor.getCards();
    final buster = cards.firstWhere((c) => c.cardType == CardType.buster.value);
    final arts = cards.where((c) => c.cardType == CardType.arts.value).toList();
    expect(battle.targetedEnemy!.hp, 22713);
    await battle.playerTurn([CombatAction(actor, buster), CombatAction(actor, arts[0]), CombatAction(actor, arts[1])]);
    final result = {
      'enemyHp': battle.targetedEnemy!.hp,
      'np': actor.np,
      'stars': battle.criticalStars,
      'turn': battle.turnCount,
    };
    print('HOST_PARITY_RESULT=${jsonEncode(result)}');
    expect(result['enemyHp'], 1561);
    expect(result['np'], 2130);
    expect(battle.criticalStars, closeTo(10.396, 0.000001));
    expect(result['turn'], 2);
    battle.popSnapshot();
    expect(battle.targetedEnemy!.hp, 22713);
    expect(battle.targetedPlayer!.np, 0);
    expect(battle.criticalStars, 0);
    expect(battle.turnCount, 1);
  });
}
