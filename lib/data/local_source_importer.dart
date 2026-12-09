import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../core/logging/app_logger.dart';
import 'local_source_store.dart';
import 'subscription_manager.dart';
import 'subscription_script_cache.dart';

/// R47：本地导入结果。added 为新注册条目；notes 为逐条的
/// 跳过/报错说明（人话，UI 直接 toast）；cancelled 表示用户在
/// 系统文件选择器里取消（UI 不提示）。
class LocalImportResult {
  const LocalImportResult({
    required this.added,
    required this.notes,
    required this.cancelled,
  });

  final List<SubscriptionEntry> added;
  final List<String> notes;
  final bool cancelled;
}

/// R47：本地导入（资源页添加 sheet「从本地导入」两行真功能）。
///
/// 流程：原生 CatDocumentPickerPlugin 弹 iOS 系统文件选择器，
/// 把用户选中的文件复制到暂存目录（走路径、不走 channel 传
/// 字节）→ 本类按扩展名归并成套（index.js + index.config.js
/// + .md5 校验文件归一条）→ 主副本落
/// ApplicationSupport/localsources/<entryId>/ → 注册条目
/// （合成 address + localDir/localKind/localMd5）。
/// 只读用户选中文件；导入内容不执行，部署仍走既有源引擎链
/// （换源时 SourceSwapper 本地分支）。
class LocalSourceImporter {
  LocalSourceImporter._();

  static const MethodChannel _channel =
      MethodChannel('com.catflix.catflix/document_picker');

  /// ZIP 解压安全上限：条目数与解压总字节，防 zip 炸弹把
  /// 设备存储撑爆。源包正常是几 MB 级 JS，256MB 已极宽松。
  static const int _maxZipEntries = 2000;
  static const int _maxZipTotalBytes = 256 * 1024 * 1024;

