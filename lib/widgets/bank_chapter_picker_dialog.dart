import 'package:flutter/material.dart';

import '../models/bank_catalog_selection.dart';
import 'bank_action_button.dart';

/// 智能增量同步的范围选择弹窗：支持整个题库、任意多学科以及展开到具体章节多选，
/// 并支持一键拉取远端目录以识别并定向补拉本地缺失章节。
Future<SmartSyncScope?> showSmartSyncScopeDialog(
  BuildContext context, {
  required String bankName,
  required List<BankCatalogSubject> initialCatalog,
  required SmartSyncScope initialScope,
  Future<List<BankCatalogSubject>> Function()? onLoadRemoteCatalog,
}) {
  return showDialog<SmartSyncScope>(
    context: context,
    builder: (ctx) => _SmartSyncScopeDialog(
      bankName: bankName,
      initialCatalog: initialCatalog,
      initialScope: initialScope,
      onLoadRemoteCatalog: onLoadRemoteCatalog,
    ),
  );
}

/// 创建题库时的精细「学科 → 章节」筛选弹窗。
Future<BankCreationChapterFilter?> showBankCreationChapterPickerDialog(
  BuildContext context, {
  required String identityName,
  required Future<List<BankCatalogSubject>> Function() loadCatalog,
  BankCreationChapterFilter? initialFilter,
}) {
  return showDialog<BankCreationChapterFilter>(
    context: context,
    builder: (ctx) => _BankCreationChapterPickerDialog(
      identityName: identityName,
      loadCatalog: loadCatalog,
      initialFilter: initialFilter,
    ),
  );
}

class _SmartSyncScopeDialog extends StatefulWidget {
  const _SmartSyncScopeDialog({
    required this.bankName,
    required this.initialCatalog,
    required this.initialScope,
    this.onLoadRemoteCatalog,
  });

  final String bankName;
  final List<BankCatalogSubject> initialCatalog;
  final SmartSyncScope initialScope;
  final Future<List<BankCatalogSubject>> Function()? onLoadRemoteCatalog;

  @override
  State<_SmartSyncScopeDialog> createState() => _SmartSyncScopeDialogState();
}

class _SmartSyncScopeDialogState extends State<_SmartSyncScopeDialog> {
  late List<BankCatalogSubject> _catalog = widget.initialCatalog;
  late bool _wholeBank = widget.initialScope.isWholeBank;
  final Set<String> _selectedChapterIds = <String>{};
  final Set<String> _unmatchedSubjectIds = <String>{};
  final Set<String> _expandedSubjectIds = <String>{};
  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  bool _loadingRemote = false;
  bool _remoteLoaded = false;
  String? _remoteError;

