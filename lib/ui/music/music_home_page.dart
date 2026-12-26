import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_toast.dart';
import '../../core/logging/app_logger.dart';
import '../../data/subscription_manager.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/music_waveform.dart';
import '../../widgets/theme.dart';
import 'lx_playback_controller.dart';
import 'lx_search_service.dart';
import 'music_catalog_service.dart';
import 'music_keepalive.dart';
import 'music_library_store.dart';
import 'music_player_page.dart';

/// R137：音乐区（照 dong 参考视频结构 + 设计图2）。
/// 搜索 / 推荐 / 排行 / 歌单 / 歌手 / 我的五标签，
/// 每日推荐、快捷入口、推荐歌单、热门歌曲，底部迷你
/// 条点开播放页。目录数据接 QQ/网易云公开接口，点播
/// 经当前洛雪音源取链原生播放。未添加音源时诚实显示
/// 未连接并引导去资源页添加（目录可浏览，点播提示）。
class MusicHomePage extends StatefulWidget {
  const MusicHomePage({super.key, this.initialEntry});

  /// 资源页洛雪卡片点开时传入该音源；媒体页唱片入口
  /// 不传，自动选第一个已导入 LX 源。
  final SubscriptionEntry? initialEntry;

  @override
  State<MusicHomePage> createState() => _MusicHomePageState();
}

class _MusicHomePageState extends State<MusicHomePage> {
  final TextEditingController _searchController =
      TextEditingController();

  List<SubscriptionEntry> _lxEntries = const <SubscriptionEntry>[];
  SubscriptionEntry? _entry;
  bool _entryLoading = true;
  String? _entryError;

  /// 当前目录/搜索平台：'wy' 网易云 / 'tx' QQ 音乐。
  String _platform = 'wy';

  int _tab = 0; // 0推荐 1排行 2歌单 3歌手 4我的
  static const List<String> _tabLabels = <String>[
    '推荐',
    '排行',
    '歌单',
    '歌手',
    '我的',
  ];

  // 推荐页数据
  bool _homeLoading = false;
  String? _homeError;
  List<MusicPlaylist> _recommendPlaylists =
      const <MusicPlaylist>[];
  List<LxSong> _hotSongs = const <LxSong>[];
  int _hotOffset = 0;

  // 各标签数据（懒加载，平台切换后失效重拉）
  CatalogResult<MusicRankChart>? _ranks;
  CatalogResult<MusicPlaylist>? _playlists;
  CatalogResult<MusicArtist>? _artists;
  bool _tabLoading = false;

  // 搜索
  bool _searching = false;
  bool _searched = false;
  int _searchType = 0; // 0歌曲 1歌单 2歌手
  List<LxSong> _searchSongs = const <LxSong>[];
  List<MusicPlaylist> _searchPlaylists = const <MusicPlaylist>[];
  List<MusicArtist> _searchArtists = const <MusicArtist>[];
  String? _searchError;

  LxPlaybackController get _controller =>
      LxPlaybackController.instance;

