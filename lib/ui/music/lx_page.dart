import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../data/subscription_manager.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import 'lx_runtime.dart';
import 'lx_search_service.dart';
import 'music_keepalive.dart';

/// R135：洛雪 LX 音源页（第一期 MVP）。搜索网易云/QQ
/// 音乐、选音质、点歌经 LX 脚本取直链后原生播放；队列 =
/// 当前结果列表，播完自动下一首，锁屏/迷你条上下首经
/// MusicKeepAlive 外部曲目回调回到本页队列。退出本页
/// 播放不断（迷你条接管呈现，队列回调仍在本页状态里）。
class LxPage extends StatefulWidget {
  const LxPage({super.key, required this.entry});

  final SubscriptionEntry entry;

  @override
  State<LxPage> createState() => _LxPageState();
}

class _LxPageState extends State<LxPage> {
  final TextEditingController _searchController = TextEditingController();

  bool _initLoading = true;
  String? _initError;
  Map<String, LxSourceInfo> _sources = const <String, LxSourceInfo>{};

  /// 当前搜索平台：'wy' 网易云 / 'tx' QQ 音乐（第一期
  /// 只做这两个平台的搜索，脚本声明的其它平台明示不支持）。
  String _platform = 'wy';

  bool _searching = false;
  bool _searched = false;
  String? _searchError;
  List<LxSong> _songs = const <LxSong>[];

  /// 播放队列 = 点歌时的结果列表快照；搜索新结果不打断
  /// 正在播的队列。
  List<LxSong> _queue = const <LxSong>[];
  int _currentIndex = -1;
  String _currentQuality = '';
  String _qualityPref = '320k';
  int _resolvingIndex = -1;
  int _consecutiveFailures = 0;
  double? _seekDragValue;

  MusicKeepAlive get _keepAlive => MusicKeepAlive.instance;

