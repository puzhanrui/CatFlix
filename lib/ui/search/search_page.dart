import 'package:flutter/material.dart';

import '../../api/node_cat_client.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/search_entry.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/match_collector.dart';
import '../../data/store.dart';
import '../../engine/runtime.dart';
import '../../engine/source_manager.dart';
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
  SearchProgress _progress = const SearchProgress(searched: 0, total: 0, found: 0, finished: true);
  String _selectedKey = 'all';
  bool _searched = false;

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
    AppLogger.instance.info('搜索开始 kw=$kw 源池=${_sites.length}', screen: '搜索', operation: 'submit');
    final serial = ++_searchSerial; // 代次 +1，迟到回调作废。
    setState(() {
      _searched = true;
      _selectedKey = 'all';
      _progress = const SearchProgress(searched: 0, total: 0, found: 0);
    });
    _consume(kw, serial);
  }

  Future<void> _consume(String kw, int serial) async {
    var emptyLogged = false; // 零结果告警每轮只记一次，避免重复远程上报。
    await for (final progress in _collector.fanOut(
      _sites,
      kw,
      fetcher: (site) => _client.search(site, kw),
      serial: serial,
      currentSerial: () => _searchSerial,
    )) {
      if (serial != _searchSerial) continue; // 旧词结果丢弃（S08），旧词也不记日志。
      if (!mounted) return;
      setState(() => _progress = progress);
      // finished 快照且源池非空却零命中 → 告警（触发远程上报），每轮只记一次。
      if (progress.finished && progress.found == 0 && progress.total > 0 && !emptyLogged) {
        AppLogger.instance.warn(
          '搜索零结果 kw=$kw 源池=${progress.total}',
          screen: '搜索',
          operation: 'empty',
        );
        emptyLogged = true;
      }
    }
    // 流关闭即搜索完成：仅当前代次（未被新词取代）才记汇总，避免给旧词记日志。
    if (serial == _searchSerial) {
      AppLogger.instance.info(
        '搜索完成 kw=$kw 已搜${_progress.searched}/${_progress.total} 命中${_progress.found}',
        screen: '搜索',
        operation: 'done',
      );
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
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
              ),
              textInputAction: TextInputAction.search,
              onSubmitted: _submit,
            ),
          ),
          if (_searched)
            // MiraPlay 帧30/37：左侧源菜单 + 右侧视频海报网格。
            Expanded(
              child: Row(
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
                child: Text('输入片名，全源并发搜索', style: Theme.of(context).textTheme.bodyMedium),
              ),
            ),
        ],
      ),
    );
  }

  Map<String, int> _countsBySite() {
    final counts = <String, int>{};
    for (final item in _progress.entries) {
      counts[item.siteKey] = (counts[item.siteKey] ?? 0) + 1;
    }
    return counts;
  }
}
