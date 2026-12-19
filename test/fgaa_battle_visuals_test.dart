import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/fgaa/catalog.dart';
import 'package:chaldea/fgaa/simulation_host.dart';
import 'package:chaldea/models/models.dart';

void main() {
  test('classifyHostSkillTarget classifies non-targeted, ally, choice, np-type, transform, and orderChange skills', () {
    final selfSkill = NiceSkill(
      id: 1,
      name: 'Charisma',
      functions: [NiceFunction(funcId: 1, funcType: FuncType.addState, funcTargetType: FuncTargetType.ptAll)],
    );
    expect(classifyHostSkillTarget(selfSkill).targetMode, 'none');
    expect(classifyHostSkillTarget(selfSkill).needsAlly, isFalse);

    final allySkill = NiceSkill(
      id: 2,
      name: 'Hero Creation',
      functions: [NiceFunction(funcId: 2, funcType: FuncType.addState, funcTargetType: FuncTargetType.ptOne)],
    );
    expect(classifyHostSkillTarget(allySkill).targetMode, 'ally');
    expect(classifyHostSkillTarget(allySkill).needsAlly, isTrue);

    final orderChange = NiceSkill(
      id: 3,
      name: 'Order Change',
      functions: [NiceFunction(funcId: 3, funcType: FuncType.replaceMember, funcTargetType: FuncTargetType.ptselectOneSub)],
    );
    final ocMeta = classifyHostSkillTarget(orderChange);
    expect(ocMeta.targetMode, 'order_change');
    expect(ocMeta.isOrderChange, isTrue);

    final choice2 = NiceSkill(
      id: 4,
      name: 'Dual Choice',
      script: SkillScript(
        SelectAddInfo: [
          SkillSelectAddInfo(btn: [SkillSelectAddInfoBtn(name: 'Option A'), SkillSelectAddInfoBtn(name: 'Option B')]),
        ],
      ),
    );
    final c2Meta = classifyHostSkillTarget(choice2);
    expect(c2Meta.targetMode, 'choice2');
    expect(c2Meta.choiceOptions, ['Option A', 'Option B']);

    final choice3 = NiceSkill(
      id: 5,
      name: 'Triple Choice',
      script: SkillScript(
        SelectAddInfo: [
          SkillSelectAddInfo(btn: [
            SkillSelectAddInfoBtn(name: 'Quick'),
            SkillSelectAddInfoBtn(name: 'Arts'),
            SkillSelectAddInfoBtn(name: 'Buster'),
          ]),
        ],
      ),
    );
    expect(classifyHostSkillTarget(choice3).targetMode, 'choice3');

    final npChange = NiceSkill(
      id: 6,
      name: 'NP Color Shift',
      functions: [
        NiceFunction(
          funcId: 6,
          funcType: FuncType.addState,
          funcTargetType: FuncTargetType.self,
          buffs: [Buff(id: 99, name: 'NP Type Change', detail: '', type: BuffType.tdTypeChange)],
        ),
      ],
    );
    expect(classifyHostSkillTarget(npChange).targetMode, 'np_type_change');

    final transform = NiceSkill(
      id: 7,
      name: 'Transform',
      functions: [NiceFunction(funcId: 7, funcType: FuncType.transformServant, funcTargetType: FuncTargetType.self)],
    );
    expect(classifyHostSkillTarget(transform).targetMode, 'transform');
  });

  test('HostSimulationHost questBattlePreview returns proxied background and stage enemy details', () async {
    final quest = QuestPhase(
      id: 94000101,
      phase: 1,
      name: 'Test Quest',
      battleBg: BattleBg(id: 10700),
      stages: [
        Stage(
          wave: 1,
          enemies: [
            QuestEnemy(
              deck: DeckType.enemy,
              deckId: 1,
              npcId: 20001,
              name: 'Skeleton',
              svt: BasicServant(
                id: 9930100,
                classId: 1,
                rarity: 1,
                face: 'https://static.atlasacademy.io/JP/Enemys/99301001.png',
              ),
              lv: 10,
              atk: 500,
              hp: 1414,
              deathRate: 500,
              criticalRate: 100,
              chargeTurn: 4,
              enemyScript: EnemyScript.fromJson({'shift': [20002]}),
            ),
          ],
        ),
      ],
    );
    final host = HostSimulationHost(
      gameData: () => GameData(),
      loadQuest: (id, phase, region, hash) async => quest,
      assetUrl: (url) => url.replaceFirst('https://static.atlasacademy.io', 'https://mirror.example.test'),
    );
    final result = await host.request({
      'id': 'preview-1',
      'operation': 'questBattlePreview',
      'questId': 94000101,
      'phase': 1,
      'region': 'cn',
    });
    expect(result['battleBgUrl'], 'https://mirror.example.test/JP/Back/back10700_1344_626.png');
    final stages = result['stages'] as List;
    expect(stages.length, 1);
    final enemies = (stages.first as Map)['enemies'] as List;
    expect(enemies.length, 1);
    final enemy = enemies.first as Map;
    expect(enemy['icon'], 'https://mirror.example.test/JP/Enemys/99301001.png');
    expect(enemy['classId'], 1);
    expect(enemy['hp'], 1414);
    expect(enemy['chargeTurn'], 4);
    expect(enemy['hpBars'], 2);
  });
}
