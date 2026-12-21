import 'dart:convert';

import 'package:flutter/foundation.dart';

/// 学科目录树中的单个叶子章节（可用于创建题库筛选与智能增量同步范围选择）。
class BankCatalogChapter {
  const BankCatalogChapter({
    required this.id,
    required this.title,
    required this.subjectId,
    required this.subjectTitle,
    this.entryId = '',
    this.entryName = '',
    this.count,
    this.existsLocally = true,
  });

  final String id;
  final String title;
  final String subjectId;
  final String subjectTitle;
  final String entryId;
  final String entryName;
  final int? count;
  final bool existsLocally;

  /// 在跨入口场景下唯一标识章节；无入口时退回章节 ID。
  String get selectionKey => entryId.isEmpty ? id : '$entryId:$id';
}

/// 学科目录树中的单门学科及其全部章节。
class BankCatalogSubject {
  const BankCatalogSubject({
    required this.id,
    required this.title,
    this.entryId = '',
    this.entryName = '',
    required this.chapters,
  });

  final String id;
  final String title;
  final String entryId;
  final String entryName;
  final List<BankCatalogChapter> chapters;

  String get selectionKey => entryId.isEmpty ? id : '$entryId:$id';

  int get totalCount =>
      chapters.fold(0, (sum, chapter) => sum + (chapter.count ?? 0));

  int get missingChapterCount =>
      chapters.where((chapter) => !chapter.existsLocally).length;
}

/// 智能增量同步范围：支持整个题库、任意多个学科、以及具体到单个章节。
class SmartSyncScope {
  const SmartSyncScope({
    this.subjectIds = const <String>{},
    this.chapterIds = const <String>{},
  });

  static const wholeBank = SmartSyncScope();

  final Set<String> subjectIds;
  final Set<String> chapterIds;

  bool get isWholeBank => subjectIds.isEmpty && chapterIds.isEmpty;

  /// 仅选中单个完整学科（与旧版单科设置保持兼容）。
  String? get singleSubjectId =>
      subjectIds.length == 1 && chapterIds.isEmpty ? subjectIds.first : null;

  String? toScopeKey() {
    if (isWholeBank) return null;
    if (singleSubjectId != null) {
      return jsonEncode({'subject_id': singleSubjectId});
    }
    final subjects = subjectIds.toList()..sort();
    final chapters = chapterIds.toList()..sort();
    return jsonEncode({'subject_ids': subjects, 'chapter_ids': chapters});
  }

  String toJsonString() {
    final subjects = subjectIds.toList()..sort();
    final chapters = chapterIds.toList()..sort();
    return jsonEncode({'subjects': subjects, 'chapters': chapters});
  }

  static SmartSyncScope? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final subjects = <String>{
        for (final item in (decoded['subjects'] as List? ?? const []))
          if (item != null && item.toString().isNotEmpty) item.toString(),
      };
      final chapters = <String>{
        for (final item in (decoded['chapters'] as List? ?? const []))
          if (item != null && item.toString().isNotEmpty) item.toString(),
      };
      return SmartSyncScope(
        subjectIds: Set.unmodifiable(subjects),
        chapterIds: Set.unmodifiable(chapters),
      );
    } catch (_) {
      return null;
    }
  }

  String describe(List<BankCatalogSubject> catalog) {
    if (isWholeBank) return '整个题库';
    final subjectMap = <String, String>{
      for (final subject in catalog) subject.id: subject.title,
    };
    final parts = <String>[];
    if (subjectIds.isNotEmpty) {
      if (subjectIds.length == 1) {
        final sid = subjectIds.first;
        parts.add(subjectMap[sid] ?? '1 个学科');
      } else {
        parts.add('${subjectIds.length} 个学科');
      }
    }
    if (chapterIds.isNotEmpty) {
      parts.add('${chapterIds.length} 个章节');
    }
    return parts.join(' + ');
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SmartSyncScope &&
          setEquals(subjectIds, other.subjectIds) &&
          setEquals(chapterIds, other.chapterIds);

  @override
  int get hashCode => Object.hash(
    Object.hashAll(subjectIds.toList()..sort()),
    Object.hashAll(chapterIds.toList()..sort()),
  );
}

/// 创建题库时的精细章节筛选结果。
class BankCreationChapterFilter {
  const BankCreationChapterFilter({
    required this.selectedChapterKeys,
    required this.selectedChapterIds,
    required this.subjectNames,
    required this.totalChapterCount,
    this.fullSubjectIds = const <String>{},
    this.partialChapterIds = const <String>{},
  });

  /// 以 `entryId:chapterId` 为键的精确勾选集合。
  final Set<String> selectedChapterKeys;

  /// 纯章节 ID 集合（便于兜底匹配）。
  final Set<String> selectedChapterIds;

  /// 完整勾选的学科 ID（用于初始化部分题库的默认增量同步范围）。
  final Set<String> fullSubjectIds;

  /// 仅勾选了部分章节的章节 ID（用于初始化部分题库的默认增量同步范围）。
  final Set<String> partialChapterIds;

  /// 涉及的学科名称列表（按出现顺序去重）。
  final List<String> subjectNames;

  /// 该身份完整目录的总章节数。
  final int totalChapterCount;

  int get selectedCount => selectedChapterKeys.length;

  bool get isPartial =>
      selectedCount > 0 &&
      (totalChapterCount <= 0 || selectedCount < totalChapterCount);

  SmartSyncScope toSmartSyncScope() {
    if (!isPartial) return SmartSyncScope.wholeBank;
    if (fullSubjectIds.isNotEmpty || partialChapterIds.isNotEmpty) {
      return SmartSyncScope(
        subjectIds: Set.unmodifiable(fullSubjectIds),
        chapterIds: Set.unmodifiable(partialChapterIds),
      );
    }
    return SmartSyncScope(chapterIds: Set.unmodifiable(selectedChapterIds));
  }

  String get badgeText {
    if (subjectNames.length == 1) {
      return '${subjectNames.first} · $selectedCount章';
    }
    if (subjectNames.isNotEmpty) {
      return '${subjectNames.length}科 · $selectedCount章';
    }
    return '已选 $selectedCount 章';
  }

  String suggestedBankName(String baseName) {
    if (!isPartial) return baseName;
    if (subjectNames.length == 1) {
      return '$baseName · ${subjectNames.first}';
    }
    if (subjectNames.length == 2) {
      return '$baseName · ${subjectNames[0]}/${subjectNames[1]}';
    }
    if (subjectNames.length > 2) {
      return '$baseName（自选${subjectNames.length}科）';
    }
    return '$baseName（自选$selectedCount章）';
  }
}