  /// [zipMode] true = 「从 ZIP 本地包导入」（只收 .zip）；
  /// false = 「导入文件」（.js/.py/.json/.md5/.zip）。
  /// [allowMultiple] R49：默认 false 单选——点文件即回调导入
  /// （与 biecuile 一致；R47/R48 多选模式点文件只是勾选、还
  /// 要点右上角「打开」，用户反复点表现为点不动，逐帧证据见
  /// CatDocumentPickerPlugin 文件头）。true 仅「多选成套导入」
  /// （index.js + config + .md5 一起勾选）。
  /// 原生选择器类型全放行，类型过滤在这里按扩展名做，
  /// 不支持的逐条进 notes 由 UI toast。选择器/复制层失败抛
  /// PlatformException，UI 如实 toast。每步记 AppLogger
  /// [stage=import-*]，用户回传日志即可定位卡在哪一段。
  static Future<LocalImportResult> importPicked({
    required SubscriptionManager manager,
    required bool zipMode,
    bool allowMultiple = false,
  }) async {
    final root = await LocalSourceStore.rootDir();
    final staging =
        Directory('${root.path}/.staging-${const Uuid().v4()}');
    await staging.create(recursive: true);
    try {
      AppLogger.instance.info(
        '本地导入打开选择器[stage=import-picker] zipMode=$zipMode '
        'allowMultiple=$allowMultiple',
        screen: '订阅',
        operation: 'localImport',
      );
      final raw = await _channel.invokeMethod<dynamic>('pickFiles', {
        'destDir': staging.path,
        'allowMultiple': allowMultiple,
      });
      final picked = <({String name, String path})>[];
      if (raw is List) {
        for (final item in raw) {
          if (item is Map) {
            final name = (item['name'] ?? '').toString();
            final path = (item['path'] ?? '').toString();
            if (name.isNotEmpty && path.isNotEmpty) {
              picked.add((name: name, path: path));
            }
          }
        }
      }
      if (picked.isEmpty) {
        // 空数组 = 用户取消（原生约定）；非空但解析不出条目是
        // 选择器返回形态异常，必须报错说明，不能冒充取消静默。
        final rawCount = raw is List ? raw.length : -1;
        if (rawCount == 0) {
          AppLogger.instance.info(
            '本地导入用户取消[stage=import-cancelled]',
            screen: '订阅',
            operation: 'localImport',
          );
          return const LocalImportResult(
              added: <SubscriptionEntry>[],
              notes: <String>[],
              cancelled: true);
        }
        AppLogger.instance.error(
          '本地导入选择器返回无法识别[stage=import-picker-result] '
          'rawType=${raw.runtimeType} rawCount=$rawCount',
          screen: '订阅',
          operation: 'localImport',
        );
        return const LocalImportResult(
          added: <SubscriptionEntry>[],
          notes: <String>['导入失败[stage=import-picker-result]：'
              '文件选择器返回了无法识别的结果，请重试'],
          cancelled: false,
        );
      }
      AppLogger.instance.info(
        '本地导入已选文件[stage=import-picked] '
        '${picked.map((f) => f.name).join('、')}',
        screen: '订阅',
        operation: 'localImport',
      );
      final added = <SubscriptionEntry>[];
      final notes = <String>[];
      // 本批内已注册的内容 md5，与既有条目一起判重。
      final batchMd5 = <String>{};
      for (final candidate in _groupCandidates(picked, notes, zipMode: zipMode)) {
        final entry = await _registerCandidate(
          manager: manager,
          candidate: candidate,
          batchMd5: batchMd5,
          notes: notes,
        );
        if (entry != null) {
          added.add(entry);
          AppLogger.instance.info(
            '本地导入注册成功[stage=import-registered] '
            'name=${entry.name} kind=${entry.localKind} id=${entry.id}',
            screen: '订阅',
            operation: 'localImport',
          );
        }
      }
      if (notes.isNotEmpty) {
        AppLogger.instance.warn(
          '本地导入跳过/失败[stage=import-notes] ${notes.join('；')}',
          screen: '订阅',
          operation: 'localImport',
        );
      }
      return LocalImportResult(added: added, notes: notes, cancelled: false);
    } finally {
      try {
        if (await staging.exists()) await staging.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// 把选中的文件归并成候选条目：JS 主文件吸走同批的伴生
  /// config 与 .md5 校验文件；.py/.json/.zip 各自一条；
  /// 落单的 .md5/config 与不支持类型进 notes 明确报错。
  static List<_Candidate> _groupCandidates(
    List<({String name, String path})> picked,
    List<String> notes, {
    required bool zipMode,
  }) {
    final jsMains = <({String name, String path})>[];
    final configs = <({String name, String path})>[];
    final md5Files = <({String name, String path})>[];
    final candidates = <_Candidate>[];
    for (final file in picked) {
      // 文件名首尾空白（下载工具常见）不影响扩展名判定；
      // 大小写不敏感（.PY/.Py 同样认）。
      final lower = file.name.trim().toLowerCase();
      // R48：选择器全放行后 ZIP 模式在这里过滤——非 .zip 明确
      // 说明并指回「导入文件」，不静默当普通文件注册。
      if (zipMode && !lower.endsWith('.zip')) {
        notes.add('「${file.name}」不是 ZIP 包，已跳过（单个 .py/.js/.json 请用「导入文件」）');
        continue;
      }
      if (lower == 'index.config.js' || lower.endsWith('.config.js')) {
        configs.add(file);
      } else if (lower.endsWith('.md5')) {
        md5Files.add(file);
      } else if (lower.endsWith('.js')) {
        jsMains.add(file);
      } else if (lower.endsWith('.py')) {
        candidates.add(_Candidate(
          kind: 'py',
          displayName: _stripExt(file.name, '.py'),
          mainFile: file,
        ));
      } else if (lower.endsWith('.json')) {
        candidates.add(_Candidate(
          kind: 'json',
          displayName: _stripExt(file.name, '.json'),
          mainFile: file,
        ));
      } else if (lower.endsWith('.zip')) {
        candidates.add(_Candidate(
          kind: 'zip',
          displayName: _stripExt(file.name, '.zip'),
          mainFile: file,
        ));
      } else {
        notes.add('「${file.name}」类型不支持，已跳过'
            '（支持 .js / .py / .json / .zip；无扩展名的 PY 源请改名为 .py 后重试）');
      }
    }
    final usedConfigs = <String>{};
    final usedMd5 = <String>{};
    for (final main in jsMains) {
      final companions = <({String name, String path})>[];
      // 伴生 config：index.js 配 index.config.js；<名>.js 配
      // <名>.config.js；只选了一个 JS 主文件时，落单的
      // index.config.js 也归它（用户成套选的意图明确）。
      final mainBase = _stripExt(main.name, '.js');
      for (final config in configs) {
        if (usedConfigs.contains(config.path)) continue;
        final configLower = config.name.toLowerCase();
        final matches = configLower == '${mainBase.toLowerCase()}.config.js' ||
            (jsMains.length == 1 && configLower == 'index.config.js');
        if (matches) {
          companions.add(config);
          usedConfigs.add(config.path);
          break;
        }
      }
      // .md5 校验：<主文件>.md5，或 index.js 配 index.md5。
      for (final md5File in md5Files) {
        if (usedMd5.contains(md5File.path)) continue;
        final md5Lower = md5File.name.toLowerCase();
        if (md5Lower == '${main.name.toLowerCase()}.md5' ||
            (main.name.toLowerCase() == 'index.js' &&
                md5Lower == 'index.md5')) {
          companions.add(md5File);
          usedMd5.add(md5File.path);
          break;
        }
      }
      candidates.add(_Candidate(
        kind: 'js',
        displayName: mainBase,
        mainFile: main,
        companions: companions,
      ));
    }
    for (final config in configs) {
      if (!usedConfigs.contains(config.path)) {
        notes.add('「${config.name}」是伴生配置，需与 index.js 一起选中，已跳过');
      }
    }
    for (final md5File in md5Files) {
      if (!usedMd5.contains(md5File.path)) {
        notes.add('「${md5File.name}」只是校验文件，需与 index.js 成套选中，已跳过');
      }
    }
    return candidates;
  }

  static String _stripExt(String name, String ext) {
    if (name.toLowerCase().endsWith(ext)) {
      final stripped = name.substring(0, name.length - ext.length);
      if (stripped.isNotEmpty) return stripped;
    }
    return name;
  }

  /// 注册一个候选：读主文件算 md5 判重 → 落主副本 → 注册条目。
  /// 任一步失败进 notes 并返回 null，不留半成品目录。
  static Future<SubscriptionEntry?> _registerCandidate({
    required SubscriptionManager manager,
    required _Candidate candidate,
    required Set<String> batchMd5,
    required List<String> notes,
  }) async {
    final id = const Uuid().v4();
    final root = await LocalSourceStore.rootDir();
    final entryDir = Directory('${root.path}/$id');
    try {
      final String kind;
      final String entryRel;
      final String contentMd5;
      if (candidate.kind == 'zip') {
        final extracted = await _extractZip(candidate, entryDir, notes);
        if (extracted == null) return null;
        kind = extracted.kind;
        entryRel = extracted.entryRel;
        contentMd5 = extracted.contentMd5;
      } else {
        kind = candidate.kind;
        final mainBytes = await File(candidate.mainFile.path).readAsBytes();
        if (mainBytes.isEmpty) {
          notes.add('「${candidate.mainFile.name}」是空文件，已跳过');
          return null;
        }
        contentMd5 = SubscriptionScriptCache.md5Hex(mainBytes);
        // .md5 伴生校验：对不上说明成套文件不匹配，导入了
        // 换源也必失败，导入期就明确拒绝。
        for (final companion in candidate.companions) {
          if (!companion.name.toLowerCase().endsWith('.md5')) continue;
          final text = await File(companion.path).readAsString();
          final expected = SubscriptionScriptCache.extractMd5(text);
          if (expected == null) {
            notes.add('「${companion.name}」里没有有效的 md5，已跳过整套');
            return null;
          }
          if (expected != contentMd5) {
            notes.add('「${candidate.mainFile.name}」与校验文件 md5 对不上，已跳过整套');
            return null;
          }
        }
        if (kind == 'json') {
          final problem = _jsonConfigProblem(mainBytes);
          if (problem != null) {
            notes.add('「${candidate.mainFile.name}」$problem，已跳过');
            return null;
          }
        }
        entryRel = candidate.mainFile.name;
        await entryDir.create(recursive: true);
        await File(candidate.mainFile.path)
            .copy('${entryDir.path}/$entryRel');
        for (final companion in candidate.companions) {
          await File(companion.path)
              .copy('${entryDir.path}/${companion.name}');
        }
      }
      final existing = manager.findLocalByMd5(contentMd5);
      if (existing != null || batchMd5.contains(contentMd5)) {
        notes.add(existing != null
            ? '「${candidate.displayName}」与已导入的「${existing.name}」内容相同，已跳过'
            : '「${candidate.displayName}」与本批另一条内容相同，已跳过');
        await _deleteQuietly(entryDir);
        return null;
      }
      final entry = manager.addLocalEntry(
        id: id,
        name: candidate.displayName,
        address: 'local://$id/$entryRel',
        localDir: '${LocalSourceStore.rootName}/$id',
        localKind: kind,
        localMd5: contentMd5,
      );
      if (entry == null) {
        notes.add('「${candidate.displayName}」注册失败，已跳过');
        await _deleteQuietly(entryDir);
        return null;
      }
      batchMd5.add(contentMd5);
      return entry;
    } catch (e) {
      notes.add('「${candidate.displayName}」导入失败：$e');
      await _deleteQuietly(entryDir);
      return null;
    }
  }

  /// JSON 配置导入期校验：必须是 JSON 对象。无 spider 不拒绝
  /// ——换源时既有链会报 stage=config 的明确错误（与远程
  /// JSON 订阅同口径），导入期不替用户下结论。
  static String? _jsonConfigProblem(Uint8List bytes) {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      return '不是合法 JSON';
    }
    if (decoded is! Map<String, dynamic>) return '顶层不是 JSON 对象';
    return null;
  }

  /// 解压 ZIP 到条目目录（保相对结构）并找入口：优先最浅的
  /// index.js（同目录 index.config.js 自然成伴生），其次配置
  /// JSON（优先 config.json/index.json，其次带 spider 的，
  /// 再次任意 JSON 对象），R48 起最后兜底最浅的 .py（包内单
  /// PY 源，kind='py'）。路径穿越（../、绝对路径）整包拒绝；
  /// __MACOSX/.DS_Store 垃圾条目跳过。找不到入口明确报错。
  static Future<({String kind, String entryRel, String contentMd5})?>
      _extractZip(
    _Candidate candidate,
    Directory entryDir,
    List<String> notes,
  ) async {
    final zipBytes = await File(candidate.mainFile.path).readAsBytes();
    Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(zipBytes);
    } catch (e) {
      notes.add('「${candidate.mainFile.name}」解压失败（可能已损坏或有密码）：$e');
      return null;
    }
    final files = <({String rel, Uint8List bytes})>[];
    var totalBytes = 0;
    for (final item in archive) {
      if (!item.isFile) continue;
      var rel = item.name.replaceAll('\\', '/');
      while (rel.startsWith('./')) {
        rel = rel.substring(2);
      }
      if (rel.startsWith('__MACOSX/') || rel.endsWith('/.DS_Store') ||
          rel == '.DS_Store') {
        continue;
      }
      if (rel.startsWith('/') ||
          rel.split('/').any((seg) => seg == '..' || seg == '.' || seg.isEmpty)) {
        notes.add('「${candidate.mainFile.name}」含不安全路径「${item.name}」，整包拒绝');
        return null;
      }
      final bytes = Uint8List.fromList(item.content);
      totalBytes += bytes.length;
      if (files.length >= _maxZipEntries ||
          totalBytes > _maxZipTotalBytes) {
        notes.add('「${candidate.mainFile.name}」解压后过大，已拒绝');
        return null;
      }
      files.add((rel: rel, bytes: bytes));
    }
    if (files.isEmpty) {
      notes.add('「${candidate.mainFile.name}」是空包，已跳过');
      return null;
    }
    int depth(String rel) => rel.split('/').length;
    String base(String rel) => rel.split('/').last.toLowerCase();
    final jsEntries = files.where((f) => base(f.rel) == 'index.js').toList()
      ..sort((a, b) => depth(a.rel).compareTo(depth(b.rel)));
    ({String rel, Uint8List bytes})? entryFile;
    var kind = 'js';
    if (jsEntries.isNotEmpty) {
      entryFile = jsEntries.first;
    } else {
      final jsonFiles =
          files.where((f) => base(f.rel).endsWith('.json')).toList()
            ..sort((a, b) => depth(a.rel).compareTo(depth(b.rel)));
      for (final f in jsonFiles) {
        if (base(f.rel) == 'config.json' || base(f.rel) == 'index.json') {
          if (_jsonConfigProblem(f.bytes) == null) {
            entryFile = f;
            break;
          }
        }
      }
      if (entryFile == null) {
        for (final f in jsonFiles) {
          if (_jsonConfigProblem(f.bytes) != null) continue;
          final decoded = jsonDecode(utf8.decode(f.bytes));
          if (decoded is Map<String, dynamic> &&
              (decoded['spider'] ?? '').toString().trim().isNotEmpty) {
            entryFile = f;
            break;
          }
        }
      }
      // 任意 JSON 对象兜底只在包内没有 .py 时用：带 .py 的包
      // 里随手放的 .json 多半是蜘蛛的附属数据，误认成配置入口
      // 换源必报无 spider；.py 入口在下方兜底认领。
      if (entryFile == null &&
          !files.any((f) => base(f.rel).endsWith('.py'))) {
        for (final f in jsonFiles) {
          if (_jsonConfigProblem(f.bytes) == null) {
            entryFile = f;
            break;
          }
        }
      }
      kind = 'json';
    }
    if (entryFile == null) {
      // R48：包内没有 JS/JSON 入口时认最浅的 .py 作单 PY 源
      // 入口（同目录依赖文件随包保结构，runner 按路径加载时
      // 会把所在目录加进 sys.path）。多个 .py 取最浅一个，
      // 其余作依赖文件保留，不逐个注册成源。
      final pyEntries =
          files.where((f) => base(f.rel).endsWith('.py')).toList()
            ..sort((a, b) => depth(a.rel).compareTo(depth(b.rel)));
      if (pyEntries.isNotEmpty) {
        entryFile = pyEntries.first;
        kind = 'py';
      }
    }
    if (entryFile == null) {
      notes.add(
          '「${candidate.mainFile.name}」包内未找到 index.js、配置 JSON 或 .py 入口，已跳过');
      return null;
    }
    if (entryFile.bytes.isEmpty) {
      notes.add('「${candidate.mainFile.name}」入口文件是空的，已跳过');
      return null;
    }
    await entryDir.create(recursive: true);
    for (final f in files) {
      final out = File('${entryDir.path}/${f.rel}');
      await out.parent.create(recursive: true);
      await out.writeAsBytes(f.bytes, flush: true);
    }
    return (
      kind: kind,
      entryRel: entryFile.rel,
      contentMd5: SubscriptionScriptCache.md5Hex(entryFile.bytes),
    );
  }

  static Future<void> _deleteQuietly(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }
}

/// 一个待注册候选：主文件 + 伴生文件（config/.md5，仅 js）。
class _Candidate {
  const _Candidate({
    required this.kind,
    required this.displayName,
    required this.mainFile,
    this.companions = const <({String name, String path})>[],
  });

  /// 'js' / 'py' / 'json' / 'zip'（zip 注册时归一到 js/json/py）。
  final String kind;
  final String displayName;
  final ({String name, String path}) mainFile;
  final List<({String name, String path})> companions;
}
