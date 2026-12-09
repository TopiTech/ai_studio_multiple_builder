/// ユーザーが保存するプロンプトテンプレートと送信履歴のモデル。
class PromptTemplate {
  const PromptTemplate({
    required this.id,
    required this.title,
    required this.content,
    this.category = '',
    required this.updatedAt,
  });

  final String id;
  final String title;
  final String content;
  final String category;
  final DateTime updatedAt;

  PromptTemplate copyWith({
    String? id,
    String? title,
    String? content,
    String? category,
    DateTime? updatedAt,
  }) {
    return PromptTemplate(
      id: id ?? this.id,
      title: title ?? this.title,
      content: content ?? this.content,
      category: category ?? this.category,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, Object?> toMap() {
    return {
      'id': id,
      'title': title,
      'content': content,
      'category': category,
      'updated_at': updatedAt.millisecondsSinceEpoch,
    };
  }

  factory PromptTemplate.fromMap(Map<String, Object?> map) {
    final rawUpdated = map['updated_at'];
    return PromptTemplate(
      id: map['id'] as String? ?? '',
      title: map['title'] as String? ?? '',
      content: map['content'] as String? ?? '',
      category: map['category'] as String? ?? '',
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        rawUpdated is num ? rawUpdated.toInt() : 0,
      ),
    );
  }
}

/// 送信済みプロンプトの履歴レコード。
class PromptHistoryEntry {
  const PromptHistoryEntry({
    required this.id,
    required this.prompt,
    required this.usedAt,
  });

  final String id;
  final String prompt;
  final DateTime usedAt;

  Map<String, Object?> toMap() {
    return {
      'id': id,
      'prompt': prompt,
      'used_at': usedAt.millisecondsSinceEpoch,
    };
  }

  factory PromptHistoryEntry.fromMap(Map<String, Object?> map) {
    final rawUsed = map['used_at'];
    return PromptHistoryEntry(
      id: map['id'] as String? ?? '',
      prompt: map['prompt'] as String? ?? '',
      usedAt: DateTime.fromMillisecondsSinceEpoch(
        rawUsed is num ? rawUsed.toInt() : 0,
      ),
    );
  }
}