  @override
  void initState() {
    super.initState();
    _applyScopeToSelection(widget.initialScope, _catalog);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _applyScopeToSelection(
    SmartSyncScope scope,
    List<BankCatalogSubject> catalog,
  ) {
    _selectedChapterIds.clear();
    _unmatchedSubjectIds.clear();
    if (scope.isWholeBank) return;
    final catalogSubjectIds = {for (final s in catalog) s.id};
    for (final sid in scope.subjectIds) {
      if (!catalogSubjectIds.contains(sid)) {
        _unmatchedSubjectIds.add(sid);
      }
    }
    for (final subject in catalog) {
      final wholeSubject = scope.subjectIds.contains(subject.id);
      for (final chapter in subject.chapters) {
        if (wholeSubject || scope.chapterIds.contains(chapter.id)) {
          _selectedChapterIds.add(chapter.id);
        }
      }
    }
    for (final cid in scope.chapterIds) {
      _selectedChapterIds.add(cid);
    }
  }

  SmartSyncScope _buildScope() {
    if (_wholeBank) return SmartSyncScope.wholeBank;
    final subjectIds = <String>{..._unmatchedSubjectIds};
    final chapterIds = <String>{};
    final accountedChapterIds = <String>{};
    for (final subject in _catalog) {
      if (subject.chapters.isEmpty) continue;
      final selectedInSubject = [
        for (final c in subject.chapters)
          if (_selectedChapterIds.contains(c.id)) c.id,
      ];
      if (selectedInSubject.isEmpty) continue;
      if (selectedInSubject.length == subject.chapters.length) {
        subjectIds.add(subject.id);
      } else {
        chapterIds.addAll(selectedInSubject);
      }
      accountedChapterIds.addAll(selectedInSubject);
    }
    for (final cid in _selectedChapterIds) {
      if (!accountedChapterIds.contains(cid)) {
        chapterIds.add(cid);
      }
    }
    if (subjectIds.isEmpty && chapterIds.isEmpty) {
      return SmartSyncScope.wholeBank;
    }
    return SmartSyncScope(
      subjectIds: Set.unmodifiable(subjectIds),
      chapterIds: Set.unmodifiable(chapterIds),
    );
  }

  Future<void> _loadRemote() async {
    final loader = widget.onLoadRemoteCatalog;
    if (loader == null || _loadingRemote) return;
    final previousScope = _buildScope();
    setState(() {
      _loadingRemote = true;
      _remoteError = null;
    });
    try {
      final remote = await loader();
      if (!mounted) return;
      setState(() {
        _catalog = remote;
        _remoteLoaded = true;
        _loadingRemote = false;
        _applyScopeToSelection(previousScope, remote);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingRemote = false;
        _remoteError = '$error';
      });
    }
  }

  void _selectMissingOnly() {
    final missing = <String>{};
    final expand = <String>{};
    for (final subject in _catalog) {
      for (final chapter in subject.chapters) {
        if (!chapter.existsLocally) {
          missing.add(chapter.id);
          expand.add(subject.id);
        }
      }
    }
    setState(() {
      _wholeBank = false;
      _unmatchedSubjectIds.clear();
      _selectedChapterIds
        ..clear()
        ..addAll(missing);
      _expandedSubjectIds.addAll(expand);
    });
  }

  int get _missingTotal =>
      _catalog.fold(0, (sum, s) => sum + s.missingChapterCount);

  List<BankCatalogSubject> get _filteredCatalog {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _catalog;
    final result = <BankCatalogSubject>[];
    for (final subject in _catalog) {
      final subjectMatch = subject.title.toLowerCase().contains(q);
      if (subjectMatch) {
        result.add(subject);
        continue;
      }
      final matchedChapters = [
        for (final chapter in subject.chapters)
          if (chapter.title.toLowerCase().contains(q)) chapter,
      ];
      if (matchedChapters.isNotEmpty) {
        result.add(
          BankCatalogSubject(
            id: subject.id,
            title: subject.title,
            entryId: subject.entryId,
            entryName: subject.entryName,
            chapters: matchedChapters,
          ),
        );
      }
    }
    return result;
  }

  void _toggleSubject(BankCatalogSubject subject) {
    final allSelected =
        subject.chapters.isNotEmpty &&
        subject.chapters.every((c) => _selectedChapterIds.contains(c.id));
    setState(() {
      _wholeBank = false;
      if (allSelected) {
        for (final c in subject.chapters) {
          _selectedChapterIds.remove(c.id);
        }
      } else {
        for (final c in subject.chapters) {
          _selectedChapterIds.add(c.id);
        }
      }
    });
  }

  void _toggleChapter(BankCatalogChapter chapter) {
    setState(() {
      _wholeBank = false;
      if (!_selectedChapterIds.add(chapter.id)) {
        _selectedChapterIds.remove(chapter.id);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final filtered = _filteredCatalog;
    final missingTotal = _missingTotal;
    final previewScope = _buildScope();
    final canConfirm =
        _wholeBank ||
        _selectedChapterIds.isNotEmpty ||
        _unmatchedSubjectIds.isNotEmpty;

    return AlertDialog(
      title: Text('${widget.bankName} · 智能同步范围'),
      content: SizedBox(
        width: 520,
        height: (MediaQuery.sizeOf(context).height * 0.66).clamp(320.0, 620.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '支持整个题库、多学科或具体章节增量同步；范围保存在本机。',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('整个题库（全部学科与章节）'),
              value: _wholeBank,
              onChanged: (v) => setState(() {
                _wholeBank = v == true;
              }),
            ),
            if (widget.onLoadRemoteCatalog != null) ...[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: _loadingRemote ? null : _loadRemote,
                    icon: _loadingRemote
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.cloud_sync_outlined, size: 18),
                    label: Text(
                      _remoteLoaded ? '刷新远端目录' : '加载远端目录（含缺失章节）',
                    ),
                  ),
                  if (missingTotal > 0)
                    ActionChip(
                      avatar: const Icon(Icons.playlist_add_rounded, size: 18),
                      label: Text('仅选本地缺失章节 ($missingTotal)'),
                      onPressed: _selectMissingOnly,
                    ),
                  if (!_wholeBank && _selectedChapterIds.isNotEmpty)
                    TextButton(
                      onPressed: () => setState(() {
                        _selectedChapterIds.clear();
                        _unmatchedSubjectIds.clear();
                      }),
                      child: const Text('清空已选'),
                    ),
                ],
              ),
              if (_remoteError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    '远端目录加载失败：$_remoteError',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
            ],
            const SizedBox(height: 8),
            TextField(
              controller: _searchController,
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search, size: 20),
                hintText: '搜索学科或章节…',
                border: const OutlineInputBorder(),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清除搜索',
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _query = '');
                        },
                      ),
              ),
              onChanged: (value) => setState(() => _query = value),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: filtered.isEmpty
                  ? const Center(child: Text('暂无匹配的学科或章节'))
                  : ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (context, index) {
                        final subject = filtered[index];
                        final selectedCount = subject.chapters
                            .where((c) => _selectedChapterIds.contains(c.id))
                            .length;
                        final bool? triValue = _wholeBank
                            ? false
                            : selectedCount == 0
                            ? false
                            : selectedCount == subject.chapters.length
                            ? true
                            : null;
                        final expanded =
                            _query.trim().isNotEmpty ||
                            _expandedSubjectIds.contains(subject.id);
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: CheckboxListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    controlAffinity:
                                        ListTileControlAffinity.leading,
                                    tristate: true,
                                    value: triValue,
                                    title: Text(
                                      subject.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    subtitle: Text(
                                      '${subject.chapters.length} 章 · ${subject.totalCount} 题'
                                      '${subject.missingChapterCount > 0 ? ' · 缺 ${subject.missingChapterCount} 章' : ''}',
                                      style: theme.textTheme.bodySmall,
                                    ),
                                    onChanged: (_) => _toggleSubject(subject),
                                  ),
                                ),
                                IconButton(
                                  tooltip: expanded ? '收起章节' : '展开章节',
                                  icon: Icon(
                                    expanded
                                        ? Icons.expand_less
                                        : Icons.expand_more,
                                  ),
                                  onPressed: () => setState(() {
                                    if (!_expandedSubjectIds.add(subject.id)) {
                                      _expandedSubjectIds.remove(subject.id);
                                    }
                                  }),
                                ),
                              ],
                            ),
                            if (expanded)
                              Padding(
                                padding: const EdgeInsets.only(left: 24),
                                child: Column(
                                  children: [
                                    for (final chapter in subject.chapters)
                                      CheckboxListTile(
                                        dense: true,
                                        contentPadding: EdgeInsets.zero,
                                        controlAffinity:
                                            ListTileControlAffinity.leading,
                                        value:
                                            !_wholeBank &&
                                            _selectedChapterIds.contains(
                                              chapter.id,
                                            ),
                                        title: Row(
                                          children: [
                                            Expanded(
                                              child: Text(
                                                chapter.title,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style:
                                                    theme.textTheme.bodyMedium,
                                              ),
                                            ),
                                            if (!chapter.existsLocally) ...[
                                              const SizedBox(width: 6),
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: theme
                                                      .colorScheme
                                                      .errorContainer,
                                                  borderRadius:
                                                      BorderRadius.circular(10),
                                                ),
                                                child: Text(
                                                  '缺失',
                                                  style: theme
                                                      .textTheme
                                                      .labelSmall
                                                      ?.copyWith(
                                                        color: theme
                                                            .colorScheme
                                                            .onErrorContainer,
                                                      ),
                                                ),
                                              ),
                                            ],
                                            if (chapter.count != null) ...[
                                              const SizedBox(width: 6),
                                              Text(
                                                '${chapter.count}题',
                                                style:
                                                    theme.textTheme.labelSmall,
                                              ),
                                            ],
                                          ],
                                        ),
                                        onChanged: (_) =>
                                            _toggleChapter(chapter),
                                      ),
                                  ],
                                ),
                              ),
                            const Divider(height: 1),
                          ],
                        );
                      },
                    ),
            ),
            const SizedBox(height: 8),
            Text(
              '当前范围：${previewScope.describe(_catalog)}',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: canConfirm
              ? () => Navigator.of(context).pop(previewScope)
              : null,
          child: const Text('开始同步'),
        ),
      ],
    );
  }
}

