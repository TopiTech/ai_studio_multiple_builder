/// `{案1|案2|案3|案4}` 形式のブレース構文を解析し、
/// 送信対象ペインへバリエーションプロンプトを割り当てるユーティリティ。
class PromptVariationUtils {
  const PromptVariationUtils._();

  static const int defaultMaxCombinations = 64;

  static bool containsVariationSyntax(String template) {
    return expand(template).length > 1;
  }

  /// ブレース構文 `{a|b|c}` を展開し、バリエーション文字列のリストを返す。
  /// バリエーション構文がない場合は `[template.trim()]`（空文字時は空リスト）を返す。
  static List<String> expand(
    String template, {
    int maxCombinations = defaultMaxCombinations,
  }) {
    final trimmed = template.trim();
    if (trimmed.isEmpty) return const [];

    final tokens = _tokenizeTemplate(template);
    if (!tokens.any((t) => t.choices.length > 1)) {
      final literal = tokens.map((t) => t.choices.first).join().trim();
      return [literal.isEmpty ? trimmed : literal];
    }

    var results = <String>[''];
    final safeCap = maxCombinations < 1 ? 1 : maxCombinations;
    for (final token in tokens) {
      final next = <String>[];
      for (final prefix in results) {
        for (final choice in token.choices) {
          next.add('$prefix$choice');
          if (next.length >= safeCap) break;
        }
        if (next.length >= safeCap) break;
      }
      results = next;
    }

    final normalized = <String>[];
    for (final entry in results) {
      final t = entry.trim();
      if (t.isNotEmpty) {
        normalized.add(t);
      }
    }
    return normalized.isEmpty ? [trimmed] : normalized;
  }

  /// 選択済みターゲットペイン [targets] の順でプロンプトを割り当てる。
  /// 候補数がペイン数より少ない場合はラウンドロビンで割り当てる。
  static Map<int, String> assignPromptsToPanes({
    required String template,
    required List<int> targets,
    required bool enabled,
    int maxCombinations = defaultMaxCombinations,
    int startOffset = 0,
  }) {
    if (targets.isEmpty) return const {};
    final basePrompt = template.trim();
    if (!enabled) {
      return {for (final pane in targets) pane: basePrompt};
    }
    final expanded = expand(template, maxCombinations: maxCombinations);
    if (expanded.isEmpty) {
      return {for (final pane in targets) pane: basePrompt};
    }
    final safeOffset = startOffset < 0 ? 0 : startOffset;
    final result = <int, String>{};
    for (var i = 0; i < targets.length; i++) {
      result[targets[i]] = expanded[(safeOffset + i) % expanded.length];
    }
    return result;
  }

  static bool hasDistinctPanePrompts(Map<int, String> assignments) {
    if (assignments.length <= 1) return false;
    return assignments.values.toSet().length > 1;
  }

  static List<_PromptToken> _tokenizeTemplate(String input) {
    final tokens = <_PromptToken>[];
    final literal = StringBuffer();
    var i = 0;

    void flushLiteral() {
      if (literal.isEmpty) return;
      tokens.add(_PromptToken([literal.toString()]));
      literal.clear();
    }

    while (i < input.length) {
      final ch = input[i];
      if (ch == r'\' && i + 1 < input.length) {
        final next = input[i + 1];
        if (next == '{' || next == '}' || next == '|' || next == r'\') {
          literal.write(next);
          i += 2;
          continue;
        }
      }

      if (ch == '{') {
        final parsed = _tryReadChoiceGroup(input, i);
        if (parsed != null) {
          flushLiteral();
          tokens.add(_PromptToken(parsed.choices));
          i = parsed.nextIndex;
          continue;
        }
      }

      literal.write(ch);
      i++;
    }
    flushLiteral();
    return tokens;
  }

  static ({List<String> choices, int nextIndex})? _tryReadChoiceGroup(
    String input,
    int startIndex,
  ) {
    final choices = <String>[];
    final current = StringBuffer();
    var sawPipe = false;
    var depth = 0;
    var i = startIndex + 1;

    while (i < input.length) {
      final ch = input[i];
      if (ch == r'\' && i + 1 < input.length) {
        final next = input[i + 1];
        if (next == '{' || next == '}' || next == '|' || next == r'\') {
          current.write(next);
          i += 2;
          continue;
        }
      }
      if (ch == '{') {
        depth++;
        current.write(ch);
        i++;
        continue;
      }
      if (ch == '}') {
        if (depth == 0) {
          if (!sawPipe) return null;
          choices.add(current.toString());
          return (choices: choices, nextIndex: i + 1);
        }
        depth--;
        current.write(ch);
        i++;
        continue;
      }
      if (ch == '|' && depth == 0) {
        sawPipe = true;
        choices.add(current.toString());
        current.clear();
        i++;
        continue;
      }
      current.write(ch);
      i++;
    }
    return null;
  }
}

class _PromptToken {
  const _PromptToken(this.choices);
  final List<String> choices;
}