  bool get _isCurrentEntryPlaying =>
      _keepAlive.externalActive &&
      _keepAlive.externalEntryId == widget.entry.id;

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    setState(() {
      _initLoading = true;
      _initError = null;
    });
    final result = await LxRuntime.instance.ensureInit(widget.entry);
    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _initLoading = false;
        _initError = result.error;
      });
      return;
    }
    final supported = result.sources.keys
        .where((k) => k == 'wy' || k == 'tx')
        .toList();
    if (supported.isEmpty) {
      setState(() {
        _initLoading = false;
        _sources = result.sources;
        _initError = '该脚本未声明网易云/QQ 平台'
            '（声明了：${result.sources.keys.join('、')}），'
            '第一期暂不支持这些平台的搜索';
      });
      return;
    }
    setState(() {
      _initLoading = false;
      _sources = result.sources;
      _platform = supported.contains('wy') ? 'wy' : 'tx';
    });
  }

  Future<void> _search() async {
    final keyword = _searchController.text.trim();
    if (keyword.isEmpty) {
      showAppToast(context, '请输入歌名或歌手', isError: true);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _searching = true;
      _searchError = null;
    });
    final result = await LxSearchService.search(_platform, keyword);
    if (!mounted) return;
    setState(() {
      _searching = false;
      _searched = true;
      _searchError = result.error;
      _songs = result.songs;
    });
  }

  /// 该歌可选取链音质 = 脚本声明 ∩ 歌曲支持，按档位
  /// 由高到低排（降档重试顺序）。
  List<String> _availableQualities(LxSong song) {
    final declared = _sources[song.source]?.qualitys ?? const <String>[];
    final both = declared.where(song.types.contains).toList();
    both.sort((a, b) => LxSearchService.qualityOrder
        .indexOf(a)
        .compareTo(LxSearchService.qualityOrder.indexOf(b)));
    return both;
  }

  /// 默认档：偏好 320k 在交集里就用它；不在则取不高于
  /// 偏好的最高档，全都更高时取最低档。
  String _defaultQuality(List<String> available) {
    if (available.contains(_qualityPref)) return _qualityPref;
    final prefRank = LxSearchService.qualityOrder.indexOf(_qualityPref);
    for (final q in available) {
      if (LxSearchService.qualityOrder.indexOf(q) > prefRank) return q;
    }
    return available.last;
  }

  Future<void> _playAt(int index,
      {String? quality, bool auto = false}) async {
    if (index < 0 || index >= _queue.length) return;
    final song = _queue[index];
    final available = _availableQualities(song);
    if (available.isEmpty) {
      if (mounted) {
        showAppToast(
          context,
          '脚本未声明${song.source == 'wy' ? '网易云' : 'QQ 音乐'}可用音质，无法取链',
          isError: true,
        );
      }
      return;
    }
    final startQuality = quality ?? _defaultQuality(available);
    // 降档链：起始档及其以下逐档重试（如 flac 失败
    // 自动降 320k、128k）。
    final startRank = available.indexOf(startQuality);
    final chain = available.sublist(startRank < 0 ? 0 : startRank);
    if (mounted) {
      setState(() {
        _resolvingIndex = index;
        _currentIndex = index;
      });
    } else {
      _resolvingIndex = index;
      _currentIndex = index;
    }
    String? lastError;
    for (final q in chain) {
      final resolved = await LxRuntime.instance.resolve(
        widget.entry,
        source: song.source,
        quality: q,
        musicInfo: song.musicInfo,
      );
      if (!resolved.ok) {
        lastError = resolved.error;
        continue;
      }
      _currentQuality = q;
      _qualityPref = q;
      // 原生受理前到达的 failed（含受理拒绝的同步回调）
      // 只记标记、由本循环降档处理，不走 _onPlayFailed
      // 自动下一首，避免双重计数/并发切歌。
      var accepted = false;
      var failedBeforeAccept = false;
      final started = await _keepAlive.playExternalTrack(
        url: resolved.url!,
        title: song.name,
        artist: song.singer,
        artworkUrl: song.imgUrl,
        entryId: widget.entry.id,
        sourceLabel: widget.entry.name,
        onEnded: _onTrackEnded,
        onNext: () => unawaited(_playNext()),
        onPrev: () => unawaited(_playPrev()),
        onFailed: (reason) {
          if (!accepted) {
            failedBeforeAccept = true;
            return;
          }
          _onPlayFailed(reason);
        },
      );
      accepted = started;
      if (mounted) setState(() => _resolvingIndex = -1);
      if (started && !failedBeforeAccept) {
        _consecutiveFailures = 0;
        if (q != startQuality && mounted) {
          showAppToast(
            context,
            '${LxSearchService.qualityLabel(startQuality)}取链失败，'
            '已降到${LxSearchService.qualityLabel(q)}播放',
          );
        }
        return;
      }
      // 原生受理失败（直链格式/网络）：按取链失败继续降档。
      lastError = '播放地址无法播放';
    }
    if (mounted) setState(() => _resolvingIndex = -1);
    _consecutiveFailures++;
    if (mounted) {
      showAppToast(
        context,
        '取链失败：${lastError ?? '未知错误'}',
        isError: true,
      );
    }
    // 自动连播场景下单首失败不卡死队列；连续失败 3 首停。
    // 手动点歌失败只提示，不擅自跳到下一首。
    if (auto &&
        _consecutiveFailures < 3 &&
        index + 1 < _queue.length) {
      await _playAt(index + 1, auto: true);
    }
  }

  void _onTrackEnded() {
    unawaited(_playNext(fromEnded: true));
  }

  Future<void> _playNext({bool fromEnded = false}) async {
    if (_currentIndex + 1 < _queue.length) {
      await _playAt(_currentIndex + 1, auto: true);
    } else if (fromEnded && mounted) {
      showAppToast(context, '队列已播完');
    }
  }

  Future<void> _playPrev() async {
    if (_currentIndex > 0) {
      await _playAt(_currentIndex - 1, auto: true);
    } else if (_currentIndex == 0) {
      await _playAt(0, auto: true);
    }
  }

  void _onPlayFailed(String reason) {
    _consecutiveFailures++;
    if (mounted) {
      showAppToast(context, '播放失败，正在尝试下一首', isError: true);
    }
    if (_consecutiveFailures < 3) {
      unawaited(_playNext());
    } else if (mounted) {
      showAppToast(context, '连续播放失败，已停止自动下一首', isError: true);
    }
  }

  void _onTapSong(int index) {
    _queue = List<LxSong>.of(_songs);
    _consecutiveFailures = 0;
    unawaited(_playAt(index));
  }

  /// 长按选音质：只列脚本声明 ∩ 该歌支持的档。
  Future<void> _showQualitySheet(int index) async {
    final song = _songs[index];
    final available = _availableQualities(song);
    if (available.isEmpty) {
      showAppToast(context, '该歌没有脚本支持的音质档', isError: true);
      return;
    }
    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => GlassSurface(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(20)),
        tintOpacity: 0.42,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '选择音质 · ${song.name}',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: ctx.text1,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final q in available.reversed)
                      _qualityChip(
                        ctx,
                        q,
                        selected: q == _defaultQuality(available),
                        onTap: () => Navigator.pop(ctx, q),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    _queue = List<LxSong>.of(_songs);
    _consecutiveFailures = 0;
    await _playAt(index, quality: chosen);
  }

  Widget _qualityChip(
    BuildContext context,
    String quality, {
    required bool selected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? AppTheme.pink : context.chip,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(
          LxSearchService.qualityLabel(quality),
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
            color: selected ? Colors.white : context.text1,
          ),
        ),
      ),
    );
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
                if (_initLoading)
                  const Expanded(
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(color: AppTheme.pink),
                          SizedBox(height: 14),
                          Text('正在加载音源脚本…'),
                        ],
                      ),
                    ),
                  )
                else if (_initError != null)
                  Expanded(child: _buildInitError())
                else ...[
                  _buildSearchBar(),
                  Expanded(child: _buildBody()),
                ],
                AnimatedBuilder(
                  animation: _keepAlive,
                  builder: (context, _) {
                    if (!_isCurrentEntryPlaying) {
                      return const SizedBox.shrink();
                    }
                    return _buildNowPlayingBar();
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader() {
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
                  widget.entry.name,
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.bold),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  '洛雪音源 · 点歌播放，长按选音质',
                  style: TextStyle(fontSize: 12, color: context.text2),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInitError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 40, color: context.text3),
            const SizedBox(height: 12),
            Text(
              _initError!,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: context.text2),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => unawaited(_init()),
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
  }

  Widget _buildSearchBar() {
    final hasWy = _sources.containsKey('wy');
    final hasTx = _sources.containsKey('tx');
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _platformChip('wy', '网易云', enabled: hasWy),
              const SizedBox(width: 8),
              _platformChip('tx', 'QQ 音乐', enabled: hasTx),
              if (!hasWy || !hasTx) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '该脚本只声明了${hasWy ? '网易云' : 'QQ 音乐'}',
                    style: TextStyle(fontSize: 12, color: context.text3),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchController,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => unawaited(_search()),
                  decoration: InputDecoration(
                    hintText: '搜索歌名 / 歌手',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    isDense: true,
                    filled: true,
                    fillColor: context.chip,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(20),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _searching ? null : () => unawaited(_search()),
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.pink,
                  foregroundColor: Colors.white,
                  minimumSize: const Size(64, 42),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                ),
                child: _searching
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('搜索'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _platformChip(String key, String label, {required bool enabled}) {
    final selected = _platform == key;
    return GestureDetector(
      onTap: enabled && !selected
          ? () => setState(() => _platform = key)
          : null,
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: selected ? AppTheme.pink : context.chip,
            borderRadius: BorderRadius.circular(16),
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
      ),
    );
  }

  Widget _buildBody() {
    if (_searching) {
      return const Center(
        child: CircularProgressIndicator(color: AppTheme.pink),
      );
    }
    if (_searchError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_outlined,
                  size: 40, color: context.text3),
              const SizedBox(height: 12),
              Text(
                _searchError!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: context.text2),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => unawaited(_search()),
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.pink,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: const Text('重试搜索'),
              ),
            ],
          ),
        ),
      );
    }
    if (!_searched) {
      return Center(
        child: Text(
          '搜索歌曲后点按播放',
          style: TextStyle(fontSize: 14, color: context.text3),
        ),
      );
    }
    if (_songs.isEmpty) {
      return Center(
        child: Text(
          '没有搜到相关歌曲，换个关键词试试',
          style: TextStyle(fontSize: 14, color: context.text3),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      itemCount: _songs.length,
      separatorBuilder: (_, __) => Divider(
        height: 1,
        thickness: 0.5,
        color: context.text1.withValues(alpha: 0.06),
        indent: 56,
      ),
      itemBuilder: (context, i) => _buildSongRow(i),
    );
  }

  Widget _buildSongRow(int index) {
    final song = _songs[index];
    final isCurrent = _isCurrentEntryPlaying &&
        _currentIndex >= 0 &&
        _currentIndex < _queue.length &&
        _queue[_currentIndex].songmid == song.songmid &&
        _queue[_currentIndex].source == song.source;
    final resolving = _resolvingIndex == index;
    final available = _availableQualities(song);
    return InkWell(
      onTap: () => _onTapSong(index),
      onLongPress: () => unawaited(_showQualitySheet(index)),
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                width: 44,
                height: 44,
                child: song.imgUrl.isEmpty
                    ? const ColoredBox(
                        color: AppTheme.pink,
                        child: Icon(Icons.music_note,
                            color: Colors.white, size: 20),
                      )
                    : Image.network(
                        song.imgUrl,
                        fit: BoxFit.cover,
                        errorBuilder: (context, error, stackTrace) =>
                            const ColoredBox(
                          color: AppTheme.pink,
                          child: Icon(Icons.music_note,
                              color: Colors.white, size: 20),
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
                      color: isCurrent ? AppTheme.pink : context.text1,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      if (song.singer.isNotEmpty) song.singer,
                      if (song.albumName.isNotEmpty) song.albumName,
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: context.text2),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (resolving)
              const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: AppTheme.pink),
              )
            else if (isCurrent)
              Icon(
                _keepAlive.isPlaying
                    ? Icons.graphic_eq
                    : Icons.pause_circle_outline,
                color: AppTheme.pink,
                size: 22,
              )
            else
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    _formatDuration(song.durationSec),
                    style: TextStyle(fontSize: 12, color: context.text3),
                  ),
                  if (available.isNotEmpty)
                    Text(
                      LxSearchService.qualityLabel(available.first),
                      style:
                          TextStyle(fontSize: 11, color: context.text3),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildNowPlayingBar() {
    final keepAlive = _keepAlive;
    final dur = keepAlive.durationSeconds;
    final pos = keepAlive.positionSeconds;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: GlassCard(
        radius: 18,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SizedBox(
                      width: 42,
                      height: 42,
                      child: keepAlive.artworkUrl.isEmpty
                          ? const ColoredBox(
                              color: AppTheme.pink,
                              child: Icon(Icons.music_note,
                                  color: Colors.white, size: 20),
                            )
                          : Image.network(
                              keepAlive.artworkUrl,
                              fit: BoxFit.cover,
                              errorBuilder: (context, error, stackTrace) =>
                                  const ColoredBox(
                                color: AppTheme.pink,
                                child: Icon(Icons.music_note,
                                    color: Colors.white, size: 20),
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          keepAlive.trackTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                            color: context.text1,
                          ),
                        ),
                        Text(
                          [
                            if (keepAlive.trackArtist.isNotEmpty)
                              keepAlive.trackArtist,
                            if (_currentQuality.isNotEmpty)
                              LxSearchService.qualityLabel(_currentQuality),
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              TextStyle(fontSize: 12, color: context.text2),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.skip_previous, size: 26),
                    tooltip: '上一首',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => unawaited(_playPrev()),
                  ),
                  IconButton(
                    icon: Icon(
                      keepAlive.isPlaying
                          ? Icons.pause_circle_filled
                          : Icons.play_circle_filled,
                      size: 38,
                      color: AppTheme.pink,
                    ),
                    tooltip: keepAlive.isPlaying ? '暂停' : '播放',
                    visualDensity: VisualDensity.compact,
                    onPressed: keepAlive.togglePlay,
                  ),
                  IconButton(
                    icon: const Icon(Icons.skip_next, size: 26),
                    tooltip: '下一首',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => unawaited(_playNext()),
                  ),
                ],
              ),
              if (dur > 0)
                Row(
                  children: [
                    Text(
                      _formatDuration(
                          (_seekDragValue ?? pos).round()),
                      style: TextStyle(fontSize: 11, color: context.text3),
                    ),
                    Expanded(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          activeTrackColor: AppTheme.pink,
                          inactiveTrackColor: context.chip,
                          thumbColor: AppTheme.pink,
                          overlayColor:
                              AppTheme.pink.withValues(alpha: 0.16),
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 7),
                          overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 14),
                        ),
                        child: Slider(
                          value: (_seekDragValue ?? pos).clamp(0.0, dur),
                          min: 0,
                          max: dur,
                          onChanged: (v) =>
                              setState(() => _seekDragValue = v),
                          onChangeEnd: (v) {
                            setState(() => _seekDragValue = null);
                            keepAlive.seekTo(v);
                          },
                        ),
                      ),
                    ),
                    Text(
                      _formatDuration(dur.round()),
                      style: TextStyle(fontSize: 11, color: context.text3),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  static String _formatDuration(int seconds) {
    if (seconds <= 0) return '--:--';
    final m = seconds ~/ 60;
    final sec = seconds % 60;
    return '$m:${sec.toString().padLeft(2, '0')}';
  }
}
