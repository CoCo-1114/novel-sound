import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'legado_http_tts_rule.dart';

/// A validated preview. Apply only against the same immutable store snapshot
/// the user reviewed. Only an explicit refresh can remove missing records.
class LegadoHttpTtsImport {
  LegadoHttpTtsImport._({
    required this.previous,
    required this.rules,
    required this.added,
    required this.updated,
    required this.removed,
    required this.addedVoices,
    required this.removedVoices,
    required this.resetEmotions,
    required this.clearsSelection,
    required this.firstImported,
  });

  final List<LegadoHttpTtsRule> previous;
  final List<LegadoHttpTtsRule> rules;
  final int added;
  final int updated;
  final int removed;
  final int addedVoices;
  final int removedVoices;
  final int resetEmotions;
  final bool clearsSelection;
  final LegadoHttpTtsRule firstImported;

  factory LegadoHttpTtsImport.refreshAll({
    required List<LegadoHttpTtsRule> previous,
    required String? selectedId,
    required Map<String, List<LegadoHttpTtsRule>> sources,
  }) {
    if (sources.isEmpty) throw const FormatException('没有可刷新的来源');
    var rules = previous;
    var added = 0,
        updated = 0,
        removed = 0,
        addedVoices = 0,
        removedVoices = 0,
        resetEmotions = 0;
    var clearsSelection = false;
    LegadoHttpTtsRule? first;
    for (final entry in sources.entries) {
      final plan = LegadoHttpTtsImport.plan(
        previous: rules,
        selectedId: selectedId,
        incoming: entry.value,
        refreshUrl: entry.key,
      );
      rules = plan.rules;
      added += plan.added;
      updated += plan.updated;
      removed += plan.removed;
      addedVoices += plan.addedVoices;
      removedVoices += plan.removedVoices;
      resetEmotions += plan.resetEmotions;
      clearsSelection |= plan.clearsSelection;
      first ??= plan.firstImported;
    }
    return LegadoHttpTtsImport._(
      previous: previous,
      rules: rules,
      added: added,
      updated: updated,
      removed: removed,
      addedVoices: addedVoices,
      removedVoices: removedVoices,
      resetEmotions: resetEmotions,
      clearsSelection: clearsSelection,
      firstImported: first!,
    );
  }

  factory LegadoHttpTtsImport.plan({
    required List<LegadoHttpTtsRule> previous,
    required String? selectedId,
    required List<LegadoHttpTtsRule> incoming,
    String? refreshUrl,
  }) {
    if (incoming.isEmpty) throw const FormatException('没有可导入的朗读规则');
    final next = {for (final rule in previous) rule.id: rule};
    final seen = <String>{};
    var added = 0;
    var updated = 0;
    var removed = 0;
    var addedVoices = 0;
    var removedVoices = 0;
    var resetEmotions = 0;
    var clearsSelection = false;
    for (final rule in incoming) {
      rule.validate();
      if (!seen.add(rule.id)) throw const FormatException('朗读规则 ID 重复');
      if (refreshUrl != null && rule.importUrl != refreshUrl) {
        throw const FormatException('刷新结果与规则来源不匹配');
      }
      final existing = next[rule.id];
      if (existing == null) {
        // External JSON may not grant itself permission to access the LAN.
        next[rule.id] = rule.copyWith(allowLocalTarget: false);
        added++;
        addedVoices += rule.speakers.length;
        continue;
      }
      if (existing.importUrl != rule.importUrl) {
        throw FormatException('「${existing.name}」与其他来源的规则 ID 相同，请先修改 ID');
      }
      final oldTones = existing.speakers.map((e) => e.id).toSet();
      final newTones = rule.speakers.map((e) => e.id).toSet();
      addedVoices += newTones.difference(oldTones).length;
      removedVoices += oldTones.difference(newTones).length;
      final tone = existing.activeSpeaker?.id;
      final removedTone = tone != null && !newTones.contains(tone);
      final emotion = existing.selectedEmotionTag;
      final removedEmotion =
          emotion != null && !rule.emotions.any((item) => item.id == emotion);
      if (removedEmotion) resetEmotions++;
      final sameRequest =
          rule.urlRule == existing.urlRule &&
          rule.contentType == existing.contentType &&
          mapEquals(rule.header, existing.header);
      final replacement = rule.copyWith(
        allowLocalTarget: sameRequest && existing.allowLocalTarget,
        selectedToneId:
            removedTone ||
                (existing.selectedToneId == null &&
                    tone == rule.speakers.firstOrNull?.id)
            ? null
            : tone,
        selectedEmotionTag: removedEmotion ? null : emotion,
      );
      if (jsonEncode(existing.toJson()) == jsonEncode(replacement.toJson())) {
        continue;
      }
      updated++;
      next[rule.id] = replacement;
      if (existing.id == selectedId && (!sameRequest || removedTone)) {
        clearsSelection = true;
      }
    }
    if (refreshUrl != null) {
      for (final rule in previous) {
        if (rule.importUrl == refreshUrl && !seen.contains(rule.id)) {
          removed++;
          removedVoices += rule.speakers.length;
          next.remove(rule.id);
          if (rule.id == selectedId) clearsSelection = true;
        }
      }
    }
    return LegadoHttpTtsImport._(
      previous: previous,
      rules: List.unmodifiable(next.values),
      added: added,
      updated: updated,
      removed: removed,
      addedVoices: addedVoices,
      removedVoices: removedVoices,
      resetEmotions: resetEmotions,
      clearsSelection: clearsSelection,
      firstImported: next[incoming.first.id]!,
    );
  }
}
