import 'dart:convert';
import 'package:tuple/tuple.dart';
import '../app/battle/models/battle.dart';
import '../app/battle/interactions/_delegate.dart';
import '../models/models.dart';

/// A host-owned session over the real upstream engine. No UI/global battle is reused.
/// Callers must resolve and confirm party, skill/NP versions and environment first.
class HostSimulationSession {
  final String snapshotId;
  final BattleData battle;
  final int dataVersion;
  final String Function(String)? assetUrl;
  final List<Map<String, dynamic>> actions = [];
  final List<Map<String, dynamic>> trace = [];
  bool _busy = false;
  bool failed = false;
  int commandSpells;

  HostSimulationSession._(this.snapshotId, this.battle, this.dataVersion, this.commandSpells, this.assetUrl);

  static Future<HostSimulationSession> start({
    required String snapshotId,
    required QuestPhase quest,
    required List<PlayerSvtData?> party,
    required MysticCodeData? mysticCode,
    required BattleOptionsRuntime options,
    required int dataVersion,
    int commandSpells = 0,
    String Function(String)? assetUrl,
  }) async {
    if (snapshotId.isEmpty || snapshotId.length > 128 || party.length != 6 || dataVersion <= 0) {
      throw const FormatException('simulation_snapshot');
    }
    if (commandSpells < 0 || commandSpells > 3) throw const FormatException('command_spells');
    final battle = BattleData()..options = options.copy();
    // Headless execution must never guess an interactive branching choice.
    final delegate = BattleDelegate()
      ..actWeight = (_) async { throw UnsupportedError('act_weight_choice'); }
      ..skillActSelect = (_) async { throw UnsupportedError('skill_branch_choice'); }
      ..tdTypeChange = (_, _) async { throw UnsupportedError('np_type_choice'); }
      ..ptRandom = (_) async { throw UnsupportedError('random_target_choice'); }
      ..replaceMember = (_, _) async { throw UnsupportedError('order_change_choice'); };
    battle.delegate = delegate;
    battle.options.manualAllySkillTarget = false;
    await battle.init(QuestPhase.fromJson(quest.toJson()), party.map((p) => p?.copy()).toList(), mysticCode?.copy());
    return HostSimulationSession._(snapshotId, battle, dataVersion, commandSpells, assetUrl);
  }

  int _index(dynamic value, int count, String field) {
    if (value is! int || value < 0 || value >= count) throw FormatException(field);
    return value;
  }

  void _target(Map<String, dynamic> action) {
    if (action.containsKey('enemy')) {
      final index = _index(action['enemy'], battle.onFieldEnemies.length, 'enemy');
      if (battle.onFieldEnemies[index] == null) throw StateError('enemy_missing');
      battle.enemyTargetIndex = index;
    }
    if (action.containsKey('ally')) {
      final index = _index(action['ally'], battle.onFieldAllyServants.length, 'ally');
      if (battle.onFieldAllyServants[index] == null) throw StateError('ally_missing');
      battle.playerTargetIndex = index;
    }
  }

