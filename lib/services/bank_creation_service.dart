import 'sync_cancellation.dart';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../common/request.dart';
import '../models/bank_catalog_selection.dart';
import '../models/bank_progress.dart';
import '../models/bank_creation_report.dart';
import '../models/question_bank.dart';
import '../repositories/question_bank_repository.dart';
import 'question_bank_file_service.dart';
import 'ykb_bank_smart_sync_service.dart';
import 'ykb_bank_sync_service.dart';

typedef BankApiRequest =
    Future<Map<String, dynamic>> Function(
      String path,
      Map<String, dynamic> params,
    );
typedef BankChapterFetcher =
    Future<YkbChapterFetchResult> Function(
      Map<String, dynamic> entry,
      String chapterId,
    );

class BankIdentityNode {
  final Map<String, dynamic> data;
  final List<BankIdentityNode> children;
  String get id => data['identity_id']?.toString() ?? '';
  String get name => data['title']?.toString() ?? id;

  BankIdentityNode(this.data, this.children);

  static List<BankIdentityNode> parse(Object? value) => value is List
      ? value.whereType<Map>().expand((r) {
          final data = Map<String, dynamic>.from(r);
          final node = BankIdentityNode(data, parse(data['children']));
          // Nonselectable grouping nodes can still contain valid identities.
          return node.id.isEmpty || node.id == '0' ? node.children : [node];
        }).toList()
      : [];

  static BankIdentityNode? find(List<BankIdentityNode> nodes, String id) {
    for (final node in nodes) {
      if (node.id == id) return node;
      final match = find(node.children, id);
      if (match != null) return match;
    }
    return null;
  }

  List<BankIdentityNode> selectedRoots(Set<String> selected) {
    if (selected.contains(id)) return [this];
    return children.expand((n) => n.selectedRoots(selected)).toList();
  }
}

class BankCreationService {
  final BankApiRequest request;
  final BankChapterFetcher fetchChapter;
  BankCreationService({
    BankApiRequest? request,
    BankChapterFetcher? fetchChapter,
  }) : request = request ?? ((path, params) => basicReq(path, params)),
       fetchChapter =
           fetchChapter ??
           ((entry, chapterId) =>
               YkbBankSyncService.fetchChapterQuestionsResult(
                 identityId: entry['identity_id'].toString(),
                 appId: (entry['app_id'] ?? '40').toString(),
                 moduleType: (entry['module_type'] ?? '1').toString(),
                 chapterId: chapterId,
               ));

