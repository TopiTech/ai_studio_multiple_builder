/// `{案1|案2|案3|案4}` 形式のブレース構文を解析し、
/// 送信対象ペインへバリエーションプロンプトを割り当てるユーティリティ。
class PromptVariationUtils {
  const PromptVariationUtils._();

  static const int defaultMaxCombinations = 64;

  static bool containsVariationSyntax(String template) {
    final trimmed = template.trim();
    if (trimmed.isEmpty) return false;
    final tokens = _tokenizeTemplate(template);
    if (!tokens.any((t) => t.choices.toSet().length > 1)) {
      return false;
    }
    final deduped = [
      for (final token in tokens)
        _PromptToken(token.choices.toSet().toList(growable: false)),
    ];
    return _hasAtLeastTwoDistinctExpansions(deduped);
  }

  static bool _hasAtLeastTwoDistinctExpansions(List<_PromptToken> tokens) {
    var prefixes = <String>{''};
    for (var tokenIndex = 0; tokenIndex < tokens.length; tokenIndex++) {
      final isLastToken = tokenIndex == tokens.length - 1;
      final choices = tokens[tokenIndex].choices;
      if (isLastToken) {
        final distinct = <String>{};
        for (final prefix in prefixes) {
          for (final choice in choices) {
            final normalized = '$prefix$choice'.trim();
            if (normalized.isEmpty) continue;
            distinct.add(normalized);
            if (distinct.length >= 2) return true;
          }
        }
        return false;
      }
      final next = <String>{};
      for (final prefix in prefixes) {
        for (final choice in choices) {
          next.add('$prefix$choice');
          // Keep bounded even on degenerate multi-group templates; distinct
          // final outputs are still checked before exhausting combinations.
          if (next.length >= defaultMaxCombinations) break;
        }
        if (next.length >= defaultMaxCombinations) break;
      }
      prefixes = next;
    }
    return false;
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
    return _expandTokens(tokens, trimmed, maxCombinations: maxCombinations);
  }

  static List<String> _expandTokens(
    List<_PromptToken> tokens,
    String trimmedFallback, {
    required int maxCombinations,
  }) {
    if (!tokens.any((t) => t.choices.length > 1)) {
      final literal = tokens.map((t) => t.choices.first).join().trim();
      return [literal.isEmpty ? trimmedFallback : literal];
    }

    var results = <String>[''];
    final safeCap = maxCombinations < 1 ? 1 : maxCombinations;
    for (var tokenIndex = 0; tokenIndex < tokens.length; tokenIndex++) {
      final isLastToken = tokenIndex == tokens.length - 1;
      var choices = tokens[tokenIndex].choices;
      if (tokens.length == 1) {
        choices = choices
            .map((choice) => choice.trim())
            .where((choice) => choice.isNotEmpty)
            .toList(growable: false);
        if (choices.isEmpty) return [trimmedFallback];
      }
      final next = <String>[];
      for (final prefix in results) {
        for (final choice in choices) {
          final candidate = '$prefix$choice';
          if (isLastToken) {
            final normalized = candidate.trim();
            if (normalized.isEmpty) continue;
            next.add(normalized);
          } else {
            next.add(candidate);
          }
          if (next.length >= safeCap) break;
        }
        if (next.length >= safeCap) break;
      }
      results = next;
    }

    return results.isEmpty ? [trimmedFallback] : results;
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

  /// Precomputes closing `}` indices for every `{` that has at least one `|`
  /// at the same brace depth, guaranteeing strictly O(n) tokenization even on
  /// inputs such as `'{' * 50000` or `'{a' * 20000 + '}'`.
  static Map<int, int> _findValidChoiceGroupEnds(String input) {
    final openStack = <int>[];
    final hasPipeAtDepth = <bool>[];
    final groupEnds = <int, int>{};

    var i = 0;
    while (i < input.length) {
      final ch = input.codeUnitAt(i);
      if (ch == 0x5C && i + 1 < input.length) {
        final next = input.codeUnitAt(i + 1);
        if (next == 0x7B || next == 0x7D || next == 0x7C || next == 0x5C) {
          i += 2;
          continue;
        }
      }
      if (ch == 0x7B) {
        openStack.add(i);
        hasPipeAtDepth.add(false);
      } else if (ch == 0x7C) {
        if (hasPipeAtDepth.isNotEmpty) {
          hasPipeAtDepth[hasPipeAtDepth.length - 1] = true;
        }
      } else if (ch == 0x7D) {
        if (openStack.isNotEmpty) {
          final openIdx = openStack.removeLast();
          final sawPipe = hasPipeAtDepth.removeLast();
          if (sawPipe) {
            groupEnds[openIdx] = i;
          }
        }
      }
      i++;
    }
    return groupEnds;
  }

  static List<_PromptToken> _tokenizeTemplate(String input) {
    final groupEnds = _findValidChoiceGroupEnds(input);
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
        final endIdx = groupEnds[i];
        if (endIdx != null) {
          flushLiteral();
          tokens.add(_PromptToken(_readChoiceGroup(input, i + 1, endIdx)));
          i = endIdx + 1;
          continue;
        }
      }

      literal.write(ch);
      i++;
    }
    flushLiteral();
    return tokens;
  }

  static List<String> _readChoiceGroup(
    String input,
    int contentStart,
    int endIndex,
  ) {
    final choices = <String>[];
    final current = StringBuffer();
    var depth = 0;
    var i = contentStart;

    while (i < endIndex) {
      final ch = input[i];
      if (ch == r'\' && i + 1 < endIndex) {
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
      } else if (ch == '}') {
        depth--;
        current.write(ch);
      } else if (ch == '|' && depth == 0) {
        choices.add(current.toString());
        current.clear();
      } else {
        current.write(ch);
      }
      i++;
    }
    choices.add(current.toString());
    return choices;
  }
}

class _PromptToken {
  const _PromptToken(this.choices);
  final List<String> choices;
}