  /// Preserve FGA's dialog order in the trace while passing only the chosen
  /// branch to Chaldea. The actual skill controls availability, not the token.
  Future<void> _activateSelectedSkill(Map<String, dynamic> action, BattleServantData actor,
      BattleSkillInfoData info, Future<void> Function() activate) async {
    final targets = action['targets'];
    if (!action.containsKey('targets')) { await activate(); return; }
    if (targets is! List || targets.isEmpty || targets.length > 2 || action.containsKey('ally') ||
        targets.any((t) => t is! String)) throw const FormatException('skill_targets');
    final allies = targets.where((t) => RegExp(r'^[123]$').hasMatch(t)).toList();
    final choices = targets.where((t) => RegExp(r'^(Ch2[AB]|Ch3[ABC]|K|U|7|8|M)$').hasMatch(t)).toList();
    if (allies.length > 1 || choices.length != 1 || allies.length + choices.length != targets.length) {
      throw const FormatException('skill_targets');
    }
    if (choices.single == 'M') {
      // FGA's Transform target has no click location. It only waits for the
      // animation and updates its portrait tracker; the skill causes the change.
      // Keep the marker in the trace and let the real engine apply the skill.
      if (allies.isNotEmpty) _target({'ally':int.parse(allies.single)-1});
      await activate();
      return;
    }
    if (choices.single == '7' || choices.single == '8') {
      if (allies.isNotEmpty) _target({'ally':int.parse(allies.single)-1});
      final expectedActor = allies.isEmpty ? actor : battle.onFieldAllyServants[int.parse(allies.single)-1];
      final previous = battle.delegate!.tdTypeChange;
      var consumed = false;
      StateError? selectionError;
      battle.delegate!.tdTypeChange = (target, validIndexes) async {
        if (target == null || consumed || !identical(target, expectedActor) || validIndexes.length != 2) {
          throw selectionError = StateError('skill_choice_mismatch');
        }
        // Keep the same left-to-right order as upstream TdTypeChangeSelector.
        final indexes = validIndexes.toList();
        final metadata = target.getBaseTD()?.script?.selectTreasureDeviceInfo;
        final selection = metadata != null && target.tdLv > 0 && metadata.length >= target.tdLv
            ? metadata[target.tdLv - 1] : null;
        if (selection == null) {
          const order = [CardType.quick, CardType.arts, CardType.buster];
          indexes.sort((a,b)=>order.indexWhere((c)=>c.value==a).compareTo(order.indexWhere((c)=>c.value==b)));
        }
        consumed = true;
        return indexes[choices.single == '7' ? 0 : 1];
      };
      try {
        await activate();
        if (selectionError != null) throw selectionError!;
        if (!consumed) throw StateError('skill_choice_not_consumed');
      } finally { battle.delegate!.tdTypeChange = previous; }
      return;
    }
    final token = choices.single == 'K' ? 'Ch2A' : choices.single == 'U' ? 'Ch2B' : choices.single as String;
    final count = int.parse(token[2]), index = 'ABC'.indexOf(token[3]);
    final options = info.skillScript?.SelectAddInfo;
    if (options == null || info.skillLv < 1 || options.length < info.skillLv ||
        options[info.skillLv - 1].btn.length != count) throw StateError('skill_choice_mismatch');
    if (allies.isNotEmpty) _target({'ally':int.parse(allies.single)-1});
    final previous = battle.delegate!.skillActSelect;
    var consumed = false;
    StateError? selectionError;
    battle.delegate!.skillActSelect = (activator) async {
      if (consumed || !identical(activator, actor)) throw selectionError = StateError('skill_choice_mismatch');
      final button = options[info.skillLv - 1].btn[index];
      // Match upstream SkillActSelectDialog's OR condition for enabling a button.
      if (button.conds.every((c) => !BattleSkillInfoData.checkSkillScriptCondition(battle, actor, c.cond, c.value))) {
        throw selectionError = StateError('skill_choice_unavailable');
      }
      consumed = true;
      return index;
    };
    try {
      await activate();
      if (selectionError != null) throw selectionError!;
      if (!consumed) throw StateError('skill_choice_not_consumed');
    } finally { battle.delegate!.skillActSelect = previous; }
  }

