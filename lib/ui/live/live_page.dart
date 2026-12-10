import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/logging/app_logger.dart';
import '../../core/models/live_source.dart';
import '../../core/models/play_result.dart';
import '../../data/live_registry.dart';
import '../../data/store.dart';
import '../../player/player_session.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../player/player_page.dart';

/// R54：直播频道列表页（biecuile 风格：黑底、毛玻璃胶囊、紧凑行）。
///
/// 结构：顶部返回 + 标题（当前源名）→ 直播源胶囊行（虎牙/斗鱼/
/// B站/YY轮播等，来自 LiveRegistry 当前构成）→ 搜索框（频道名
/// 过滤）→ 按分组（group-title / #genre#）分节的频道行。
/// 点频道以直链 + headers 进现有播放器（isLive 适配控件）。
/// 空/失败状态诚实呈现并给重试；jar 直播被过滤时在页脚明示。
class LivePage extends StatefulWidget {
  const LivePage({super.key, required this.store});

  final Store store;

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  final TextEditingController _search = TextEditingController();
  String _query = '';
  int _sourceIndex = 0;
  bool _loading = false;
  String? _error;
  List<LiveChannel> _channels = const <LiveChannel>[];

  LiveRegistry get _registry => LiveRegistry.instance;

  @override
  void initState() {
    super.initState();
    _registry.addListener(_onRegistryChanged);
    unawaited(_load(force: false));
  }

  @override
  void dispose() {
    _registry.removeListener(_onRegistryChanged);
    _search.dispose();
    super.dispose();
  }

  void _onRegistryChanged() {
    if (!mounted) return;
    // 换源后构成变化：回到第一个直播源重新拉频道。
    setState(() {
      _sourceIndex = 0;
      _channels = const <LiveChannel>[];
      _error = null;
    });
    unawaited(_load(force: false));
  }

  LiveSourceEntry? get _currentSource {
    final sources = _registry.sources;
    if (sources.isEmpty) return null;
    return sources[_sourceIndex.clamp(0, sources.length - 1)];
  }

