import 'dart:async';

import 'package:flutter/material.dart';

import '../../api/node_cat_client.dart';
import '../../core/models/play_result.dart';
import '../../core/models/video_item.dart';
import '../../data/store.dart';
import '../../engine/runtime.dart';
import '../../engine/source_restore.dart';
import '../../widgets/empty_state.dart';
import '../player/player_page.dart';
import 'match_group.dart';

/// 匹配资源列表页（P05）：列出全部匹配源并按来源分组，用户点哪个播哪个，
/// 不再自动选一个、不再干转圈；含来源筛选 chip、空态、加载可取消。
class MatchResourcesPage extends StatefulWidget {
  const MatchResourcesPage({super.key, required this.store, this.target});

  final Store store;

  /// 从搜索/详情点进来的目标条目；为空时展示最近匹配的占位说明。
  final VideoItem? target;

  @override
  State<MatchResourcesPage> createState() => _MatchResourcesPageState();
}

class _MatchResourcesPageState extends State<MatchResourcesPage> {
  final List<MatchGroup> _groups = <MatchGroup>[];
  bool _loading = false;
  bool _cancelled = false;
  String _activeFilter = 'all';

  @override
  void initState() {
    super.initState();
    if (widget.target != null) _load();
  }

  Future<void> _load() async {
    final target = widget.target!;
    final sites = widget.store.sites;
    // 冷启动尚未恢复出源：不进入转圈，交给 build 的空源态提示用户。
    if (sites.isEmpty) return;
    setState(() {
      _loading = true;
      _cancelled = false;
    });
    final manager = AppRuntime.instance.manager;
    final client = NodeCatClient(manager: manager);
    final groups = <MatchGroup>[];
    for (final site in sites) {
      if (_cancelled) break;
      try {
        final results = await client.play(site, '', target.id);
        if (results.isNotEmpty) {
          groups.add(MatchGroup(
              siteKey: site.key, siteName: site.displayName, results: results));
        }
      } catch (_) {
        // 单源失败只弃该源（P05 不刷屏）。
      }
    }
    if (!mounted) return;
    setState(() {
      _groups
        ..clear()
        ..addAll(groups);
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.target?.title ?? '匹配资源'),
        actions: [
          if (_loading)
            IconButton(
              icon: const Icon(Icons.close),
              tooltip: '取消',
              onPressed: () => setState(() => _cancelled = true),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : widget.store.sites.isEmpty
              ? _buildNoSourceState()
              : _groups.isEmpty
                  ? EmptyState(
                      icon: Icons.play_arrow,
                      title: '没有匹配资源',
                      message: '该片名在所有源中均无播放线路',
                      actionLabel: '用原名重试',
                      onAction: widget.target != null ? _load : null,
                    )
                  : Column(
                      children: [
                        MatchFilterChips(
                          groups: _groups,
                          activeKey: _activeFilter,
                          onSelect: (key) =>
                              setState(() => _activeFilter = key),
                        ),
                        Expanded(child: _list()),
                      ],
                    ),
    );
  }

  /// 空源态：明确提示未加载源及处理方式，而不是"没有匹配资源"。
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

  /// 手动重试恢复，成功后立即重新匹配。
  Future<void> _retryRestore() async {
    final ok = await SourceRestore.instance.restore();
    if (!mounted || !ok) return;
    _load();
  }

  Widget _list() {
    final groups = _activeFilter == 'all'
        ? _groups
        : _groups.where((g) => g.siteKey == _activeFilter).toList();
    return ListView.builder(
      padding: const EdgeInsets.all(10),
      itemCount: groups.length,
      itemBuilder: (context, i) {
        final g = groups[i];
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(g.siteName,
                    style: const TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 6),
                for (final r in g.results)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.play_circle_outline),
                    title: Text(r.flag.isEmpty
                        ? '线路 ${r.line + 1}'
                        : '线路 ${r.line + 1} · ${r.flag}'),
                    onTap: () => _openPlayer(r, g.siteKey),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _openPlayer(PlayResult line, String siteKey) {
    // P05：用户点哪个播哪个；进入播放页（P01/P02/P03：prepare + MPV + 续播）。
    final target = widget.target;
    final sessionKey = '${siteKey}::${target?.id ?? line.url}';
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage(
        line: line,
        sessionKey: sessionKey,
        store: widget.store,
        title: target?.title ?? '播放',
      ),
    ));
  }
}