  Future<Map<String, dynamic>> execute(Map<String, dynamic> action) async {
    if (_busy || failed) throw StateError(_busy ? 'simulation_busy' : 'simulation_failed');
    if (actions.length >= 1000) throw StateError('simulation_action_limit');
    if (battle.isBattleFinished) throw StateError('battle_finished');
    _busy = true;
    final logsBefore = battle.battleLogger.logs.length;
    final waveBefore = battle.waveCount, turnBefore = battle.turnCount;
    try {
      final type = action['type'];
      final allowed = switch (type) {
        'target' => {'type', 'enemy', 'ally'},
        'skill' => {'type', 'actor', 'skill', 'enemy', 'ally', 'targets'},
        'attack' => {'type', 'cards', 'enemy'},
        'orderChange' => {'type', 'starting', 'backup'},
        'commandSpell' => {'type', 'ally', 'effect'},
        _ => throw UnsupportedError('simulation_action:$type'),
      };
      if (action.keys.any((key) => !allowed.contains(key))) throw const FormatException('action_fields');
      _target(action);
      switch (type) {
        case 'commandSpell':
          if (action['effect'] != 'np' || !action.containsKey('ally')) throw const FormatException('command_spell_target');
          if (commandSpells <= 0) throw StateError('command_spells_exhausted');
          await battle.commandSpellReleaseNP();
          commandSpells--;
        case 'orderChange':
          final starting = _index(action['starting'], 3, 'starting');
          final backup = _index(action['backup'], battle.backupAllyServants.length, 'backup');
          final front = battle.onFieldAllyServants[starting], rear = battle.backupAllyServants[backup];
          final skills = battle.masterSkillInfo.indexed.where((entry) =>
            entry.$2.skill?.functions.any((f) => f.funcType == FuncType.replaceMember) == true).toList();
          if (front == null || rear == null || !front.canOrderChange() || skills.length != 1 ||
              skills.single.$2.chargeTurn > 0) throw StateError('order_change_unavailable');
          final previous = battle.delegate!.replaceMember;
          battle.delegate!.replaceMember = (_, _) async => Tuple2(front, rear);
          try { await battle.activateMysticCodeSkill(skills.single.$1); }
          finally { battle.delegate!.replaceMember = previous; }
        case 'target':
          if (!action.containsKey('enemy') && !action.containsKey('ally')) throw const FormatException('target_missing');
        case 'skill':
          final skill = _index(action['skill'], 3, 'skill');
          if (!action.containsKey('actor')) throw const FormatException('actor_missing');
          if (action['actor'] == null) {
            if (action.containsKey('targets')) throw const FormatException('master_skill_targets');
            if (skill >= battle.masterSkillInfo.length || battle.masterSkillInfo[skill].chargeTurn > 0 ||
                !battle.canUseMysticCodeSkillIgnoreCoolDown(skill)) throw StateError('master_skill_unavailable');
            await battle.activateMysticCodeSkill(skill);
          } else {
            final actor = _index(action['actor'], 3, 'actor');
            final svt = battle.onFieldAllyServants[actor];
            if (svt == null || skill >= svt.skillInfoList.length || svt.skillInfoList[skill].skill == null ||
                svt.skillInfoList[skill].chargeTurn > 0 || !battle.canUseSvtSkillIgnoreCoolDown(actor, skill) ||
                battle.isSkillCondFailed(actor, skill)) throw StateError('servant_skill_unavailable');
            await _activateSelectedSkill(action, svt, svt.skillInfoList[skill], () => battle.activateSvtSkill(actor, skill));
          }
        case 'attack':
          final cards = action['cards'];
          if (cards is! List || cards.isEmpty || cards.length > 3) throw const FormatException('cards');
          final selected = <CombatAction>[];
          final seen = <String>{};
          for (final row in cards) {
            if (row is! Map<String, dynamic> || row.keys.any((k) => !{'actor', 'card', 'critical'}.contains(k)) ||
                row['critical'] is! bool) throw const FormatException('card');
            final index = _index(row['actor'], 3, 'card_actor');
            final actor = battle.onFieldAllyServants[index];
            if (actor == null) throw StateError('card_actor_missing');
            final cardIndex = row['card'];
            final normalCards = actor.getCards();
            final card = cardIndex == 'np' ? actor.getNPCard() : normalCards[_index(cardIndex, normalCards.length, 'card_index')];
            if (card == null || !seen.add('$index:$cardIndex')) throw StateError('invalid_or_duplicate_card');
            if (cardIndex == 'np' && row['critical'] == true) throw const FormatException('np_critical');
            final combat = CombatAction(actor, card.copy()..critical = row['critical']);
            if (!combat.isValid(battle)) throw StateError('card_unavailable');
            selected.add(combat);
          }
          await battle.playerTurn(selected);
      }
      final logs = battle.battleLogger.logs.skip(logsBefore).map((e) => e.log).toList();
      if (logs.any((line) => line.startsWith('Cancel Action('))) throw StateError('action_cancelled');
      actions.add(jsonDecode(jsonEncode(action)) as Map<String, dynamic>);
      trace.add({'wave': waveBefore, 'turn': turnBefore, 'action': jsonDecode(jsonEncode(action)),
        'afterWave': battle.waveCount, 'afterTurn': battle.turnCount});
      return result();
    } catch (_) {
      // A partially evaluated branch cannot be continued as if it succeeded.
      failed = true;
      rethrow;
    } finally { _busy = false; }
  }