  Future<List<BankIdentityNode>> identities() async {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('loggedin') ?? false)) throw StateError('请先登录医考帮');
    final response = await basicReq('/allQuestion/question/subjectV2', {
      'user_id': prefs.getString('user_id') ?? '',
    }, method: 'GET').timeout(const Duration(seconds: 30));
    if (response['code']?.toString() != '200') throw StateError('学科目录获取失败');
    return BankIdentityNode.parse(response['data']);
  }

  /// 仅拉取指定身份节点下的「学科 → 章节」目录树，供用户在创建前精细勾选。
  Future<List<BankCatalogSubject>> fetchCatalog(
    BankIdentityNode root, {
    SyncPacing pacing = const SyncPacing(),
    BankTaskCancellation? cancellation,
  }) async {
    final entries = <BankIdentityNode>[];
    final visited = <String>{};
    void collect(BankIdentityNode node) {
      if (!visited.add(node.id)) throw const FormatException('学科包含重复节点');
      if (node.children.isEmpty) {
        if ((node.data['category'] ?? 'chapter') == 'chapter') {
          entries.add(node);
        }
      } else {
        for (final child in node.children) {
          collect(child);
        }
      }
    }

    collect(root);
    if (entries.isEmpty) throw StateError('所选学科没有可用章节');

    final subjects = <BankCatalogSubject>[];
    for (final entry in entries) {
      cancellation?.check();
      await pacing.requestDelay();
      final response = await request('/allquestion/question/chapter', {
        'identity_id': entry.id,
        'category': 'chapter',
        'type': 'all',
        'search_where': '[]',
        'module_type': (entry.data['module_type'] ?? '1').toString(),
        'app_id': (entry.data['app_id'] ?? '40').toString(),
        'am_pm': (entry.data['am_pm'] ?? '').toString(),
      }).timeout(const Duration(seconds: 30));
      cancellation?.check();
      if (response['code']?.toString() != '200') {
        throw _BankCreationRequestError(
          response['code']?.toString() ?? '',
          response['message']?.toString() ??
              response['msg']?.toString() ??
              '课程目录获取失败',
        );
      }
      final nodes = response['data'];
      if (nodes is! List) throw const FormatException('课程目录格式无效');
      for (final raw in nodes.whereType<Map>()) {
        final subject = Map<String, dynamic>.from(raw);
        final subjectId = (subject['chapter_id'] ?? subject['id'] ?? '')
            .toString();
        if (subjectId.isEmpty) continue;
        final subjectTitle = subject['title']?.toString() ?? subjectId;
        final entryChapters = <BankCatalogChapter>[];
        void collectChapter(
          Map<String, dynamic> node,
          List<String> ancestors,
        ) {
          final id = (node['chapter_id'] ?? node['id'] ?? '').toString();
          final title = node['title']?.toString() ?? id;
          final children = node['children'];
          if (children is List && children.isNotEmpty) {
            for (final child in children.whereType<Map>()) {
              collectChapter(Map<String, dynamic>.from(child), [
                ...ancestors,
                title,
              ]);
            }
          } else if (id.isNotEmpty) {
            entryChapters.add(
              BankCatalogChapter(
                id: id,
                title: [...ancestors, title].join(' · '),
                subjectId: subjectId,
                subjectTitle: subjectTitle,
                entryId: entry.id,
                entryName: entry.name,
                count: int.tryParse('${node['count'] ?? ''}'),
                existsLocally: false,
              ),
            );
          }
        }

        final children = subject['children'];
        if (children is List && children.isNotEmpty) {
          for (final child in children.whereType<Map>()) {
            collectChapter(Map<String, dynamic>.from(child), []);
          }
        } else {
          collectChapter(subject, []);
        }
        if (entryChapters.isNotEmpty) {
          subjects.add(
            BankCatalogSubject(
              id: subjectId,
              title: subjectTitle,
              entryId: entry.id,
              entryName: entry.name,
              chapters: entryChapters,
            ),
          );
        }
      }
    }
    if (subjects.isEmpty) throw StateError('所选学科下没有可勾选的章节');
    return subjects;
  }

  /// Builds a single-subject artifact in staging. Errors require an explicit
  /// interactive choice to skip; sync/rebuild callers remain strict.
  Future<File> build({
    required BankIdentityNode root,
    required String bankId,
    required String name,
    required String version,
    required Directory directory,
    BankTaskCancellation? cancellation,
    void Function(BankProgress)? onProgress,
    SyncPacing pacing = const SyncPacing(),
    BankCreationErrorHandler? onError,
    BankCreationReport? report,
    BankCreationChapterFilter? chapterFilter,
    Duration rateLimitCooldown = const Duration(seconds: 10),
  }) async {
    final run = report ?? BankCreationReport();
    if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(bankId)) {
      throw const FormatException('题库标识无效');
    }
    final identities = <Map<String, dynamic>>[];
    final entries = <BankIdentityNode>[];
    final visited = <String>{};
    void collect(BankIdentityNode node, String parent) {
      if (!visited.add(node.id)) throw const FormatException('学科包含重复节点');
      identities.add({'id': node.id, 'parent_id': parent, 'name': node.name});
      if (node.children.isEmpty) {
        if ((node.data['category'] ?? 'chapter') == 'chapter') {
          entries.add(node);
        }
      } else {
        for (final child in node.children) {
          collect(child, node.id);
        }
      }
    }

    collect(root, '-1');
    if (entries.isEmpty) throw StateError('所选学科没有可用章节');
    final chapters = <_BuildChapter>[];
    onProgress?.call(const BankProgress(stage: '读取课程目录'));
    for (final entry in entries) {
      cancellation?.check();
      final entryChapters = <_BuildChapter>[];
      onProgress?.call(BankProgress(stage: '读取课程目录', chapter: entry.name));
      try {
        await pacing.requestDelay();
        final response = await request('/allquestion/question/chapter', {
          'identity_id': entry.id,
          'category': 'chapter',
          'type': 'all',
          'search_where': '[]',
          'module_type': (entry.data['module_type'] ?? '1').toString(),
          'app_id': (entry.data['app_id'] ?? '40').toString(),
          'am_pm': (entry.data['am_pm'] ?? '').toString(),
        }).timeout(const Duration(seconds: 30));
        cancellation?.check();
        if (response['code']?.toString() != '200') {
          throw _BankCreationRequestError(
            response['code']?.toString() ?? '',
            response['message']?.toString() ??
                response['msg']?.toString() ??
                '课程目录获取失败',
          );
        }
        final nodes = response['data'];
        if (nodes is! List) throw const FormatException('课程目录格式无效');
        for (final raw in nodes.whereType<Map>()) {
          final subject = Map<String, dynamic>.from(raw);
          final subjectId = (subject['chapter_id'] ?? subject['id'] ?? '')
              .toString();
          if (subjectId.isEmpty) throw const FormatException('课程 ID 为空');
          void collectChapter(
            Map<String, dynamic> node,
            List<String> ancestors,
          ) {
            final id = (node['chapter_id'] ?? node['id'] ?? '').toString();
            final title = node['title']?.toString() ?? id;
            final children = node['children'];
            if (children is List && children.isNotEmpty) {
              for (final child in children.whereType<Map>()) {
                collectChapter(Map<String, dynamic>.from(child), [
                  ...ancestors,
                  title,
                ]);
              }
            } else {
              if (id.isEmpty) throw const FormatException('章节 ID 为空');
              entryChapters.add(
                _BuildChapter(
                  entry,
                  subjectId,
                  subject['title']?.toString() ?? subjectId,
                  id,
                  [...ancestors, title].join(' · '),
                  int.tryParse('${node['count'] ?? ''}'),
                ),
              );
            }
          }

          final children = subject['children'];
          if (children is List && children.isNotEmpty) {
            for (final child in children.whereType<Map>()) {
              collectChapter(Map<String, dynamic>.from(child), []);
            }
          } else {
            collectChapter(subject, []);
          }
        }
        chapters.addAll(entryChapters);
        run.successes.add(
          BankCreationSuccess(bankName: name, stage: '课程目录', item: entry.name),
        );
      } on SyncCancelled {
        rethrow;
      } on BankTaskCancelled {
        rethrow;
      } catch (error) {
        await run.handle(
          BankCreationIssue(
            bankName: name,
            stage: '课程目录',
            item: entry.name,
            message: bankCreationErrorMessage(error),
            code: error is _BankCreationRequestError ? error.code : null,
          ),
          error,
          onError,
        );
        cancellation?.check();
      }
    }
    if (chapterFilter != null && chapterFilter.selectedCount > 0) {
      chapters.retainWhere(
        (c) =>
            chapterFilter.selectedChapterKeys.contains(
              '${c.entry.id}:${c.id}',
            ) ||
            chapterFilter.selectedChapterIds.contains(c.id),
      );
    }
    if (chapters.isEmpty) throw StateError('没有可用章节，未保存题库');
    final totalQuestions = chapters.every((c) => c.count != null)
        ? chapters.fold<int>(0, (sum, c) => sum + c.count!)
        : 0;
    final output = File(p.join(directory.path, '$bankId.sqlite'));
    if (await output.exists()) throw StateError('暂存输出文件已存在');
    final db = await openDatabase(output.path, singleInstance: false);
    var fetchedQuestions = 0;
    try {
      await YkbBankSyncService.createSchema(db);
      await db.rawQuery('PRAGMA foreign_keys = ON');
      await db.insert('BankMeta', {
        'bank_id': bankId,
        'name': name,
        'version': version,
        'schema_version': 1,
        'generated_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'source': 'ykb-created',
      });
      for (final row in identities) {
        await db.insert('Identity', row);
      }
      for (var i = 0; i < chapters.length; i++) {
        cancellation?.check();
        await SyncCancellation.checkpoint();
        final chapter = chapters[i];
        onProgress?.call(
          BankProgress(
            stage: '抓取题目',
            chapter: '${chapter.entry.name} · ${chapter.title}',
            completed: i,
            total: chapters.length,
            questions: fetchedQuestions,
            expectedQuestions: totalQuestions,
          ),
        );
        try {
          await pacing.requestDelay();
          var result = await fetchChapter(
            chapter.entry.data,
            chapter.id,
          ).timeout(const Duration(seconds: 45));
          if (result.code == '309' && rateLimitCooldown > Duration.zero) {
            onProgress?.call(
              BankProgress(
                stage: '触发限流(309)，冷却后重试',
                chapter: '${chapter.entry.name} · ${chapter.title}',
                completed: i,
                total: chapters.length,
                questions: fetchedQuestions,
                expectedQuestions: totalQuestions,
              ),
            );
            cancellation?.check();
            await Future<void>.delayed(rateLimitCooldown);
            cancellation?.check();
            result = await fetchChapter(
              chapter.entry.data,
              chapter.id,
            ).timeout(const Duration(seconds: 45));
          } else if (!result.isOk &&
              !result.isRestricted &&
              result.code != '309') {
            onProgress?.call(
              BankProgress(
                stage: '章节请求失败，正在重试',
                chapter: '${chapter.entry.name} · ${chapter.title}',
                completed: i,
                total: chapters.length,
                questions: fetchedQuestions,
                expectedQuestions: totalQuestions,
              ),
            );
            cancellation?.check();
            await pacing.requestDelay();
            result = await fetchChapter(
              chapter.entry.data,
              chapter.id,
            ).timeout(const Duration(seconds: 45));
          }
          cancellation?.check();
          if (!result.isOk || result.questions == null) {
            throw _BankCreationRequestError(
              result.code,
              result.message.isEmpty ? '章节抓取失败' : result.message,
            );
          }
          await SyncCancellation.checkpoint();
          final questions = result.questions!;
          if (chapter.count != null && questions.length != chapter.count) {
            final mismatchError = StateError(
              '${chapter.title}题量不完整：${questions.length}/${chapter.count}',
            );
            if (questions.isEmpty || onError == null) {
              throw mismatchError;
            }
            final action = await run.handle(
              BankCreationIssue(
                bankName: name,
                stage: '章节',
                item:
                    '${chapter.entry.name} · ${chapter.subjectName} · ${chapter.title}',
                message: mismatchError.message,
                canKeepPartial: true,
              ),
              mismatchError,
              onError,
            );
            cancellation?.check();
            if (action != BankCreationErrorAction.keepPartial &&
                action != BankCreationErrorAction.keepAllPartial) {
              onProgress?.call(
                BankProgress(
                  stage: '抓取题目',
                  chapter: '${chapter.entry.name} · ${chapter.title}',
                  completed: i + 1,
                  total: chapters.length,
                  questions: fetchedQuestions,
                  expectedQuestions: totalQuestions,
                ),
              );
              await pacing.chapterDelay();
              continue;
            }
          }
          await db.transaction((txn) async {
            await txn.insert('Subject', {
              'id': chapter.subjectId,
              'name': chapter.subjectName,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            await txn.insert('Chapter', {
              'id': chapter.id,
              'name': chapter.title,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            await txn.insert('IdentitySubject', {
              'identity_id': chapter.entry.id,
              'subject_id': chapter.subjectId,
              'total': 0,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            await txn.insert('IdentityChapter', {
              'identity_id': chapter.entry.id,
              'subject_id': chapter.subjectId,
              'chapter_id': chapter.id,
              'total': 0,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            for (final question in questions) {
              final row = YkbBankSyncService.questionRow(
                question,
                chapter.entry.id,
                {'id': chapter.id, 'parentId': chapter.subjectId},
              );
              if ((row['id'] as String).isEmpty) {
                throw const FormatException('题目 ID 为空');
              }
              row['user_answer'] = '';
              row['cut_question'] = '0';
              row['is_collection_question'] = '0';
              await txn.insert(
                'Question',
                row,
                conflictAlgorithm: ConflictAlgorithm.ignore,
              );
              await txn.insert('IdentityQuestion', {
                'identity_id': chapter.entry.id,
                'subject_id': chapter.subjectId,
                'chapter_id': chapter.id,
                'question_id': row['id'],
              }, conflictAlgorithm: ConflictAlgorithm.ignore);
            }
          });
          fetchedQuestions += questions.length;
          run.successes.add(
            BankCreationSuccess(
              bankName: name,
              stage: '章节',
              item:
                  '${chapter.entry.name} · ${chapter.subjectName} · ${chapter.title}',
              questions: questions.length,
            ),
          );
        } on SyncCancelled {
          rethrow;
        } on BankTaskCancelled {
          rethrow;
        } on BankCreationTerminated {
          rethrow;
        } catch (error) {
          await run.handle(
            BankCreationIssue(
              bankName: name,
              stage: '章节',
              item:
                  '${chapter.entry.name} · ${chapter.subjectName} · ${chapter.title}',
              message: bankCreationErrorMessage(error),
              code: error is _BankCreationRequestError ? error.code : null,
            ),
            error,
            onError,
          );
          cancellation?.check();
        }
        onProgress?.call(
          BankProgress(
            stage: '抓取题目',
            chapter: '${chapter.entry.name} · ${chapter.title}',
            completed: i + 1,
            total: chapters.length,
            questions: fetchedQuestions,
            expectedQuestions: totalQuestions,
          ),
        );
        await pacing.chapterDelay();
      }
      cancellation?.check();
      onProgress?.call(
        BankProgress(
          stage: '重算与校验',
          completed: chapters.length,
          total: chapters.length,
          questions: fetchedQuestions,
          expectedQuestions: totalQuestions,
        ),
      );
      if (fetchedQuestions == 0) throw StateError('未抓取到可用题目，未保存题库');
      await db.transaction(
        (txn) => QuestionBankFileService.recount(txn, version: version),
      );
      run.questionCounts[bankId] =
          Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT(*) FROM Question'),
          ) ??
          0;
      if ((await db.rawQuery('PRAGMA integrity_check')).first.values.first !=
              'ok' ||
          (await db.rawQuery('PRAGMA foreign_key_check')).isNotEmpty) {
        throw const FormatException('生成题库校验失败');
      }
    } catch (_) {
      await db.close();
      if (await output.exists()) await output.delete();
      rethrow;
    }
    await db.close();
    return output;
  }

  Future<QuestionBank> create(
    BankIdentityNode root, {
    void Function(BankProgress)? onProgress,
    BankTaskCancellation? cancellation,
    BankCreationErrorHandler? onError,
    BankCreationReport? report,
    BankCreationChapterFilter? chapterFilter,
    String? customName,
  }) async {
    final run = report ?? BankCreationReport();
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('loggedin') ?? false)) throw StateError('请先登录医考帮');
    final directory = await Directory.systemTemp.createTemp('bank-create-');
    final id = 'custom_${root.id}_${DateTime.now().microsecondsSinceEpoch}';
    final bankName =
        customName ??
        (chapterFilter != null && chapterFilter.isPartial
            ? chapterFilter.suggestedBankName(root.name)
            : root.name);
    try {
      final file = await build(
        root: root,
        bankId: id,
        name: bankName,
        version: '1.0.0',
        directory: directory,
        onProgress: onProgress,
        cancellation: cancellation,
        onError: onError,
        report: run,
        chapterFilter: chapterFilter,
        pacing: SyncPacing(
          jitterEnabled: prefs.getBool('sync_ykb_jitter_enabled') ?? false,
        ),
      );
      cancellation?.check();
      onProgress?.call(const BankProgress(stage: '安装题库'));
      final installed = await QuestionBankRepository().importFile(
        file.path,
        expectedBankId: id,
        updateEnabled: false,
      );
      if (chapterFilter != null && chapterFilter.isPartial) {
        await YkbBankSmartSyncService.instance.setSyncScope(
          prefs,
          installed.bankId,
          chapterFilter.toSmartSyncScope(),
        );
      }
      run.savedBanks.add(installed);
      onProgress?.call(
        BankProgress(
          stage: '创建完成',
          finished: true,
          questions: run.questionCounts[id] ?? 0,
        ),
      );
      return installed;
    } finally {
      await directory.delete(recursive: true);
    }
  }
}

class _BuildChapter {
  final BankIdentityNode entry;
  final String subjectId, subjectName, id, title;
  final int? count;
  _BuildChapter(
    this.entry,
    this.subjectId,
    this.subjectName,
    this.id,
    this.title,
    this.count,
  );
}

class _BankCreationRequestError extends StateError {
  _BankCreationRequestError(this.code, super.message);
  final String code;
}