  @override
  void initState() {
    super.initState();
    _controller.onToast = (message, isError) {
      if (mounted) showAppToast(context, message, isError: isError);
    };
    _controller.addListener(_onChanged);
    MusicKeepAlive.instance.addListener(_onChanged);
    MusicLibraryStore.instance.addListener(_onChanged);
    unawaited(_init());
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    MusicKeepAlive.instance.removeListener(_onChanged);
    MusicLibraryStore.instance.removeListener(_onChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _init() async {
    await MusicLibraryStore.instance.ensureLoaded();
    final prefs = await SharedPreferences.getInstance();
    final entries = SubscriptionManager(prefs)
        .entries
        .where((e) => e.isLx)
        .toList();
    if (!mounted) return;
    SubscriptionEntry? chosen = widget.initialEntry;
    if (chosen == null && entries.isNotEmpty) {
      // 优先正在播的音源，其次第一个。
      final playingId = MusicKeepAlive.instance.externalEntryId;
      chosen = entries.firstWhere(
        (e) => e.id == playingId,
        orElse: () => entries.first,
      );
    }
    setState(() {
      _lxEntries = entries;
      _entry = chosen;
      _entryLoading = false;
    });
    if (chosen != null) {
      final error = await _controller.setEntry(chosen);
      if (!mounted) return;
      setState(() => _entryError = error);
      // 平台默认选脚本声明的第一个（wy 优先）。
      final sources = _controller.sources;
      if (sources.isNotEmpty && !sources.containsKey(_platform)) {
        _platform = sources.containsKey('tx') ? 'tx' : 'wy';
      }
    }
    AppLogger.instance.info(
      '[stage=music-home] open entries=${entries.length} '
      'platform=$_platform connected=${chosen != null}',
      screen: '音乐',
      operation: 'music-home',
    );
    await _loadHome();
  }

  Future<void> _switchEntry(SubscriptionEntry entry) async {
    setState(() {
      _entry = entry;
      _entryError = null;
    });
    final error = await _controller.setEntry(entry);
    if (!mounted) return;
    setState(() => _entryError = error);
    if (error != null) {
      showAppToast(context, error, isError: true);
    }
  }

  Future<void> _switchPlatform(String platform) async {
    if (platform == _platform) return;
    setState(() {
      _platform = platform;
      _ranks = null;
      _playlists = null;
      _artists = null;
      _hotOffset = 0;
      _searched = false;
      _searchSongs = const <LxSong>[];
      _searchPlaylists = const <MusicPlaylist>[];
      _searchArtists = const <MusicArtist>[];
      _searchError = null;
    });
    await _loadHome();
    await _loadTabIfNeeded();
  }

  Future<void> _loadHome() async {
    setState(() {
      _homeLoading = true;
      _homeError = null;
    });
    final results = await Future.wait([
      MusicCatalogService.recommendPlaylists(_platform),
      MusicCatalogService.hotSongs(_platform, limit: 30),
    ]);
    if (!mounted) return;
    final playlists = results[0] as CatalogResult<MusicPlaylist>;
    final hot = results[1] as CatalogResult<LxSong>;
    setState(() {
      _homeLoading = false;
      _recommendPlaylists = playlists.items;
      _hotSongs = hot.items;
      _homeError = playlists.error ?? hot.error;
    });
  }

  Future<void> _loadTabIfNeeded() async {
    if (_tabLoading) return;
    if (_tab == 1 && _ranks == null) {
      setState(() => _tabLoading = true);
      final result =
          await MusicCatalogService.rankCharts(_platform);
      if (!mounted) return;
      setState(() {
        _ranks = result;
        _tabLoading = false;
      });
    } else if (_tab == 2 && _playlists == null) {
      setState(() => _tabLoading = true);
      final result = await MusicCatalogService
          .recommendPlaylists(_platform, limit: 30);
      if (!mounted) return;
      setState(() {
        _playlists = result;
        _tabLoading = false;
      });
    } else if (_tab == 3 && _artists == null) {
      setState(() => _tabLoading = true);
      final result =
          await MusicCatalogService.hotArtists(_platform);
      if (!mounted) return;
      setState(() {
        _artists = result;
        _tabLoading = false;
      });
    }
  }

  Future<void> _search() async {
    final keyword = _searchController.text.trim();
    if (keyword.isEmpty) {
      showAppToast(context, '请输入歌名、歌手或歌单', isError: true);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _searching = true;
      _searchError = null;
    });
    AppLogger.instance.info(
      '[stage=music-search] platform=$_platform type=$_searchType',
      screen: '音乐',
      operation: 'music-search',
    );
    if (_searchType == 0) {
      final result = await LxSearchService.search(_platform, keyword);
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searched = true;
        _searchSongs = result.songs;
        _searchError = result.error;
      });
    } else if (_searchType == 1) {
      final result = await MusicCatalogService.searchPlaylists(
          _platform, keyword);
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searched = true;
        _searchPlaylists = result.items;
        _searchError = result.error;
      });
    } else {
      final result = await MusicCatalogService.searchArtists(
          _platform, keyword);
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searched = true;
        _searchArtists = result.items;
        _searchError = result.error;
      });
    }
  }

  void _playSongs(List<LxSong> songs, int index) {
    if (_entry == null) {
      showAppToast(
        context,
        '还没有添加洛雪音源，先去资源页添加后再点播',
        isError: true,
      );
      return;
    }
    unawaited(_controller.playList(songs, index));
  }

  /// 每日推荐：最近播放（同平台）+ 热门按日轮转拼 30 首。
  List<LxSong> get _dailySongs {
    final recent = MusicLibraryStore.instance.recent
        .where((s) => s.source == _platform)
        .toList();
    final seen = <String>{};
    final merged = <LxSong>[];
    for (final song in [...recent, ..._hotSongs]) {
      final key = MusicLibraryStore.songKey(song);
      if (seen.add(key)) merged.add(song);
    }
    if (merged.isEmpty) return merged;
    final daySeed = DateTime.now().day;
    final rotated = <LxSong>[
      ...merged.skip(daySeed % merged.length),
      ...merged.take(daySeed % merged.length),
    ];
    return rotated.take(30).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: AmbientGlowBackground()),
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(),
                _buildSearchBar(),
                if (_searched || _searching)
                  Expanded(child: _buildSearchResults())
                else ...[
                  _buildTabs(),
                  Expanded(child: _buildTabBody()),
                ],
                _buildMiniBar(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    final connected = _entry != null && _entryError == null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 16, 2),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back, size: 22),
            tooltip: '返回',
            onPressed: () => Navigator.pop(context),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '音乐',
                  style: TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.bold,
                    color: context.text1,
                  ),
                ),
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: connected
                            ? const Color(0xFF2ECC71)
                            : context.text3,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        _entryLoading
                            ? '正在加载音源…'
                            : _entry == null
                                ? '落雪音源 · 未连接，去资源页添加'
                                : _entryError != null
                                    ? '落雪音源 · 加载失败'
                                    : '落雪音源 · 已连接',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 12, color: context.text2),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (_lxEntries.isNotEmpty)
            GestureDetector(
              onTap: () => unawaited(_showEntrySheet()),
              child: GlassSurface(
                borderRadius: BorderRadius.circular(18),
                tintOpacity: context.isDark ? 0.30 : 0.45,
                padding: const EdgeInsets.symmetric(
                    horizontal: 12, vertical: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.album,
                        size: 16, color: AppTheme.pink),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints:
                          const BoxConstraints(maxWidth: 110),
                      child: Text(
                        _entry?.name ?? '选择音源',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: context.text1,
                        ),
                      ),
                    ),
                    Icon(Icons.keyboard_arrow_down,
                        size: 16, color: context.text2),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _showEntrySheet() async {
    final chosen = await showModalBottomSheet<SubscriptionEntry>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => GlassSurface(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(20)),
        tintOpacity: 0.42,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '切换洛雪音源',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: ctx.text1,
                  ),
                ),
                const SizedBox(height: 8),
                for (final entry in _lxEntries)
                  ListTile(
                    dense: true,
                    leading: Icon(
                      Icons.album,
                      color: entry.id == _entry?.id
                          ? AppTheme.pink
                          : ctx.text3,
                    ),
                    title: Text(
                      entry.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: ctx.text1),
                    ),
                    trailing: entry.id == _entry?.id
                        ? const Icon(Icons.check,
                            color: AppTheme.pink)
                        : null,
                    onTap: () => Navigator.pop(ctx, entry),
                  ),
                const SizedBox(height: 4),
                Text(
                  '添加/管理音源在资源页',
                  style:
                      TextStyle(fontSize: 12, color: ctx.text3),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    await _switchEntry(chosen);
  }

  Widget _buildSearchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchController,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => unawaited(_search()),
                  decoration: InputDecoration(
                    hintText: '搜索歌曲、歌手、歌单',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _searched
                        ? IconButton(
                            icon: const Icon(Icons.close, size: 18),
                            tooltip: '清除搜索',
                            onPressed: () => setState(() {
                              _searched = false;
                              _searchController.clear();
                            }),
                          )
                        : null,
                    isDense: true,
                    filled: true,
                    fillColor: context.chip,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(22),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _platformChip('wy', '网易云'),
              const SizedBox(width: 6),
              _platformChip('tx', 'QQ'),
            ],
          ),
          if (_searched || _searching) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                for (var i = 0; i < 3; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  _searchTypeChip(i, const ['歌曲', '歌单', '歌手'][i]),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _platformChip(String key, String label) {
    final selected = _platform == key;
    final declared = _controller.sources;
    final enabled = declared.isEmpty || declared.containsKey(key);
    return GestureDetector(
      onTap: enabled
          ? () => unawaited(_switchPlatform(key))
          : () => showAppToast(
                context,
                '当前音源脚本未声明${key == 'wy' ? '网易云' : 'QQ 音乐'}平台',
                isError: true,
              ),
      child: Opacity(
        opacity: enabled ? 1 : 0.45,
        child: Container(
          padding:
              const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
          decoration: BoxDecoration(
            gradient: selected
                ? const LinearGradient(
                    colors: [AppTheme.pink, AppTheme.orange])
                : null,
            color: selected ? null : context.chip,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight:
                  selected ? FontWeight.bold : FontWeight.normal,
              color: selected ? Colors.white : context.text1,
            ),
          ),
        ),
      ),
    );
  }

  Widget _searchTypeChip(int type, String label) {
    final selected = _searchType == type;
    return GestureDetector(
      onTap: () {
        if (_searchType == type) return;
        setState(() => _searchType = type);
        unawaited(_search());
      },
      child: Container(
        padding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? AppTheme.pink : context.chip,
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
            color: selected ? Colors.white : context.text1,
          ),
        ),
      ),
    );
  }

  Widget _buildTabs() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Row(
        children: [
          for (var i = 0; i < _tabLabels.length; i++) ...[
            if (i > 0) const SizedBox(width: 22),
            GestureDetector(
              onTap: () {
                setState(() => _tab = i);
                unawaited(_loadTabIfNeeded());
              },
              behavior: HitTestBehavior.opaque,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _tabLabels[i],
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: _tab == i
                          ? FontWeight.bold
                          : FontWeight.normal,
                      color:
                          _tab == i ? context.text1 : context.text2,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Container(
                    width: 22,
                    height: 3,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      gradient: _tab == i
                          ? const LinearGradient(colors: [
                              AppTheme.pink,
                              AppTheme.orange
                            ])
                          : null,
                      color: _tab == i ? null : Colors.transparent,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTabBody() {
    switch (_tab) {
      case 1:
        return _buildRankTab();
      case 2:
        return _buildPlaylistTab();
      case 3:
        return _buildArtistTab();
      case 4:
        return _buildMyTab();
      default:
        return _buildRecommendTab();
    }
  }

  // ---------------- 推荐页 ----------------

  Widget _buildRecommendTab() {
    if (_homeLoading && _hotSongs.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: AppTheme.pink),
      );
    }
    final daily = _dailySongs;
    final hotPage = _hotSongs.isEmpty
        ? const <LxSong>[]
        : List<LxSong>.generate(
            5,
            (i) => _hotSongs[(_hotOffset + i) % _hotSongs.length],
          );
    return RefreshIndicator(
      color: AppTheme.pink,
      onRefresh: _loadHome,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        children: [
          if (_homeError != null && _hotSongs.isEmpty)
            _errorCard(_homeError!, () => unawaited(_loadHome())),
          _buildDailyCard(daily),
          const SizedBox(height: 16),
          _buildShortcuts(),
          const SizedBox(height: 18),
          _sectionHeader('推荐歌单', actionLabel: '更多', onAction: () {
            setState(() => _tab = 2);
            unawaited(_loadTabIfNeeded());
          }),
          const SizedBox(height: 10),
          if (_recommendPlaylists.isEmpty)
            _emptyHint('暂无推荐歌单，下拉刷新试试')
          else
            SizedBox(
              height: 168,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _recommendPlaylists.length,
                separatorBuilder: (_, __) =>
                    const SizedBox(width: 12),
                itemBuilder: (context, i) =>
                    _playlistCard(_recommendPlaylists[i]),
              ),
            ),
          const SizedBox(height: 18),
          _sectionHeader('热门歌曲', actionLabel: '换一批',
              onAction: () {
            if (_hotSongs.length <= 5) return;
            setState(() =>
                _hotOffset = (_hotOffset + 5) % _hotSongs.length);
          }),
          const SizedBox(height: 6),
          if (hotPage.isEmpty)
            _emptyHint('暂无热门歌曲，下拉刷新试试')
          else
            for (var i = 0; i < hotPage.length; i++)
              _songRow(
                hotPage[i],
                rank: _hotOffset + i + 1,
                onTap: () => _playSongs(
                  _hotSongs,
                  (_hotOffset + i) % _hotSongs.length,
                ),
              ),
        ],
      ),
    );
  }

  Widget _buildDailyCard(List<LxSong> daily) {
    final now = DateTime.now();
    return GestureDetector(
      onTap: daily.isEmpty ? null : () => _playSongs(daily, 0),
      child: Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          gradient: const LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [Color(0xFFFF2D78), Color(0xFFFF8A3D)],
          ),
          boxShadow: [
            BoxShadow(
              color: AppTheme.pink.withValues(alpha: 0.35),
              blurRadius: 24,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              width: 64,
              height: 72,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.28),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    '${now.day}',
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                      height: 1.1,
                    ),
                  ),
                  Text(
                    '${now.month}月',
                    style: const TextStyle(
                        fontSize: 12, color: Colors.white),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '每日推荐',
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    daily.isEmpty
                        ? '正在为你准备…'
                        : '为你更新 ${daily.length} 首',
                    style: const TextStyle(
                        fontSize: 14, color: Colors.white),
                  ),
                  Text(
                    '根据你的口味 · 每日更新',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.85),
                    ),
                  ),
                ],
              ),
            ),
            Container(
              width: 58,
              height: 58,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.white.withValues(alpha: 0.92),
              ),
              child: const Icon(Icons.play_arrow,
                  color: AppTheme.pink, size: 34),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildShortcuts() {
    final items = <(IconData, String, VoidCallback)>[
      (Icons.emoji_events, '排行榜', () {
        setState(() => _tab = 1);
        unawaited(_loadTabIfNeeded());
      }),
      (Icons.queue_music, '歌单广场', () {
        setState(() => _tab = 2);
        unawaited(_loadTabIfNeeded());
      }),
      (Icons.mic, '歌手', () {
        setState(() => _tab = 3);
        unawaited(_loadTabIfNeeded());
      }),
      (Icons.favorite, '我喜欢', () => setState(() => _tab = 4)),
      (Icons.history, '最近播放', () => setState(() => _tab = 4)),
    ];
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        for (final item in items)
          GestureDetector(
            onTap: item.$3,
            behavior: HitTestBehavior.opaque,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 54,
                  height: 54,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [AppTheme.pink, AppTheme.orange],
                    ),
                    boxShadow: [
                      BoxShadow(
                        color:
                            AppTheme.pink.withValues(alpha: 0.30),
                        blurRadius: 14,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Icon(item.$1,
                      color: Colors.white, size: 25),
                ),
                const SizedBox(height: 6),
                Text(
                  item.$2,
                  style: TextStyle(
                      fontSize: 12, color: context.text1),
                ),
              ],
            ),
          ),
      ],
    );
  }

  // ---------------- 排行/歌单/歌手/我的 ----------------

  Widget _buildRankTab() {
    if (_tabLoading && _ranks == null) return _loading();
    final result = _ranks;
    if (result == null || result.items.isEmpty) {
      return _errorCard(
        result?.error ?? '排行榜加载失败，请稍后重试',
        () {
          _ranks = null;
          unawaited(_loadTabIfNeeded());
        },
        center: true,
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      itemCount: result.items.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (context, i) {
        final chart = result.items[i];
        return GestureDetector(
          onTap: () => unawaited(_openRank(chart)),
          child: GlassCard(
            radius: 16,
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  _cover(chart.coverUrl, 56, radius: 12),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          chart.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: context.text1,
                          ),
                        ),
                        if (chart.playCount != null)
                          Text(
                            '播放 ${_formatCount(chart.playCount!)}',
                            style: TextStyle(
                                fontSize: 12,
                                color: context.text2),
                          ),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right, color: context.text3),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildPlaylistTab() {
    if (_tabLoading && _playlists == null) return _loading();
    final result = _playlists;
    if (result == null || result.items.isEmpty) {
      return _errorCard(
        result?.error ?? '歌单加载失败，请稍后重试',
        () {
          _playlists = null;
          unawaited(_loadTabIfNeeded());
        },
        center: true,
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      gridDelegate:
          const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 14,
        crossAxisSpacing: 12,
        childAspectRatio: 0.72,
      ),
      itemCount: result.items.length,
      itemBuilder: (context, i) =>
          _playlistCard(result.items[i], expand: true),
    );
  }

  Widget _buildArtistTab() {
    if (_tabLoading && _artists == null) return _loading();
    final result = _artists;
    if (result == null || result.items.isEmpty) {
      return _errorCard(
        result?.error ?? '歌手加载失败，请稍后重试',
        () {
          _artists = null;
          unawaited(_loadTabIfNeeded());
        },
        center: true,
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      gridDelegate:
          const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 4,
        mainAxisSpacing: 14,
        crossAxisSpacing: 10,
        childAspectRatio: 0.78,
      ),
      itemCount: result.items.length,
      itemBuilder: (context, i) {
        final artist = result.items[i];
        return GestureDetector(
          onTap: () => unawaited(_openArtist(artist)),
          child: Column(
            children: [
              ClipOval(
                child: SizedBox(
                  width: 64,
                  height: 64,
                  child: artist.picUrl.isEmpty
                      ? const ColoredBox(
                          color: AppTheme.pink,
                          child: Icon(Icons.person,
                              color: Colors.white, size: 30),
                        )
                      : Image.network(
                          artist.picUrl,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) =>
                              const ColoredBox(
                            color: AppTheme.pink,
                            child: Icon(Icons.person,
                                color: Colors.white, size: 30),
                          ),
                        ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                artist.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style:
                    TextStyle(fontSize: 13, color: context.text1),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMyTab() {
    final store = MusicLibraryStore.instance;
    final favorites = store.favorites;
    final recent = store.recent;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        _sectionHeader('我喜欢 · ${favorites.length} 首'),
        const SizedBox(height: 6),
        if (favorites.isEmpty)
          _emptyHint('还没有收藏，播放页点爱心或长按歌曲收藏')
        else
          for (var i = 0; i < favorites.length; i++)
            _songRow(
              favorites[i],
              onTap: () => _playSongs(favorites, i),
            ),
        const SizedBox(height: 18),
        _sectionHeader(
          '最近播放 · ${recent.length} 首',
          actionLabel: recent.isEmpty ? null : '清空',
          onAction: () async {
            await store.clearRecent();
            if (mounted) showAppToast(context, '最近播放已清空');
          },
        ),
        const SizedBox(height: 6),
        if (recent.isEmpty)
          _emptyHint('还没有播放记录，点一首歌试试')
        else
          for (var i = 0; i < recent.length; i++)
            _songRow(
              recent[i],
              onTap: () => _playSongs(recent, i),
            ),
      ],
    );
  }

  // ---------------- 搜索结果 ----------------

  Widget _buildSearchResults() {
    if (_searching) return _loading();
    if (_searchError != null) {
      return _errorCard(
        _searchError!,
        () => unawaited(_search()),
        center: true,
      );
    }
    if (_searchType == 0) {
      if (_searchSongs.isEmpty) {
        return _emptyCenter('没有搜到相关歌曲，换个关键词试试');
      }
      return ListView.builder(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        itemCount: _searchSongs.length,
        itemBuilder: (context, i) => _songRow(
          _searchSongs[i],
          onTap: () => _playSongs(_searchSongs, i),
        ),
      );
    }
    if (_searchType == 1) {
      if (_searchPlaylists.isEmpty) {
        return _emptyCenter('没有搜到相关歌单，换个关键词试试');
      }
      return ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        itemCount: _searchPlaylists.length,
        separatorBuilder: (_, __) => const SizedBox(height: 10),
        itemBuilder: (context, i) =>
            _playlistRow(_searchPlaylists[i]),
      );
    }
    if (_searchArtists.isEmpty) {
      return _emptyCenter('没有搜到相关歌手，换个关键词试试');
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      itemCount: _searchArtists.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (context, i) {
        final artist = _searchArtists[i];
        return GestureDetector(
          onTap: () => unawaited(_openArtist(artist)),
          child: GlassCard(
            radius: 16,
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  ClipOval(
                    child: SizedBox(
                      width: 52,
                      height: 52,
                      child: artist.picUrl.isEmpty
                          ? const ColoredBox(
                              color: AppTheme.pink,
                              child: Icon(Icons.person,
                                  color: Colors.white),
                            )
                          : Image.network(
                              artist.picUrl,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) =>
                                  const ColoredBox(
                                color: AppTheme.pink,
                                child: Icon(Icons.person,
                                    color: Colors.white),
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      artist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: context.text1,
                      ),
                    ),
                  ),
                  Icon(Icons.chevron_right, color: context.text3),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ---------------- 详情页 ----------------

  Future<void> _openPlaylist(MusicPlaylist playlist) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _MusicSongListPage(
          title: playlist.name,
          coverUrl: playlist.coverUrl,
          subtitle: [
            if (playlist.songCount != null)
              '${playlist.songCount} 首',
            if (playlist.playCount != null)
              '播放 ${_formatCount(playlist.playCount!)}',
          ].join(' · '),
          loader: () =>
              MusicCatalogService.playlistSongs(playlist),
          onPlay: _playSongs,
        ),
      ),
    );
  }

  Future<void> _openRank(MusicRankChart chart) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _MusicSongListPage(
          title: chart.name,
          coverUrl: chart.coverUrl,
          subtitle: chart.playCount != null
              ? '播放 ${_formatCount(chart.playCount!)}'
              : '',
          loader: () => MusicCatalogService.rankSongs(chart),
          onPlay: _playSongs,
          showRank: true,
        ),
      ),
    );
  }

  Future<void> _openArtist(MusicArtist artist) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _MusicSongListPage(
          title: artist.name,
          coverUrl: artist.picUrl,
          subtitle: '全部歌曲',
          loader: () => MusicCatalogService.artistSongs(artist),
          onPlay: _playSongs,
          artistHero: true,
        ),
      ),
    );
  }

  // ---------------- 通用件 ----------------

  Widget _sectionHeader(
    String title, {
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Row(
      children: [
        Container(
          width: 4,
          height: 18,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(2),
            gradient: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [AppTheme.pink, AppTheme.orange],
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.bold,
              color: context.text1,
            ),
          ),
        ),
        if (actionLabel != null && onAction != null)
          GestureDetector(
            onTap: onAction,
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                  horizontal: 4, vertical: 4),
              child: Text(
                actionLabel,
                style:
                    TextStyle(fontSize: 13, color: context.text2),
              ),
            ),
          ),
      ],
    );
  }

  Widget _playlistCard(MusicPlaylist playlist,
      {bool expand = false}) {
    final card = GestureDetector(
      onTap: () => unawaited(_openPlaylist(playlist)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: playlist.coverUrl.isEmpty
                        ? const ColoredBox(
                            color: AppTheme.pink,
                            child: Icon(Icons.queue_music,
                                color: Colors.white, size: 36),
                          )
                        : Image.network(
                            playlist.coverUrl,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) =>
                                const ColoredBox(
                              color: AppTheme.pink,
                              child: Icon(Icons.queue_music,
                                  color: Colors.white, size: 36),
                            ),
                          ),
                  ),
                ),
                Positioned(
                  right: 8,
                  bottom: 8,
                  child: Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.black.withValues(alpha: 0.45),
                    ),
                    child: const Icon(Icons.play_arrow,
                        color: Colors.white, size: 19),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 7),
          Text(
            playlist.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: context.text1,
            ),
          ),
          if (playlist.playCount != null)
            Text(
              '▶ ${_formatCount(playlist.playCount!)}',
              style:
                  TextStyle(fontSize: 11.5, color: context.text2),
            ),
        ],
      ),
    );
    if (expand) return card;
    return SizedBox(width: 128, child: card);
  }

  Widget _playlistRow(MusicPlaylist playlist) {
    return GestureDetector(
      onTap: () => unawaited(_openPlaylist(playlist)),
      child: GlassCard(
        radius: 16,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              _cover(playlist.coverUrl, 56, radius: 12),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      playlist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: context.text1,
                      ),
                    ),
                    Text(
                      [
                        if (playlist.songCount != null)
                          '${playlist.songCount} 首',
                        if (playlist.playCount != null)
                          '播放 ${_formatCount(playlist.playCount!)}',
                      ].join(' · '),
                      style: TextStyle(
                          fontSize: 12, color: context.text2),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: context.text3),
            ],
          ),
        ),
      ),
    );
  }

  Widget _songRow(
    LxSong song, {
    required VoidCallback onTap,
    int? rank,
  }) {
    return _MusicSongRow(
      song: song,
      rank: rank,
      onTap: onTap,
    );
  }

  Widget _cover(String url, double size, {double radius = 10}) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox(
        width: size,
        height: size,
        child: url.isEmpty
            ? const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Color(0xFFFFB3CD), Color(0xFFFFC4A3)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                ),
                child: Icon(Icons.music_note,
                    color: Colors.white, size: 22),
              )
            : Image.network(
                url,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Color(0xFFFFB3CD), Color(0xFFFFC4A3)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                  ),
                  child: Icon(Icons.music_note,
                      color: Colors.white, size: 22),
                ),
              ),
      ),
    );
  }

  Widget _loading() => const Center(
        child: CircularProgressIndicator(color: AppTheme.pink),
      );

  Widget _emptyHint(String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Text(
          text,
          style: TextStyle(fontSize: 13.5, color: context.text3),
        ),
      );

  Widget _emptyCenter(String text) => Center(
        child: Text(
          text,
          style: TextStyle(fontSize: 14, color: context.text3),
        ),
      );

  Widget _errorCard(
    String message,
    VoidCallback onRetry, {
    bool center = false,
  }) {
    final card = GlassCard(
      radius: 18,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_outlined,
                size: 36, color: context.text3),
            const SizedBox(height: 10),
            Text(
              message,
              textAlign: TextAlign.center,
              style:
                  TextStyle(fontSize: 14, color: context.text2),
            ),
            const SizedBox(height: 14),
            FilledButton(
              onPressed: onRetry,
              style: FilledButton.styleFrom(
                backgroundColor: AppTheme.pink,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              child: const Text('重试'),
            ),
          ],
        ),
      ),
    );
    if (!center) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: card,
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: card,
      ),
    );
  }

  Widget _buildMiniBar() {
    final keepAlive = MusicKeepAlive.instance;
    final song = _controller.currentSong;
    if (!_controller.isActive || song == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: GestureDetector(
        onTap: () => unawaited(Navigator.of(context).push(
          MaterialPageRoute<void>(
              builder: (_) => const MusicPlayerPage()),
        )),
        child: GlassCard(
          radius: 20,
          // R142：与底部播放条 B 版一致——浅色白毛玻璃+
          // 淡粉描边，深色保持原细亮边。
          borderColor: context.isDark
              ? null
              : AppTheme.pink.withValues(alpha: 0.35),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
            child: Row(
              children: [
                _cover(song.imgUrl, 46, radius: 23),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        song.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.bold,
                          color: context.text1,
                        ),
                      ),
                      Text(
                        _controller.resolving
                            ? '取流中…'
                            : song.singer,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 12, color: context.text2),
                      ),
                    ],
                  ),
                ),
                // R142：中间音波，播放跳动暂停静止。
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: MusicWaveform(
                    playing: keepAlive.isPlaying,
                    color: context.isDark
                        ? AppTheme.pink
                        : const Color(0xFFFF7BAC),
                    barCount: 9,
                    height: 20,
                    barWidth: 2.6,
                    gap: 2.4,
                  ),
                ),
                // R143：暂停键去大粉圆，改白圆黑图标（浅色反色）。
                GestureDetector(
                  onTap: keepAlive.togglePlay,
                  child: Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: context.isDark
                          ? Colors.white
                          : Colors.black,
                    ),
                    child: Icon(
                      keepAlive.isPlaying
                          ? Icons.pause
                          : Icons.play_arrow,
                      size: 24,
                      color: context.isDark
                          ? Colors.black
                          : Colors.white,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.skip_next, size: 28),
                  tooltip: '下一首',
                  visualDensity: VisualDensity.compact,
                  onPressed: () =>
                      unawaited(_controller.playNext()),
                ),
                IconButton(
                  icon: const Icon(Icons.queue_music, size: 24),
                  tooltip: '播放页',
                  visualDensity: VisualDensity.compact,
                  onPressed: () =>
                      unawaited(Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        builder: (_) => const MusicPlayerPage()),
                  )),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _formatCount(int count) {
    if (count >= 100000000) {
      return '${(count / 100000000).toStringAsFixed(1)}亿';
    }
    if (count >= 10000) {
      return '${(count / 10000).toStringAsFixed(1)}万';
    }
    return '$count';
  }
}

