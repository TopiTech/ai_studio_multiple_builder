import 'app_settings.dart';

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
    return PromptTemplate(
      id: ModelParseUtils.tryString(map['id']) ?? '',
      title: ModelParseUtils.tryString(map['title']) ?? '',
      content: ModelParseUtils.tryString(map['content']) ?? '',
      category: ModelParseUtils.tryString(map['category']) ?? '',
      updatedAt: ModelParseUtils.dateTimeFromEpochMs(map['updated_at']),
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
    return PromptHistoryEntry(
      id: ModelParseUtils.tryString(map['id']) ?? '',
      prompt: ModelParseUtils.tryString(map['prompt']) ?? '',
      usedAt: ModelParseUtils.dateTimeFromEpochMs(map['used_at']),
    );
  }
}