  Future<void> _load({required bool force}) async {
    final source = _currentSource;
    if (source == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final channels =
          await _registry.fetchChannels(source, force: force);
      if (!mounted) return;
      // 拉取期间用户切了直播源：结果作废，等新源自己的加载。
      if (_currentSource?.url != source.url) return;
      setState(() {
        _channels = channels;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      if (_currentSource?.url != source.url) return;
      setState(() {
        _channels = const <LiveChannel>[];
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _play(LiveChannel channel) {
    final source = _currentSource;
    final headers = <String, String>{
      if (source != null) ...source.requestHeaders,
      ...channel.headers,
    };
    AppLogger.instance.info(
      '直播点播[stage=live-play] source=${source?.name ?? ''} '
      'channel=${channel.name} group=${channel.group} '
      'host=${Uri.tryParse(channel.url)?.host ?? '?'} '
      'headerKeys=${headers.keys.join(',')}',
      screen: '直播',
      operation: 'play',
    );
    final session = PlayerSession.instance;
    session.start(
      line: PlayResult(url: channel.url, headers: headers, flag: '直播'),
      sessionKey:
          'live::${source?.name ?? ''}::${channel.name}::${channel.url.hashCode}',
      store: widget.store,
      title: channel.name,
      episodeName: source?.name,
      isLive: true,
    );
    session.beginFullscreen();
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage.session(session),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final sources = _registry.sources;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(),
            if (sources.isNotEmpty) _sourceCapsules(sources),
            _searchField(),
            Expanded(child: _body()),
            if (_registry.jarLiveCount > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: Text(
                  '另有 ${_registry.jarLiveCount} 个 jar 直播源'
                  '${_registry.jarLiveNames.isEmpty ? '' : '（${_registry.jarLiveNames.join('、')}）'}'
                  '为 Android 插件，iOS 不支持，已过滤',
                  style:
                      const TextStyle(color: Colors.white38, fontSize: 12),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 16, 2),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_ios_new,
                color: Colors.white, size: 20),
            tooltip: '返回',
            onPressed: () => Navigator.of(context).pop(),
          ),
          const Icon(Icons.live_tv, color: AppTheme.pink, size: 22),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '直播',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.bold),
                ),
                if (_registry.entryName.isNotEmpty)
                  Text(
                    _registry.entryName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Colors.white54, fontSize: 12),
                  ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.refresh, color: Colors.white, size: 22),
            tooltip: '重新拉取频道列表',
            onPressed: _loading ? null : () => unawaited(_load(force: true)),
          ),
        ],
      ),
    );
  }

  Widget _sourceCapsules(List<LiveSourceEntry> sources) {
    return SizedBox(
      height: 46,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        itemCount: sources.length,
        itemBuilder: (context, index) {
          final selected = index == _sourceIndex;
          return Padding(
            padding: const EdgeInsets.only(right: 8),
            child: GestureDetector(
              onTap: () {
                if (index == _sourceIndex) return;
                setState(() {
                  _sourceIndex = index;
                  _channels = const <LiveChannel>[];
                  _error = null;
                });
                unawaited(_load(force: false));
              },
              child: GlassSurface(
                borderRadius: const BorderRadius.all(Radius.circular(16)),
                tintOpacity: selected ? 0.85 : 0.32,
                tintColor: selected ? AppTheme.pink : Colors.black,
                borderOpacity: selected ? 0.0 : 0.18,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: Text(
                  sources[index].name,
                  style: TextStyle(
                    color: selected ? Colors.white : Colors.white70,
                    fontSize: 14,
                    fontWeight:
                        selected ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _searchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: TextField(
        controller: _search,
        style: const TextStyle(color: Colors.white, fontSize: 15),
        decoration: InputDecoration(
          hintText: '搜索频道',
          hintStyle: const TextStyle(color: Colors.white38, fontSize: 15),
          prefixIcon:
              const Icon(Icons.search, color: Colors.white54, size: 20),
          suffixIcon: _query.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(Icons.close,
                      color: Colors.white54, size: 18),
                  tooltip: '清除搜索',
                  onPressed: () {
                    _search.clear();
                    setState(() => _query = '');
                  },
                ),
          filled: true,
          fillColor: AppTheme.darkSurface,
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(20),
            borderSide: BorderSide.none,
          ),
        ),
        onChanged: (v) => setState(() => _query = v.trim()),
      ),
    );
  }

  Widget _body() {
    if (_registry.sources.isEmpty) {
      return const EmptyState(
        icon: Icons.live_tv_outlined,
        title: '当前源没有直播',
        message: '换到含直播的源（配置 lives 或 m3u/txt 列表）后，'
            '这里会显示频道列表。',
      );
    }
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(color: AppTheme.pink),
      );
    }
    if (_error != null) {
      return EmptyState(
        icon: Icons.cloud_off_outlined,
        title: '频道列表拉取失败',
        message: _error!,
        actionLabel: '重试',
        onAction: () => unawaited(_load(force: true)),
      );
    }
    final query = _query.toLowerCase();
    final filtered = query.isEmpty
        ? _channels
        : _channels
            .where((c) => c.name.toLowerCase().contains(query))
            .toList();
    if (filtered.isEmpty) {
      return EmptyState(
        icon: Icons.search_off_outlined,
        title: _query.isEmpty ? '暂无频道' : '没有匹配「$_query」的频道',
        message: _query.isEmpty ? '该直播源列表为空。' : '换个关键词试试。',
      );
    }
    // 按分组保序分节；无分组归「全部频道」。
    final groups = <String, List<LiveChannel>>{};
    for (final channel in filtered) {
      final key = channel.group.isEmpty ? '全部频道' : channel.group;
      groups.putIfAbsent(key, () => <LiveChannel>[]).add(channel);
    }
    final rows = <Widget>[];
    for (final entry in groups.entries) {
      rows.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Row(
          children: [
            Text(
              entry.key,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold),
            ),
            const SizedBox(width: 8),
            Text(
              '${entry.value.length}',
              style: const TextStyle(color: Colors.white38, fontSize: 12),
            ),
          ],
        ),
      ));
      for (final channel in entry.value) {
        rows.add(_channelRow(channel));
      }
    }
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: rows,
    );
  }

  Widget _channelRow(LiveChannel channel) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 3, 16, 3),
      child: GestureDetector(
        onTap: () => _play(channel),
        child: GlassSurface(
          borderRadius: const BorderRadius.all(Radius.circular(14)),
          tintOpacity: 0.32,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              _logo(channel),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  channel.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      const TextStyle(color: Colors.white, fontSize: 15),
                ),
              ),
              const Icon(Icons.play_circle_fill,
                  color: AppTheme.pink, size: 24),
            ],
          ),
        ),
      ),
    );
  }

  Widget _logo(LiveChannel channel) {
    const fallback = Icon(Icons.live_tv, color: Colors.white54, size: 20);
    if (channel.logo.isEmpty ||
        !(channel.logo.startsWith('http://') ||
            channel.logo.startsWith('https://'))) {
      return const SizedBox(width: 36, height: 36, child: fallback);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Image.network(
        channel.logo,
        width: 36,
        height: 36,
        fit: BoxFit.cover,
        errorBuilder: (context, error, stackTrace) =>
            const SizedBox(width: 36, height: 36, child: fallback),
      ),
    );
  }
}