class _BankCreationChapterPickerDialog extends StatefulWidget {
  const _BankCreationChapterPickerDialog({
    required this.identityName,
    required this.loadCatalog,
    this.initialFilter,
  });

  final String identityName;
  final Future<List<BankCatalogSubject>> Function() loadCatalog;
  final BankCreationChapterFilter? initialFilter;

  @override
  State<_BankCreationChapterPickerDialog> createState() =>
      _BankCreationChapterPickerDialogState();
}

class _BankCreationChapterPickerDialogState
    extends State<_BankCreationChapterPickerDialog> {
  late Future<List<BankCatalogSubject>> _future;
  List<BankCatalogSubject>? _catalog;
  final Set<String> _selectedKeys = <String>{};
  final Set<String> _expandedKeys = <String>{};
  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<List<BankCatalogSubject>> _load() async {
    final data = await widget.loadCatalog();
    if (!_initialized) {
      _initialized = true;
      _catalog = data;
      final initial = widget.initialFilter;
      if (initial != null && initial.selectedChapterKeys.isNotEmpty) {
        for (final subject in data) {
          for (final chapter in subject.chapters) {
            if (initial.selectedChapterKeys.contains(chapter.selectionKey) ||
                initial.selectedChapterIds.contains(chapter.id)) {
              _selectedKeys.add(chapter.selectionKey);
            }
          }
        }
      } else {
        for (final subject in data) {
          for (final chapter in subject.chapters) {
            _selectedKeys.add(chapter.selectionKey);
          }
        }
      }
      if (mounted) setState(() {});
    }
    return data;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<BankCatalogSubject> _filtered(List<BankCatalogSubject> catalog) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return catalog;
    final out = <BankCatalogSubject>[];
    for (final subject in catalog) {
      if (subject.title.toLowerCase().contains(q) ||
          subject.entryName.toLowerCase().contains(q)) {
        out.add(subject);
        continue;
      }
      final matched = [
        for (final chapter in subject.chapters)
          if (chapter.title.toLowerCase().contains(q)) chapter,
      ];
      if (matched.isNotEmpty) {
        out.add(
          BankCatalogSubject(
            id: subject.id,
            title: subject.title,
            entryId: subject.entryId,
            entryName: subject.entryName,
            chapters: matched,
          ),
        );
      }
    }
    return out;
  }

  BankCreationChapterFilter _buildFilter(List<BankCatalogSubject> catalog) {
    final keys = <String>{};
    final ids = <String>{};
    final fullSubjectIds = <String>{};
    final partialChapterIds = <String>{};
    final subjectNames = <String>[];
    final seenNames = <String>{};
    var totalChapters = 0;
    for (final subject in catalog) {
      totalChapters += subject.chapters.length;
      final pickedInSubject = <String>[];
      for (final chapter in subject.chapters) {
        if (_selectedKeys.contains(chapter.selectionKey)) {
          keys.add(chapter.selectionKey);
          ids.add(chapter.id);
          pickedInSubject.add(chapter.id);
        }
      }
      if (pickedInSubject.isNotEmpty) {
        if (pickedInSubject.length == subject.chapters.length) {
          fullSubjectIds.add(subject.id);
        } else {
          partialChapterIds.addAll(pickedInSubject);
        }
        if (seenNames.add(subject.title)) {
          subjectNames.add(subject.title);
        }
      }
    }
    return BankCreationChapterFilter(
      selectedChapterKeys: Set.unmodifiable(keys),
      selectedChapterIds: Set.unmodifiable(ids),
      fullSubjectIds: Set.unmodifiable(fullSubjectIds),
      partialChapterIds: Set.unmodifiable(partialChapterIds),
      subjectNames: List.unmodifiable(subjectNames),
      totalChapterCount: totalChapters,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text('${widget.identityName} · 选择学科与章节'),
      content: SizedBox(
        width: 540,
        height: (MediaQuery.sizeOf(context).height * 0.68).clamp(320.0, 640.0),
        child: FutureBuilder<List<BankCatalogSubject>>(
          future: _future,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('加载学科目录失败：${snapshot.error}'),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: () => setState(() {
                        _initialized = false;
                        _selectedKeys.clear();
                        _future = _load();
                      }),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              );
            }
            if (!snapshot.hasData) {
              return const Center(child: BankActionProgress(label: '正在拉取学科目录'));
            }
            final catalog = snapshot.data!;
            final filtered = _filtered(catalog);
            final allKeys = {
              for (final s in catalog)
                for (final c in s.chapters) c.selectionKey,
            };
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _searchController,
                        decoration: InputDecoration(
                          isDense: true,
                          prefixIcon: const Icon(Icons.search, size: 20),
                          hintText: '搜索学科或章节（如 传染病、精神）…',
                          border: const OutlineInputBorder(),
                          suffixIcon: _query.isEmpty
                              ? null
                              : IconButton(
                                  tooltip: '清除搜索',
                                  icon: const Icon(Icons.clear, size: 18),
                                  onPressed: () {
                                    _searchController.clear();
                                    setState(() => _query = '');
                                  },
                                ),
                        ),
                        onChanged: (v) => setState(() => _query = v),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () => setState(() {
                        if (_selectedKeys.length == allKeys.length) {
                          _selectedKeys.clear();
                        } else {
                          _selectedKeys
                            ..clear()
                            ..addAll(allKeys);
                        }
                      }),
                      child: Text(
                        _selectedKeys.length == allKeys.length ? '全不选' : '全选',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: filtered.isEmpty
                      ? const Center(child: Text('没有匹配的学科或章节'))
                      : ListView.builder(
                          itemCount: filtered.length,
                          itemBuilder: (context, index) {
                            final subject = filtered[index];
                            final selectedCount = subject.chapters
                                .where(
                                  (c) => _selectedKeys.contains(c.selectionKey),
                                )
                                .length;
                            final bool? triValue = selectedCount == 0
                                ? false
                                : selectedCount == subject.chapters.length
                                ? true
                                : null;
                            final expanded =
                                _query.trim().isNotEmpty ||
                                _expandedKeys.contains(subject.selectionKey);
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: CheckboxListTile(
                                        dense: true,
                                        contentPadding: EdgeInsets.zero,
                                        controlAffinity:
                                            ListTileControlAffinity.leading,
                                        tristate: true,
                                        value: triValue,
                                        title: Text(
                                          subject.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        subtitle: Text(
                                          '${subject.entryName.isNotEmpty && subject.entryName != widget.identityName ? '${subject.entryName} · ' : ''}'
                                          '${subject.chapters.length} 章 · ${subject.totalCount} 题',
                                          style: theme.textTheme.bodySmall,
                                        ),
                                        onChanged: (_) => setState(() {
                                          final all =
                                              selectedCount ==
                                              subject.chapters.length;
                                          for (final c in subject.chapters) {
                                            if (all) {
                                              _selectedKeys.remove(
                                                c.selectionKey,
                                              );
                                            } else {
                                              _selectedKeys.add(c.selectionKey);
                                            }
                                          }
                                        }),
                                      ),
                                    ),
                                    IconButton(
                                      tooltip: expanded ? '收起章节' : '展开章节',
                                      icon: Icon(
                                        expanded
                                            ? Icons.expand_less
                                            : Icons.expand_more,
                                      ),
                                      onPressed: () => setState(() {
                                        if (!_expandedKeys.add(
                                          subject.selectionKey,
                                        )) {
                                          _expandedKeys.remove(
                                            subject.selectionKey,
                                          );
                                        }
                                      }),
                                    ),
                                  ],
                                ),
                                if (expanded)
                                  Padding(
                                    padding: const EdgeInsets.only(left: 24),
                                    child: Column(
                                      children: [
                                        for (final chapter in subject.chapters)
                                          CheckboxListTile(
                                            dense: true,
                                            contentPadding: EdgeInsets.zero,
                                            controlAffinity:
                                                ListTileControlAffinity.leading,
                                            value: _selectedKeys.contains(
                                              chapter.selectionKey,
                                            ),
                                            title: Row(
                                              children: [
                                                Expanded(
                                                  child: Text(
                                                    chapter.title,
                                                    maxLines: 2,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: theme
                                                        .textTheme
                                                        .bodyMedium,
                                                  ),
                                                ),
                                                if (chapter.count != null) ...[
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    '${chapter.count}题',
                                                    style: theme
                                                        .textTheme
                                                        .labelSmall,
                                                  ),
                                                ],
                                              ],
                                            ),
                                            onChanged: (_) => setState(() {
                                              if (!_selectedKeys.add(
                                                chapter.selectionKey,
                                              )) {
                                                _selectedKeys.remove(
                                                  chapter.selectionKey,
                                                );
                                              }
                                            }),
                                          ),
                                      ],
                                    ),
                                  ),
                                const Divider(height: 1),
                              ],
                            );
                          },
                        ),
                ),
                const SizedBox(height: 8),
                Text(
                  '已选 ${_selectedKeys.length} / ${allKeys.length} 章',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _catalog != null && _selectedKeys.isNotEmpty
              ? () => Navigator.of(context).pop(_buildFilter(_catalog!))
              : null,
          child: const Text('确定选择'),
        ),
      ],
    );
  }
}
