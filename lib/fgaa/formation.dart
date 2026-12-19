import '../app/battle/models/battle.dart';
import '../models/models.dart';

class HostFormationIssue {
  final String path;
  final String code;
  const HostFormationIssue(this.path, this.code);
  Map<String, dynamic> toJson() => {'path': path, 'code': code};
}

class HostFormationResolution {
  final List<PlayerSvtData?> party;
  final MysticCodeData? mysticCode;
  final List<HostFormationIssue> issues;
  const HostFormationResolution(this.party, this.mysticCode, this.issues);
  bool get ready => issues.isEmpty;
}

/// Resolve only loaded IDs, never download or substitute a same-name entity.
/// Missing values produce field paths; no upstream growth defaults count as confirmation.
HostFormationResolution resolveHostFormation(GameData data, Map<String, dynamic> raw) {
  final issues = <HostFormationIssue>[];
  void issue(String path, String code) => issues.add(HostFormationIssue(path, code));
  int? number(dynamic value, String path, int min, int max) {
    if (value is! int || value < min || value > max) {
      issue(path, value == null ? 'unconfirmed' : 'invalid_value'); return null;
    }
    return value;
  }
  List<int>? vector(dynamic value, String path, int size, int min, int max) {
    if (value is! List || value.length != size) { issue(path, 'invalid_shape'); return null; }
    final values = [for (var i = 0; i < size; i++) number(value[i], '$path.$i', min, max)];
    return values.any((n) => n == null) ? null : values.cast<int>();
  }
  final party = List<PlayerSvtData?>.filled(6, null);
  if (!data.isValid) return HostFormationResolution(party, null, [const HostFormationIssue('data', 'data_unavailable')]);
  final slots = raw['slots'];
  final support = raw['supportSlot'];
  if (raw['version'] != 1 || slots is! List || slots.length != 6 || support is! int || support < 0 || support > 5) {
    return HostFormationResolution(party, null, [const HostFormationIssue('formation', 'invalid_shape')]);
  }
  if (raw.keys.any((k) => !{'version', 'slots', 'supportSlot', 'mysticCode'}.contains(k))) issue('formation', 'unsupported_fields');
  bool foundEmpty = false;
  for (var index = 0; index < 6; index++) {
    final slot = slots[index], path = 'formation.slots.$index';
    if (slot is! Map<String, dynamic>) { issue(path, 'invalid_shape'); continue; }
    if (slot.keys.any((k) => !{'svtId', 'ceId', 'lv', 'limitCount', 'tdLv', 'atkFou', 'hpFou', 'ceLv',
      'ceLimitBreak', 'skillLvs', 'skillIds', 'tdId', 'appendLvs', 'cardStrengthens', 'bondLv', 'commandCodeIds', 'transformId', 'fixedAtk', 'fixedHp', 'customPassives', 'allowedExtraSkillIds', 'extraPassiveIds', 'classBoardSquares', 'grandClassBoardSquares', 'classStatistics', 'grandSvt', 'grandBondEquipSkillChange', 'bondEquip', 'rewardEquip'}.contains(k))) issue(path, 'unsupported_fields');
    if (slot['svtId'] == null) {
      foundEmpty = true;
      if (index == support) issue('$path.svtId', 'support_missing');
      continue;
    }
    if (foundEmpty) issue(path, 'gap_before_member'); // Upstream compacts gaps; do not silently remap FGA slots.
    final baseSvt = data.servantsById[slot['svtId']];
    if (baseSvt == null) { issue('$path.svtId', 'unknown_id'); continue; }
    final allowedTransform = baseSvt.script?.transformInfo?.saveTransform ?? 0;
    final selectedTransform = slot['transformId'];
    if (allowedTransform != 0 && selectedTransform == null) {
      issue('$path.transformId', 'unconfirmed'); continue;
    }
    if (selectedTransform != null && (selectedTransform is! int ||
        (selectedTransform != 0 && selectedTransform != allowedTransform))) {
      issue('$path.transformId', 'invalid_value'); continue;
    }
    final transformed = selectedTransform is int && selectedTransform > 0;
    final svt = transformed ? data.servantsById[selectedTransform] : baseSvt;
    if (svt == null) { issue('$path.transformId', 'unknown_id'); continue; }
    final startIssues = issues.length;
    final grand = slot['grandSvt'] ?? false;
    if (grand is! bool) issue('$path.grandSvt', 'invalid_value');
    if (grand == true && !data.grandGraphDetails.containsKey(svt.classId)) issue('$path.grandSvt', 'grand_class_unavailable');
    final lv = number(slot['lv'], '$path.lv', 1, svt.atkGrowth.length < 120 ? svt.atkGrowth.length : 120);
    final ascension = number(slot['limitCount'], '$path.limitCount', 0, 4);
    final tdLv = number(slot['tdLv'], '$path.tdLv', 1, 5);
    final atkFou = number(slot['atkFou'], '$path.atkFou', 0, 2000);
    final hpFou = number(slot['hpFou'], '$path.hpFou', 0, 2000);
    final fixedAtk = slot['fixedAtk'] == null ? null : number(slot['fixedAtk'], '$path.fixedAtk', 0, 2147483647);
    final fixedHp = slot['fixedHp'] == null ? null : number(slot['fixedHp'], '$path.fixedHp', 0, 2147483647);
    final bondLv = number(slot['bondLv'], '$path.bondLv', 0, kBondLvMax);
    final codeIds = vector(slot['commandCodeIds'], '$path.commandCodeIds', 5, 0, 9007199254740991);
    final codes = <CommandCode?>[];
    if (codeIds != null) for (var card = 0; card < codeIds.length; card++) {
      final id = codeIds[card];
      final code = id == 0 ? null : data.commandCodesById[id];
      if (id != 0 && code == null) issue('$path.commandCodeIds.$card', 'unknown_id');
      codes.add(code);
    }
    final skillLvs = vector(slot['skillLvs'], '$path.skillLvs', 3, 1, 10);
    final appendLvs = vector(slot['appendLvs'], '$path.appendLvs', 5, 0, 10);
    final cards = vector(slot['cardStrengthens'], '$path.cardStrengthens', 5, 0, 500);
    final skillIds = vector(slot['skillIds'], '$path.skillIds', 3, 1, 9007199254740991);
    final skills = <NiceSkill?>[];
    for (var skill = 0; skill < 3; skill++) {
      final choices = svt.groupedActiveSkills[skill + 1] ?? [];
      final selected = skillIds == null ? null : choices.where((s) => s.id == skillIds[skill]).firstOrNull;
      if (skillIds != null && selected == null) issue('$path.skillIds.$skill', 'skill_not_owned_by_servant');
      skills.add(selected);
    }
    final tdId = number(slot['tdId'], '$path.tdId', 1, 9007199254740991);
    final td = svt.groupedNoblePhantasms.values.expand((v) => v).where((n) => n.id == tdId).firstOrNull;
    if (tdId != null && td == null) issue('$path.tdId', 'np_not_owned_by_servant');
    SvtEquipData equip = SvtEquipData();
    if (slot['ceId'] != null) {
      final ce = data.craftEssencesById[slot['ceId']];
      if (ce == null) issue('$path.ceId', 'unknown_id');
      final level = number(slot['ceLv'], '$path.ceLv', 1, ce?.lvMax ?? 100);
      final limitBreak = slot['ceLimitBreak'];
      if (limitBreak is! bool) issue('$path.ceLimitBreak', 'unconfirmed');
      if (ce != null && level != null && limitBreak is bool) {
        equip = SvtEquipData(ce: ce, lv: level, limitBreak: limitBreak);
      }
    }
    SvtEquipData extraEquip(String key) {
      final rawEquip = slot[key];
      if (rawEquip == null) return SvtEquipData();
      if (rawEquip is! Map<String, dynamic> || rawEquip.keys.any((k) => !{'id', 'level', 'limitBreak'}.contains(k))) {
        issue('$path.$key', 'invalid_shape'); return SvtEquipData();
      }
      if (rawEquip['id'] == null) return SvtEquipData();
      if (grand != true) issue('$path.$key', 'extra_equip_requires_grand');
      final ce = data.craftEssencesById[rawEquip['id']];
      if (ce == null) issue('$path.$key.id', 'unknown_id');
      final level = number(rawEquip['level'], '$path.$key.level', 1, ce?.lvMax ?? 100);
      final mlb = rawEquip['limitBreak'];
      if (mlb is! bool) issue('$path.$key.limitBreak', 'unconfirmed');
      if (ce == null || level == null || mlb is! bool) return SvtEquipData();
      return SvtEquipData(ce: ce, lv: level, limitBreak: mlb);
    }
    final bondEquip = extraEquip('bondEquip'), rewardEquip = extraEquip('rewardEquip');
    final bondConversion = slot['grandBondEquipSkillChange'] ?? false;
    if (bondConversion is! bool) issue('$path.grandBondEquipSkillChange', 'invalid_value');
    if (bondConversion == true && (grand != true || bondEquip.ce == null)) {
      issue('$path.grandBondEquipSkillChange', 'grand_bond_conversion_requires_equip');
    }
    ClassBoard? boardFor(int classId) => data.classBoards.values.where((b) => b.classes.any((c) => c.classId == classId)).firstOrNull;
    final baseBoard=boardFor(svt.classId);
    final grandClass=data.grandGraphDetails[svt.classId]?.grandClassId;
    final grandBoard=grandClass==null?null:boardFor(grandClass);
    List<int> squares(String key, ClassBoard? board) {
      final value=slot.containsKey(key)?slot[key]:<int>[];
      if(value is! List || value.any((id)=>id is! int || id<=0) || value.toSet().length!=value.length) {
        issue('$path.$key','invalid_value');return [];
      }
      final allowed=board?.getSkillSquares().map((s)=>s.id).toSet()??<int>{};
      for(final id in value) { if(!allowed.contains(id)) issue('$path.$key','class_board_square_unavailable'); }
      return value.cast<int>();
    }
    final ordinarySquares=squares('classBoardSquares',baseBoard), grandSquares=squares('grandClassBoardSquares',grandBoard);
    if(grandSquares.isNotEmpty && grand!=true) issue('$path.grandClassBoardSquares','class_board_requires_grand');
    final statistics=<ClassStatisticsInfo>[];
    final rawStats=slot.containsKey('classStatistics')?slot['classStatistics']:<dynamic>[];
    final seenStats=<String>{};
    if(rawStats is! List) { issue('$path.classStatistics','invalid_shape'); }
    else { for(final stat in rawStats) {
      if(stat is! Map<String,dynamic> || stat.keys.any((k)=>!{'classId','type','typeVal'}.contains(k)) ||
        stat['classId'] is! int || !data.classBoards.values.any((b)=>b.classes.any((c)=>c.classId==stat['classId'])) ||
        stat['type'] is! int || ClassStatisticsType.fromId(stat['type'])==null ||
        stat['typeVal'] is! int || stat['typeVal']<0 || stat['typeVal']>2147483647 || !seenStats.add("${stat['classId']}:${stat['type']}")) {
        issue('$path.classStatistics','invalid_value');continue;
      }
      statistics.add(ClassStatisticsInfo(classId:stat['classId'],type:stat['type'],typeVal:stat['typeVal']));
    }}
    final customPassives=<BaseSkill>[], customLevels=<int>[];
    final rawCustom=slot.containsKey('customPassives')?slot['customPassives']:<dynamic>[];
    final customIds=<int>{};
    if(rawCustom is! List) issue('$path.customPassives','invalid_shape');
    else for(var n=0;n<rawCustom.length;n++) {
      final value=rawCustom[n], field='$path.customPassives.$n';
      if(value is! Map<String,dynamic> || value.keys.any((k)=>!{'id','level'}.contains(k)) || value['id'] is! int || value['id']<=0 || !customIds.add(value['id'])) {
        issue(field,'invalid_value');continue;
      }
      final skill=data.baseSkills[value['id']];
      if(skill==null) {issue('$field.id','unknown_id');continue;}
      final level=number(value['level'],'$field.level',1,skill.maxLv);
      if(level!=null) {customPassives.add(skill);customLevels.add(level);}
    }
    final rawAllowedIds=slot.containsKey('allowedExtraSkillIds')?slot['allowedExtraSkillIds']:<int>[];
    final allowedIds=<int>{};
    if(rawAllowedIds is! List || rawAllowedIds.any((id)=>id is! int || id<=0) || rawAllowedIds.toSet().length!=rawAllowedIds.length) {
      issue('$path.allowedExtraSkillIds','invalid_value');
    } else {
      for(final id in rawAllowedIds) {
        final eligible=data.constData.svtAllowedExtraPassives.any((r)=>r.skillId==id &&
          (r.svtIds.contains(0)||r.svtIds.contains(svt.id)) &&
          (!r.fromPassive||svt.extraPassive.any((s)=>s.id==id)));
        if(!eligible) issue('$path.allowedExtraSkillIds','allowed_extra_skill_unavailable');
        else if(!data.baseSkills.containsKey(id)) issue('$path.allowedExtraSkillIds','unknown_id');
        else allowedIds.add(id as int);
      }
    }
    final rawExtraIds=slot.containsKey('extraPassiveIds')?slot['extraPassiveIds']:<int>[];
    final extraPassives=<NiceSkill>[];
    if(rawExtraIds is! List || rawExtraIds.any((id)=>id is! int || id<=0) || rawExtraIds.toSet().length!=rawExtraIds.length) {
      issue('$path.extraPassiveIds','invalid_value');
    } else {
      for(final id in rawExtraIds) {
        final skill=svt.extraPassive.where((s)=>s.id==id).firstOrNull;
        if(skill==null) issue('$path.extraPassiveIds','extra_passive_not_owned');
        else extraPassives.add(skill);
      }
    }
    if (issues.length != startIssues) continue;
    party[index] = PlayerSvtData.svt(baseSvt)
      ..transformVal = transformed..transformSvt = transformed ? svt : null
      ..lv = lv!..limitCount = ascension!..tdLv = tdLv!..atkFou = atkFou!..hpFou = hpFou!
      ..customPassives = customPassives..customPassiveLvs = customLevels
      ..allowedExtraSkills = allowedIds
      ..extraPassives = extraPassives
      ..grandSvt = grand as bool..equip2 = bondEquip..equip3 = rewardEquip
      ..classBoardData.grandBondEquipSkillChange = bondConversion as bool
      ..classBoardData.classBoardSquares = ordinarySquares
      ..classBoardData.grandClassBoardSquares = grandSquares
      ..classBoardData.classStatistics = statistics
      ..fixedAtk = fixedAtk..fixedHp = fixedHp
      ..bondLv = bondLv!
      ..commandCodes = codes
      ..skillLvs = skillLvs!..appendLvs = appendLvs!..cardStrengthens = cards!
      ..skills = skills..td = td..equip1 = equip
      ..supportType = index == support ? SupportSvtType.friend : SupportSvtType.none;
  }
  if (party.every((p) => p == null) && issues.isEmpty) issue('formation.slots', 'party_empty');
  MysticCodeData? master;
  final mystic = raw['mysticCode'];
  if (mystic is! Map<String, dynamic>) issue('formation.mysticCode', 'invalid_shape');
  else if (mystic['id'] != null) {
    final code = data.mysticCodes[mystic['id']];
    if (code == null) issue('formation.mysticCode.id', 'unknown_id');
    final level = number(mystic['level'], 'formation.mysticCode.level', 1, 10);
    if (code != null && level != null) master = MysticCodeData()..mysticCode = code..level = level;
  }
  return HostFormationResolution(party, master, issues);
}

/// The upstream engine applies allowedExtraSkills directly. Check quest permission
/// before creating any battle so an imported configuration cannot bypass it.
List<HostFormationIssue> validateHostAllowedSkills(GameData data, HostFormationResolution formation, int eventId) {
  final issues=<HostFormationIssue>[];
  for(var index=0;index<formation.party.length;index++) {
    final actor=formation.party[index];
    if(actor==null) continue;
    final groups=<int>{};
    for(final id in actor.allowedExtraSkills) {
      final rule=data.constData.svtAllowedExtraPassives.where((r)=>r.skillId==id && r.eventId==eventId &&
        (r.svtIds.contains(0)||r.svtIds.contains(actor.dispSvt?.id)) &&
        (!r.fromPassive||actor.dispSvt!.extraPassive.any((s)=>s.id==id))).firstOrNull;
      final path='formation.slots.$index.allowedExtraSkillIds';
      if(rule==null) issues.add(HostFormationIssue(path,'allowed_extra_skill_wrong_event'));
      else if(!groups.add(rule.groupId)) issues.add(HostFormationIssue(path,'allowed_extra_skill_group_conflict'));
    }
  }
  return issues;
}
