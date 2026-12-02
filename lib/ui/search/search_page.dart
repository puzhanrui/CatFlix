import 'dart:async';

import 'package:flutter/material.dart';

import '../../api/node_cat_client.dart';
import '../../core/models/search_entry.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/match_collector.dart';
import '../../data/store.dart';
import '../../engine/runtime.dart';
import '../../engine/source_manager.dart';
import '../../engine/source_restore.dart';
import '../../widgets/empty_state.dart';
import 'search_board.dart';
import 'source_category_rail.dart';

/// 搜索页（猫源 fan-out，S01-S08）。代次保护 searchSerial 挡旧词迟到回调（S08）。
class SearchPage extends StatefulWidget {
  const SearchPage({super.key, required this.store, this.onTapItem});

  final Store store;
  final void Function(VideoItem item)? onTapItem;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final TextEditingController _controller = TextEditingController();
  final MatchCollector _collector = MatchCollector();
  late final NodeCatClient _client;

  int _searchSerial = 0;
  SearchProgress _progress =
      const SearchProgress(searched: 0, total: 0, found: 0, finished: true);
  String _selectedKey = 'all';
  bool _searched = false;

  /// 冷启动恢复完成后只自动重搜一次，避免 setSites/setActiveSource 两次通知导致重复搜索。
  bool _autoResearchedAfterRestore = false;

  /// 站点清单直接读全局 Store（换源后 sourceChanged → Store.setSites 自动刷新）。
  List<Site> get _sites => widget.store.sites;

  @override
  void initState() {
    super.initState();
    _client = NodeCatClient(manager: _managerForSearch());
    widget.store.addListener(_onStoreChanged);
  }

  void _onStoreChanged() {
    if (!mounted) return;
    setState(() {}); // 换源导致站点变化时重建分类栏。
    // 冷启动恢复让源就绪后，若用户此前已搜过词，自动重搜一次；
    // serial 代次保护会作废恢复前那轮"0 源"搜索的结果。
    final keyword = _controller.text.trim();
    if (_sites.isNotEmpty &&
        _searched &&
        !_autoResearchedAfterRestore &&
        keyword.isNotEmpty) {
      _autoResearchedAfterRestore = true;
      _submit(keyword);
    }
  }

  /// 共享 App 注入的同一 SourceManager（动态端口单一真相源）。
  SourceManager _managerForSearch() => AppRuntime.instance.manager;

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    _controller.dispose();
    super.dispose();
  }

  void _submit(String keyword) {
    final kw = keyword.trim();
    if (kw.isEmpty) return;
    final serial = ++_searchSerial; // 代次 +1，迟到回调作废。
    setState(() {
      _searched = true;
      _selectedKey = 'all';
      _progress = const SearchProgress(searched: 0, total: 0, found: 0);
    });
    _consume(kw, serial);
  }

  Future<void> _consume(String kw, int serial) async {
    await for (final progress in _collector.fanOut(
      _sites,
      kw,
      fetcher: (site) => _client.search(site, kw),
      serial: serial,
      currentSerial: () => _searchSerial,
    )) {
      if (serial != _searchSerial) continue; // 旧词结果丢弃（S08）。
      if (!mounted) return;
      setState(() => _progress = progress);
    }
  }

  Map<String, String> get _siteNames {
    final map = <String, String>{};
    for (final s in _sites) {
      map[s.key] = s.displayName.isEmpty ? s.name : s.displayName;
    }
    return map;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('搜索')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: TextField(
              controller: _controller,
              decoration: InputDecoration(
                hintText: '输入片名搜索猫源…',
                prefixIcon: const Icon(Icons.search),
                border:
                    OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
              ),
              textInputAction: TextInputAction.search,
              onSubmitted: _submit,
            ),
          ),
          if (_searched)
            Expanded(
              // 冷启动尚未恢复出源时，不再显示误导性的"已搜完 0 个源 · 共 0 条结果"。
              child: _sites.isEmpty
                  ? _buildNoSourceState()
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SourceCategoryRail(
                          sites: _sites,
                          countsByKey: _countsBySite(),
                          selectedKey: _selectedKey,
                          onSelect: (key) => setState(() => _selectedKey = key),
                        ),
                        Expanded(
                          child: SearchBoard(
                            progress: _progress,
                            selectedKey: _selectedKey,
                            siteNames: _siteNames,
                            onTapItem: widget.onTapItem,
                            onRetry: () => _submit(_controller.text),
                          ),
                        ),
                      ],
                    ),
            )
          else
            Expanded(
              child: Center(
                child: Text('输入片名，全源并发搜索',
                    style: Theme.of(context).textTheme.bodyMedium),
              ),
            ),
        ],
      ),
    );
  }

  /// 空源态：明确告诉用户当前没有源以及该做什么，而不是"搜完 0 个源"。
  Widget _buildNoSourceState() {
    final restoring = SourceRestore.instance.isRestoring;
    return EmptyState(
      icon: Icons.cloud_off_outlined,
      title: restoring ? '源加载中…' : '尚未加载源',
      message: restoring ? '正在自动恢复上次使用的源，请稍候…' : '请到 设置→订阅与源 点「换源」，或点下方按钮重新加载',
      actionLabel: restoring ? null : '重新加载源',
      onAction: restoring ? null : () => unawaited(_retryRestore()),
    );
  }

  /// 手动重试恢复；成功后用当前关键词重搜。
  Future<void> _retryRestore() async {
    final ok = await SourceRestore.instance.restore();
    if (!mounted || !ok) return;
    final keyword = _controller.text.trim();
    if (keyword.isNotEmpty) _submit(keyword);
  }

  Map<String, int> _countsBySite() {
    final counts = <String, int>{};
    for (final item in _progress.entries) {
      counts[item.siteKey] = (counts[item.siteKey] ?? 0) + 1;
    }
    return counts;
  }
}
