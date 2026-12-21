import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../db/database_helper.dart';
import '../db/question_bank_manager.dart';
import '../models/bank_catalog_selection.dart';
import '../models/bank_creation_report.dart';
import '../repositories/question_bank_repository.dart';
import 'bank_creation_service.dart';
import 'ykb_bank_smart_sync_service.dart';

/// 无界面命令行入口：复用当前本机已登录的医考帮账号会话，支持查询题库、
/// 读取远端/本地「学科 → 章节」目录、按学科/章节/缺失章做增量同步，以及筛选创建新题库。
///
/// 示例：
///   yibubang.exe --cli --cmd list-banks --output out.json
///   yibubang.exe --cli --cmd catalog --bank <bankId> --remote --output out.json
///   yibubang.exe --cli --cmd smart-sync --bank <bankId> --subjects 20 --missing --output out.json
///   yibubang.exe --cli --cmd create-bank --identity 203010 --subjects 20 --keep-partial --output out.json
class YibubangCliRunner {
  static Map<String, String> _parseOptions(List<String> args) {
    final opts = <String, String>{};
    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      if (!arg.startsWith('--')) continue;
      final eq = arg.indexOf('=');
      if (eq > 2) {
        opts[arg.substring(2, eq)] = arg.substring(eq + 1);
        continue;
      }
      final key = arg.substring(2);
      if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
        opts[key] = args[++i];
      } else {
        opts[key] = 'true';
      }
    }
    return opts;
  }

  static Set<String> _splitCsv(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const <String>{};
    return {
      for (final part in raw.split(','))
        if (part.trim().isNotEmpty) part.trim(),
    };
  }

  static Future<void> _writeResult(
    Map<String, dynamic> payload,
    String? outputPath,
  ) async {
    final encoded = const JsonEncoder.withIndent('  ').convert(payload);
    if (outputPath != null && outputPath.isNotEmpty) {
      final file = File(outputPath);
      await file.parent.create(recursive: true);
      await file.writeAsString(encoded);
    }
    try {
      stdout.writeln(encoded);
    } catch (_) {}
  }

  static Future<int> run(List<String> args) async {
    final opts = _parseOptions(args);
    final cmd = opts['cmd'] ?? 'help';
    final outputPath = opts['output'];
    try {
      final payload = await _dispatch(cmd, opts);
      await _writeResult({'ok': true, 'cmd': cmd, ...payload}, outputPath);
      return 0;
    } catch (error, stackTrace) {
      await _writeResult({
        'ok': false,
        'cmd': cmd,
        'error': error.toString(),
        'stack': stackTrace.toString().split('\n').take(12).join('\n'),
      }, outputPath);
      return 1;
    } finally {
      try {
        await DatabaseHelper().close();
        await QuestionBankDatabaseManager().closeAll();
        await UserDBHelper().close();
      } catch (_) {}
    }
  }

  static Future<Map<String, dynamic>> _dispatch(
    String cmd,
    Map<String, String> opts,
  ) async {
    final repo = QuestionBankRepository();
    final smartSync = YkbBankSmartSyncService.instance;
    final prefs = await SharedPreferences.getInstance();
    if (cmd != 'help') {
      await repo.initialize();
    }

    switch (cmd) {
      case 'help':
        return {
          'commands': [
            'list-banks',
            'remote-identities',
            'catalog --bank <id> [--remote]',
            'smart-sync --bank <id> [--subjects s1,s2] [--chapters c1,c2] [--missing] [--max-chapters N] [--max-batches N]',
            'create-bank --identity <id> [--name <name>] [--subjects s1,s2] [--chapters c1,c2] [--keep-partial]',
          ],
        };

      case 'list-banks':
        final banks = await repo.listBanks();
        return {
          'logged_in': prefs.getBool('loggedin') ?? false,
          'banks': [
            for (final b in banks)
              {
                'bank_id': b.bankId,
                'name': b.name,
                'identity_id': b.identityId,
                'version': b.version,
                'install_state': b.installState,
                'enabled': b.enabled,
                'local_path': b.localPath,
              },
          ],
        };

      case 'remote-identities':
        final nodes = await BankCreationService().identities();
        Map<String, dynamic> encodeNode(BankIdentityNode node) => {
          'identity_id': node.id,
          'title': node.name,
          'category': node.data['category']?.toString() ?? '',
          'children': [for (final c in node.children) encodeNode(c)],
        };
        return {'identities': [for (final n in nodes) encodeNode(n)]};

      case 'catalog':
        final bankId = opts['bank'] ?? await repo.activeBankId();
        final bank = await repo.find(bankId);
        if (bank == null || !bank.isInstalled) {
          throw StateError('未找到已安装的题库：$bankId');
        }
        final remote = opts['remote'] == 'true';
        final catalog = remote
            ? await smartSync.fetchRemoteCatalog(bank)
            : await smartSync.localCatalog(bank);
        return {
          'bank_id': bank.bankId,
          'bank_name': bank.name,
          'remote': remote,
          'subjects': [
            for (final s in catalog)
              {
                'id': s.id,
                'title': s.title,
                'entry_id': s.entryId,
                'entry_name': s.entryName,
                'chapter_count': s.chapters.length,
                'question_count': s.totalCount,
                'missing_chapter_count': s.missingChapterCount,
                'chapters': [
                  for (final c in s.chapters)
                    {
                      'id': c.id,
                      'title': c.title,
                      'entry_id': c.entryId,
                      'count': c.count,
                      'exists_locally': c.existsLocally,
                    },
                ],
              },
          ],
        };

      case 'smart-sync':
        final bankId = opts['bank'] ?? await repo.activeBankId();
        final bank = await repo.find(bankId);
        if (bank == null || !bank.isInstalled) {
          throw StateError('未找到已安装的题库：$bankId');
        }
        final subjectIds = _splitCsv(opts['subjects']);
        var chapterIds = _splitCsv(opts['chapters']);
        final missingOnly = opts['missing'] == 'true';
        final maxChapters = int.tryParse(opts['max-chapters'] ?? '') ?? 40;
        final maxBatches = int.tryParse(opts['max-batches'] ?? '') ?? 20;

        if (missingOnly) {
          final remoteCatalog = await smartSync.fetchRemoteCatalog(bank);
          final targetChapters = <String>{};
          for (final subject in remoteCatalog) {
            if (subjectIds.isNotEmpty &&
                !subjectIds.contains(subject.id) &&
                !subjectIds.contains(subject.title)) {
              continue;
            }
            for (final ch in subject.chapters) {
              if (!ch.existsLocally &&
                  (chapterIds.isEmpty || chapterIds.contains(ch.id))) {
                targetChapters.add(ch.id);
              }
            }
          }
          if (targetChapters.isEmpty) {
            return {
              'bank_id': bank.bankId,
              'message': '所选范围没有检测到本地缺失章节',
              'batches': const <Map<String, dynamic>>[],
            };
          }
          chapterIds = targetChapters;
          await smartSync.setSyncScope(
            prefs,
            bank.bankId,
            SmartSyncScope(chapterIds: chapterIds),
          );
        } else if (subjectIds.isNotEmpty || chapterIds.isNotEmpty) {
          await smartSync.setSyncScope(
            prefs,
            bank.bankId,
            SmartSyncScope(
              subjectIds: chapterIds.isEmpty ? subjectIds : const <String>{},
              chapterIds: chapterIds,
            ),
          );
        } else if (opts['whole'] == 'true') {
          await smartSync.setSyncScope(
            prefs,
            bank.bankId,
            SmartSyncScope.wholeBank,
          );
        }

        final batches = <Map<String, dynamic>>[];
        var totalAdded = 0;
        var totalUpdated = 0;
        var currentBank = bank;
        for (var i = 0; i < maxBatches; i++) {
          final refreshed = await repo.find(bank.bankId);
          if (refreshed != null) currentBank = refreshed;
          final res = await smartSync.run(
            bank: currentBank,
            manual: true,
            maxChapters: maxChapters,
          );
          totalAdded += res.addedQuestions;
          totalUpdated += res.updatedQuestions;
          batches.add({
            'batch': i + 1,
            'installed': res.installed,
            'directory_pending': res.directoryPending,
            'manifest_chapters': res.manifestChapters,
            'processed_chapters': res.processedChapters,
            'fetched_chapters': res.fetchedChapters,
            'restricted_chapters': res.restrictedChapters,
            'remaining_chapters': res.remainingChapters,
            'added_questions': res.addedQuestions,
            'updated_questions': res.updatedQuestions,
            'extra_local_questions': res.extraLocalQuestions,
            'error': res.error,
            'summary': res.summary,
          });
          if (res.permanentStop || res.error != null) break;
          if (!res.directoryPending && res.remainingChapters <= 0) break;
        }
        return {
          'bank_id': bank.bankId,
          'total_added': totalAdded,
          'total_updated': totalUpdated,
          'batches': batches,
        };

      case 'create-bank':
        final identityId = opts['identity'] ?? '';
        if (identityId.isEmpty) {
          throw ArgumentError('缺少参数 --identity <id>');
        }
        final subjectFilter = _splitCsv(opts['subjects']);
        final chapterFilterIds = _splitCsv(opts['chapters']);
        final keepPartial = opts['keep-partial'] == 'true';
        final creation = BankCreationService();
        final nodes = await creation.identities();
        final root = BankIdentityNode.find(nodes, identityId);
        if (root == null) {
          throw StateError('远端身份树中找不到 $identityId');
        }
        BankCreationChapterFilter? filter;
        if (subjectFilter.isNotEmpty || chapterFilterIds.isNotEmpty) {
          final catalog = await creation.fetchCatalog(root);
          final keys = <String>{};
          final ids = <String>{};
          final fullSubs = <String>{};
          final partialChs = <String>{};
          final names = <String>[];
          final seenNames = <String>{};
          var totalChapters = 0;
          for (final subject in catalog) {
            totalChapters += subject.chapters.length;
            final matchSub =
                subjectFilter.contains(subject.id) ||
                subjectFilter.contains(subject.title);
            final picked = <String>[];
            for (final ch in subject.chapters) {
              if (matchSub || chapterFilterIds.contains(ch.id)) {
                keys.add(ch.selectionKey);
                ids.add(ch.id);
                picked.add(ch.id);
              }
            }
            if (picked.isNotEmpty) {
              if (picked.length == subject.chapters.length) {
                fullSubs.add(subject.id);
              } else {
                partialChs.addAll(picked);
              }
              if (seenNames.add(subject.title)) names.add(subject.title);
            }
          }
          if (keys.isEmpty) {
            throw StateError('未匹配到指定学科或章节');
          }
          filter = BankCreationChapterFilter(
            selectedChapterKeys: keys,
            selectedChapterIds: ids,
            fullSubjectIds: fullSubs,
            partialChapterIds: partialChs,
            subjectNames: names,
            totalChapterCount: totalChapters,
          );
        }
        final report = BankCreationReport();
        final installed = await creation.create(
          root,
          chapterFilter: filter,
          customName: opts['name'],
          report: report,
          onError: (issue) async {
            if (issue.canKeepPartial && keepPartial) {
              return BankCreationErrorAction.keepAllPartial;
            }
            return BankCreationErrorAction.ignore;
          },
        );
        return {
          'bank_id': installed.bankId,
          'name': installed.name,
          'question_count': report.questionCounts[installed.bankId] ?? 0,
          'successes': report.successes.length,
          'failures': [
            for (final f in report.failures)
              {
                'stage': f.stage,
                'item': f.item,
                'code': f.code,
                'message': f.message,
              },
          ],
        };

      default:
        throw ArgumentError('未知命令：$cmd');
    }
  }
}
