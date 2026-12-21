import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/db/database_helper.dart';
import 'package:yibubang/db/question_bank_manager.dart';
import 'package:yibubang/models/bank_catalog_selection.dart';
import 'package:yibubang/models/bank_creation_report.dart';
import 'package:yibubang/repositories/question_bank_repository.dart';
import 'package:yibubang/services/bank_creation_service.dart';
import 'package:yibubang/services/ykb_bank_smart_sync_service.dart';
import 'package:yibubang/services/ykb_bank_sync_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory directory;
  late String previousPath;
  final repository = QuestionBankRepository();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    previousPath = await getDatabasesPath();
    directory = await Directory.systemTemp.createTemp('custom-sync-test-');
    await databaseFactory.setDatabasesPath(p.join(directory.path, 'databases'));
  });

  tearDown(() async {
    await DatabaseHelper().close();
    await QuestionBankDatabaseManager().closeAll();
    await UserDBHelper().close();
    await databaseFactory.setDatabasesPath(previousPath);
    await directory.delete(recursive: true);
  });

  test('自定义叶节点题库支持单章增量同步并定向补拉缺失章节', () async {
    const bankId = 'custom_203010_fixture';
    final remoteSubjects = [
      {
        'chapter_id': '20',
        'title': '传染病学',
        'children': [
          {'chapter_id': 'c1', 'title': '第一章 总论', 'count': 1},
          {'chapter_id': 'c2', 'title': '第二章 病毒性传染病', 'count': 1},
        ],
      },
    ];
    final root = BankIdentityNode({
      'identity_id': '203010',
      'title': '临床执业医师',
    }, []);
    const filter = BankCreationChapterFilter(
      selectedChapterKeys: {'203010:c1'},
      selectedChapterIds: {'c1'},
      subjectNames: ['传染病学'],
      totalChapterCount: 2,
      partialChapterIds: {'c1'},
    );
    final initialFile = await BankCreationService(
      request: (_, _) async => {'code': 200, 'data': remoteSubjects},
      fetchChapter: (_, chapterId) async => YkbChapterFetchResult(
        code: '200',
        message: '',
        questions: [
          {'id': 'q_$chapterId', 'title': '题目_$chapterId'},
        ],
      ),
    ).build(
      root: root,
      bankId: bankId,
      name: '临床执业医师 · 传染病学',
      version: '1.0.0',
      directory: directory,
      chapterFilter: filter,
    );

    final installed = await repository.importFile(initialFile.path);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('loggedin', true);
    await prefs.setString('token', 'fixture-token');

    final service = YkbBankSmartSyncService.instance;
    expect(
      await service.subjectOptions(installed),
      contains((id: '20', name: '传染病学')),
    );
    final localTree = await service.localCatalog(installed);
    expect(localTree.length, 1);
    expect(localTree.single.chapters.map((c) => c.id), ['c1']);

    await service.setSyncScope(
      prefs,
      bankId,
      const SmartSyncScope(chapterIds: {'c2'}),
    );
    final requestedChapters = <String>[];
    final result = await http.runWithClient(
      () => service.run(bank: installed, manual: true),
      () => MockClient((request) async {
        final path = request.url.path.replaceFirst('/index.php', '');
        final payload = switch (path) {
          '/allQuestion/question/subjectV2' => {
            'code': 200,
            'data': [
              {'identity_id': '203010', 'title': '临床执业医师'},
            ],
          },
          '/allquestion/question/chapter' => {
            'code': 200,
            'data': remoteSubjects,
          },
          '/allquestion/question/list' => {
            'code': 200,
            'data': [
              {
                'id': 'q_${request.bodyFields['primary_id']!}',
                'title': '补拉_${request.bodyFields['primary_id']!}',
              },
            ],
          },
          _ => throw StateError('意外请求: $path'),
        };
        if (path == '/allquestion/question/list') {
          requestedChapters.add(request.bodyFields['primary_id']!);
        }
        return http.Response(
          jsonEncode(payload),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    expect(result.error, isNull);
    expect(result.installed, isTrue);
    expect(requestedChapters, ['c2']);
    final updatedDb = await QuestionBankDatabaseManager().openBank(bankId);
    final questionIds = {
      for (final row in await updatedDb.query('Question')) row['id'].toString(),
    };
    expect(questionIds, {'q_c1', 'q_c2'});
  });

  test('创建题库支持目录预拉取筛选，并支持保留题量偏差章节', () async {
    final fetched = <String>[];
    final service = BankCreationService(
      request: (_, _) async => {
        'code': 200,
        'data': [
          {
            'chapter_id': '20',
            'title': '传染病学',
            'children': [
              {'chapter_id': 'c1', 'title': '总论', 'count': 2},
              {'chapter_id': 'c2', 'title': '病毒性传染病', 'count': 1},
            ],
          },
          {
            'chapter_id': '23',
            'title': '精神病学',
            'children': [
              {'chapter_id': 'c3', 'title': '症状学', 'count': 1},
            ],
          },
        ],
      },
      fetchChapter: (_, chapterId) async {
        fetched.add(chapterId);
        return const YkbChapterFetchResult(
          code: '200',
          message: '',
          questions: [
            {'id': 'only_one', 'title': '实际仅返回一题'},
          ],
        );
      },
    );

    final root = BankIdentityNode({
      'identity_id': '203010',
      'title': '临床执业医师',
    }, []);
    final catalog = await service.fetchCatalog(root);
    expect(catalog.map((s) => s.title), ['传染病学', '精神病学']);
    expect(catalog.first.chapters.map((c) => c.id), ['c1', 'c2']);

    final report = BankCreationReport();
    var prompted = 0;
    final file = await service.build(
      root: root,
      bankId: 'filtered_bank',
      name: '临床执业医师 · 传染病学',
      version: '1.0.0',
      directory: directory,
      report: report,
      chapterFilter: const BankCreationChapterFilter(
        selectedChapterKeys: {'203010:c1'},
        selectedChapterIds: {'c1'},
        subjectNames: ['传染病学'],
        totalChapterCount: 3,
      ),
      onError: (issue) async {
        prompted++;
        expect(issue.canKeepPartial, isTrue);
        return BankCreationErrorAction.keepPartial;
      },
    );

    expect(fetched, ['c1']);
    expect(prompted, 1);
    expect(report.failures, isEmpty);
    final db = await openDatabase(
      file.path,
      readOnly: true,
      singleInstance: false,
    );
    expect((await db.query('Question')).map((r) => r['id']), ['only_one']);
    expect((await db.query('Subject')).map((r) => r['id']), ['20']);
    await db.close();
  });

  test('SmartSyncScope 与旧版单科配置双向兼容', () async {
    final prefs = await SharedPreferences.getInstance();
    final service = YkbBankSmartSyncService.instance;

    await service.setSyncScope(
      prefs,
      'custom_1',
      const SmartSyncScope(subjectIds: {'20'}),
    );
    expect(service.subjectScope(prefs, 'custom_1'), '20');
    expect(
      service.syncScope(prefs, 'custom_1'),
      const SmartSyncScope(subjectIds: {'20'}),
    );

    await service.setSyncScope(
      prefs,
      'custom_1',
      const SmartSyncScope(subjectIds: {'20', '23'}, chapterIds: {'c9'}),
    );
    expect(service.subjectScope(prefs, 'custom_1'), isNull);
    expect(
      service.syncScope(prefs, 'custom_1'),
      const SmartSyncScope(subjectIds: {'20', '23'}, chapterIds: {'c9'}),
    );

    await service.setSubjectScope(prefs, 'custom_1', '20');
    expect(
      service.syncScope(prefs, 'custom_1'),
      const SmartSyncScope(subjectIds: {'20'}),
    );

    await service.setSyncScope(prefs, 'custom_1', SmartSyncScope.wholeBank);
    expect(service.syncScope(prefs, 'custom_1').isWholeBank, isTrue);
    expect(service.subjectScope(prefs, 'custom_1'), isNull);
  });
}