  String? _proxy(String? url) => url == null || url.isEmpty ? null : (assetUrl?.call(url) ?? url);

  Map<String, dynamic> result() => {
    'snapshotId': snapshotId, 'dataVersion': dataVersion, 'failed': failed,
    'wave': battle.waveCount, 'turn': battle.turnCount, 'totalTurns': battle.totalTurnCount,
    'won': battle.isBattleWin, 'finished': battle.isBattleFinished,
    'damageRandom': battle.options.random, 'probabilityThreshold': battle.options.threshold,
    'simulateEnemy': battle.options.simulateEnemy, 'simulateAi': battle.options.simulateAi,
    'stars': battle.criticalStars,
    'commandSpells': commandSpells,
    'masterSkillCooldowns': [for (final s in battle.masterSkillInfo) s.chargeTurn],
    'enemyCounts':[for(final stage in battle.niceQuest!.stages) stage.enemies.where((e)=>e.deck==DeckType.enemy).length],
    'cards': [for (final (index, actor) in battle.onFieldAllyServants.indexed) if (actor != null) ...[
      for (final (cardIndex, card) in actor.getCards().indexed)
        {'actor':index,'card':cardIndex,'cardType':card.cardType,'available':actor.canCommandCard(card)},
      if (actor.getNPCard() != null)
        {'actor':index,'card':'np','cardType':actor.getNPCard()!.cardType,'available':actor.canNP()},
    ]],
    'enemies': battle.onFieldEnemies.map((e) => e == null ? null : {
      'id': e.svtId,
      'hp': e.hp,
      'maxHp': e.maxHp,
      'charge': e.npLineCount,
      'maxCharge': e.niceEnemy?.chargeTurn ?? 0,
      'classId': e.logicalClassId,
      'hpBars': e.shiftCounts > 0 ? e.shiftCounts + 1 : 1,
      'buffIcons': [for (final b in e.battleBuff.shownBuffs.take(8)) if (_proxy(b.buff.icon) != null) _proxy(b.buff.icon)!],
    }).toList(),
    'allies': battle.onFieldAllyServants.map((e) => e == null ? null : {
      'id': e.svtId,
      'hp': e.hp,
      'maxHp': e.maxHp,
      'np': e.np,
      'skillCooldowns': [for (final s in e.skillInfoList) s.chargeTurn],
      'buffIcons': [for (final b in e.battleBuff.shownBuffs.take(12)) if (_proxy(b.buff.icon) != null) _proxy(b.buff.icon)!],
    }).toList(),
    'actions': jsonDecode(jsonEncode(actions)),
    'trace': jsonDecode(jsonEncode(trace)),
    'records': battle.recorder.toUploadRecords().map((e) => e.toJson()).toList(),
    'logs': battle.battleLogger.logs.map((e) => {'type': e.type.name, 'message': e.log}).toList(),
  };
}