/// 歌曲行（推荐/搜索/我的/详情共用）：点播、长按收藏。
class _MusicSongRow extends StatelessWidget {
  const _MusicSongRow({
    required this.song,
    required this.onTap,
    this.rank,
  });

  final LxSong song;
  final VoidCallback onTap;
  final int? rank;

  @override
  Widget build(BuildContext context) {
    final controller = LxPlaybackController.instance;
    final isCurrent = controller.isCurrentSong(song);
    final isFav = MusicLibraryStore.instance.isFavorite(song);
    return InkWell(
      onTap: onTap,
      onLongPress: () async {
        await MusicLibraryStore.instance.toggleFavorite(song);
        if (!context.mounted) return;
        showAppToast(
          context,
          MusicLibraryStore.instance.isFavorite(song)
              ? '已加入我喜欢'
              : '已取消收藏',
        );
      },
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          children: [
            // R143 2A：排行号在行首（01/02…），封面放大。
            if (rank != null)
              SizedBox(
                width: 34,
                child: Text(
                  rank!.toString().padLeft(2, '0'),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: context.text3,
                  ),
                ),
              ),
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: 52,
                height: 52,
                child: song.imgUrl.isEmpty
                    ? const ColoredBox(
                        color: Color(0xFF2A2D3A),
                        child: Icon(Icons.music_note,
                            color: Colors.white, size: 21),
                      )
                    : Image.network(
                        song.imgUrl,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) =>
                            const ColoredBox(
                          color: Color(0xFF2A2D3A),
                          child: Icon(Icons.music_note,
                              color: Colors.white, size: 21),
                        ),
                      ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    song.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color:
                          isCurrent ? AppTheme.pink : context.text1,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      if (song.singer.isNotEmpty) song.singer,
                      if (song.albumName.isNotEmpty)
                        song.albumName,
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontSize: 12, color: context.text2),
                  ),
                ],
              ),
            ),
            if (isFav)
              const Padding(
                padding: EdgeInsets.only(right: 6),
                child: Icon(Icons.favorite,
                    size: 16, color: AppTheme.pink),
              ),
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: context.text1.withValues(alpha: 0.22),
                ),
              ),
              child: Icon(
                isCurrent &&
                        MusicKeepAlive.instance.isPlaying
                    ? Icons.graphic_eq
                    : Icons.play_arrow,
                size: 19,
                color: isCurrent ? AppTheme.pink : context.text1,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 歌单/排行/歌手详情：歌曲列表页，播放全部 + 点播，
/// 底部迷你条与音乐区一致。
class _MusicSongListPage extends StatefulWidget {
  const _MusicSongListPage({
    required this.title,
    required this.coverUrl,
    required this.subtitle,
    required this.loader,
    required this.onPlay,
    this.showRank = false,
    this.artistHero = false,
  });

  final String title;
  final String coverUrl;
  final String subtitle;
  final Future<CatalogResult<LxSong>> Function() loader;
  final void Function(List<LxSong> songs, int index) onPlay;
  final bool showRank;

  /// R143 2A：歌手详情大头图排行版式（歌单/排行不用）。
  final bool artistHero;

  @override
  State<_MusicSongListPage> createState() =>
      _MusicSongListPageState();
}

class _MusicSongListPageState extends State<_MusicSongListPage> {
  bool _loading = true;
  String? _error;
  List<LxSong> _songs = const <LxSong>[];

  @override
  void initState() {
    super.initState();
    LxPlaybackController.instance.addListener(_onChanged);
    MusicKeepAlive.instance.addListener(_onChanged);
    MusicLibraryStore.instance.addListener(_onChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    LxPlaybackController.instance.removeListener(_onChanged);
    MusicKeepAlive.instance.removeListener(_onChanged);
    MusicLibraryStore.instance.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final result = await widget.loader();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _songs = result.items;
      _error = result.error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = LxPlaybackController.instance;
    final keepAlive = MusicKeepAlive.instance;
    final current = controller.currentSong;
    if (widget.artistHero) {
      return _buildArtistPage(controller, keepAlive, current);
    }
    return Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: AmbientGlowBackground()),
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 6, 16, 2),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back, size: 22),
                        tooltip: '返回',
                        onPressed: () => Navigator.pop(context),
                      ),
                      Expanded(
                        child: Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.bold,
                            color: context.text1,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding:
                      const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: SizedBox(
                          width: 84,
                          height: 84,
                          child: widget.coverUrl.isEmpty
                              ? const ColoredBox(
                                  color: AppTheme.pink,
                                  child: Icon(Icons.queue_music,
                                      color: Colors.white,
                                      size: 36),
                                )
                              : Image.network(
                                  widget.coverUrl,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) =>
                                      const ColoredBox(
                                    color: AppTheme.pink,
                                    child: Icon(Icons.queue_music,
                                        color: Colors.white,
                                        size: 36),
                                  ),
                                ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment:
                              CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                                color: context.text1,
                              ),
                            ),
                            if (widget.subtitle.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                widget.subtitle,
                                style: TextStyle(
                                    fontSize: 12.5,
                                    color: context.text2),
                              ),
                            ],
                            const SizedBox(height: 10),
                            FilledButton.icon(
                              onPressed: _songs.isEmpty
                                  ? null
                                  : () =>
                                      widget.onPlay(_songs, 0),
                              style: FilledButton.styleFrom(
                                backgroundColor: AppTheme.pink,
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(
                                  borderRadius:
                                      BorderRadius.circular(18),
                                ),
                              ),
                              icon: const Icon(Icons.play_arrow,
                                  size: 19),
                              label: const Text('播放全部'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(child: _buildBody()),
                if (controller.isActive && current != null)
                  _buildMiniBar(controller, keepAlive, current),
              ],
            ),
          ),
        ],
      ),
    );
  }


  /// R143 2A 大头图排行（dong 定版）：歌手大图铺满顶部
  /// 渐隐进页面，左下大字歌名 + 热门歌曲·N首 + 白色
  /// 「播放全部」胶囊 + 随机播放圆钮；下方排行列表
  /// （行首序号 + 每首独立封面，见 _MusicSongRow）。
  Widget _buildArtistPage(
    LxPlaybackController controller,
    MusicKeepAlive keepAlive,
    LxSong? current,
  ) {
    final topPad = MediaQuery.of(context).padding.top;
    final cover = widget.coverUrl.isNotEmpty
        ? widget.coverUrl
        : (_songs.isNotEmpty ? _songs.first.imgUrl : '');
    final dark = context.isDark;
    return Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: AmbientGlowBackground()),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 318 + topPad,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (cover.isEmpty)
                      const ColoredBox(color: Color(0xFF23242E))
                    else
                      Image.network(
                        cover,
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                        errorBuilder: (_, __, ___) =>
                            const ColoredBox(
                                color: Color(0xFF23242E)),
                      ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0.0, 0.45, 0.78, 1.0],
                          colors: [
                            Colors.black.withValues(alpha: 0.28),
                            Colors.transparent,
                            Colors.black.withValues(alpha: 0.45),
                            context.pageBg,
                          ],
                        ),
                      ),
                    ),
                    Positioned(
                      top: topPad + 4,
                      left: 4,
                      right: 16,
                      child: Row(
                        children: [
                          IconButton(
                            icon: const Icon(Icons.arrow_back,
                                size: 24, color: Colors.white),
                            tooltip: '返回',
                            onPressed: () =>
                                Navigator.pop(context),
                          ),
                          Expanded(
                            child: Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                                shadows: [
                                  Shadow(
                                      color: Colors.black54,
                                      blurRadius: 8),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Positioned(
                      left: 20,
                      right: 20,
                      bottom: 14,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 36,
                              fontWeight: FontWeight.bold,
                              color: dark
                                  ? Colors.white
                                  : context.text1,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            _songs.isEmpty
                                ? '热门歌曲'
                                : '热门歌曲 · ${_songs.length} 首',
                            style: TextStyle(
                              fontSize: 13.5,
                              color: dark
                                  ? Colors.white70
                                  : context.text2,
                            ),
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              GestureDetector(
                                onTap: _songs.isEmpty
                                    ? null
                                    : () =>
                                        widget.onPlay(_songs, 0),
                                child: Container(
                                  padding:
                                      const EdgeInsets.symmetric(
                                          horizontal: 20,
                                          vertical: 11),
                                  decoration: BoxDecoration(
                                    color: dark
                                        ? Colors.white
                                        : Colors.black,
                                    borderRadius:
                                        BorderRadius.circular(24),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.play_arrow,
                                          size: 19,
                                          color: dark
                                              ? Colors.black
                                              : Colors.white),
                                      const SizedBox(width: 5),
                                      Text(
                                        '播放全部',
                                        style: TextStyle(
                                          fontSize: 15,
                                          fontWeight:
                                              FontWeight.bold,
                                          color: dark
                                              ? Colors.black
                                              : Colors.white,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              GestureDetector(
                                onTap: _songs.isEmpty
                                    ? null
                                    : () {
                                        final shuffled =
                                            List<LxSong>.of(_songs)
                                              ..shuffle(
                                                  math.Random());
                                        widget.onPlay(shuffled, 0);
                                      },
                                child: Container(
                                  width: 44,
                                  height: 44,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: Colors.black
                                        .withValues(alpha: 0.35),
                                    border: Border.all(
                                      color: Colors.white
                                          .withValues(alpha: 0.55),
                                    ),
                                  ),
                                  child: const Icon(Icons.shuffle,
                                      size: 20,
                                      color: Colors.white),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(child: _buildBody()),
              if (controller.isActive && current != null)
                _buildMiniBar(controller, keepAlive, current),
            ],
          ),
        ],
      ),
    );
  }

  /// 列表页底部迷你条（R143：暂停键改白圆黑图标，
  /// 去掉大粉圆，与 2A 设计图一致；浅色反色）。
  Widget _buildMiniBar(
    LxPlaybackController controller,
    MusicKeepAlive keepAlive,
    LxSong current,
  ) {
    final dark = context.isDark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: GestureDetector(
        onTap: () => unawaited(Navigator.of(context).push(
          MaterialPageRoute<void>(
              builder: (_) => const MusicPlayerPage()),
        )),
        child: GlassCard(
          radius: 20,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox(
                    width: 46,
                    height: 46,
                    child: current.imgUrl.isEmpty
                        ? const ColoredBox(
                            color: Color(0xFF2A2D3A),
                            child: Icon(Icons.music_note,
                                color: Colors.white),
                          )
                        : Image.network(
                            current.imgUrl,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) =>
                                const ColoredBox(
                              color: Color(0xFF2A2D3A),
                              child: Icon(Icons.music_note,
                                  color: Colors.white),
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        current.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.bold,
                          color: context.text1,
                        ),
                      ),
                      Text(
                        controller.resolving
                            ? '取流中…'
                            : current.singer,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 12, color: context.text2),
                      ),
                    ],
                  ),
                ),
                GestureDetector(
                  onTap: keepAlive.togglePlay,
                  child: Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: dark ? Colors.white : Colors.black,
                    ),
                    child: Icon(
                      keepAlive.isPlaying
                          ? Icons.pause
                          : Icons.play_arrow,
                      size: 24,
                      color: dark ? Colors.black : Colors.white,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.skip_next, size: 28),
                  tooltip: '下一首',
                  visualDensity: VisualDensity.compact,
                  onPressed: () =>
                      unawaited(controller.playNext()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(color: AppTheme.pink),
      );
    }
    if (_error != null && _songs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: GlassCard(
            radius: 18,
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.cloud_off_outlined,
                      size: 36, color: context.text3),
                  const SizedBox(height: 10),
                  Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 14, color: context.text2),
                  ),
                  const SizedBox(height: 14),
                  FilledButton(
                    onPressed: () => unawaited(_load()),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.pink,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    if (_songs.isEmpty) {
      return Center(
        child: Text(
          '暂无歌曲',
          style: TextStyle(fontSize: 14, color: context.text3),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      itemCount: _songs.length,
      itemBuilder: (context, i) => _MusicSongRow(
        song: _songs[i],
        rank: (widget.showRank || widget.artistHero) ? i + 1 : null,
        onTap: () => widget.onPlay(_songs, i),
      ),
    );
  }
}
