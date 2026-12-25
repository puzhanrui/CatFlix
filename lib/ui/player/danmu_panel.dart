import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/logging/app_logger.dart';
import '../../danmu/danmu_client.dart';
import '../../danmu/danmu_settings.dart';
import '../../danmu/danmu_store.dart';

/// R74：视频页弹幕设置面板（对标 biecuile 横屏播放页底部
/// 「弹幕」按钮点开的居中圆角深色面板，截图 IMG_3837/3838
/// + 视频 danmu-settings.mp4）。条目顺序与形态照截图：
/// 显示弹幕 / 选择弹幕（灰色卡片行）/ 自动匹配弹幕 /
/// 优先用视频自带的弹幕 / 覆盖整个屏幕（含黑边）/ 炫彩弹幕 /
/// 不透明度 / 字号 / 粗细 / 描边 / 显示区域 / 滚动时长 /
/// 屏蔽顶部弹幕 / 屏蔽底部弹幕。竖屏同样可开（宽度适配
/// 414pt，内容滚动）。
///
/// 每一项都真接渲染/匹配逻辑（见 danmu_settings.dart 与
/// danmu_overlay.dart），唯一例外「优先用视频自带的弹幕」：
/// CatFlix 没有源自带弹幕通道（审计：/config 的
/// danmuSearchUrl 未被保留，Site/PlayResult/detail 均无
/// 弹幕字段），该行做不可用态（灰置 + 副文案说明），
/// 不画假开关。设置改动即时生效（滑杆拖动时弹幕实时变）
/// 并持久化；「显示弹幕」写回设置页「默认显示弹幕」。
///
/// stage 日志：danmu-panel（打开）、danmu-setting（项名+值，
/// 滑杆只在松手时记）、手动选择搜索/选中在 danmu_client
/// 记 host + 条数。绝不记源地址全文/token。

const Color _kPink = Color(0xFFFF3B5C);
const Color _kPanelBg = Color(0xE61E1E20);
const Color _kCardBg = Color(0xFF2E2E30);

/// 打开弹幕面板。[show] 为当前显示状态（初始取默认显示
/// 设置），[onShowChanged] 由播放页落状态 + 写回默认；
/// [matchedLabel] 为当前已匹配弹幕名（null = 未匹配，
/// 副文案照截图）；[title]/[episode] 供手动选择预填与
/// 当前集标记；[onManualPick] 在手动选中后替换当前弹幕；
/// [onAutoMatchTurnedOn] 在自动匹配由关转开时补一次匹配。
Future<void> showDanmuPanel(
  BuildContext context, {
  required bool show,
  required ValueChanged<bool> onShowChanged,
  required String? matchedLabel,
  required String title,
  required int episode,
  required ValueChanged<DanmuFetchResult> onManualPick,
  required VoidCallback onAutoMatchTurnedOn,
}) {
  AppLogger.instance.info(
    '[danmu-panel] open show=$show matched=${matchedLabel != null} '
    'autoMatch=${DanmuSettings.instance.autoMatch}',
    screen: '播放',
    operation: 'danmu-panel',
  );
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black38,
    builder: (_) => _DanmuPanel(
      show: show,
      onShowChanged: onShowChanged,
      matchedLabel: matchedLabel,
      title: title,
      episode: episode,
      onManualPick: onManualPick,
      onAutoMatchTurnedOn: onAutoMatchTurnedOn,
    ),
  );
}

void _logSetting(String name, Object value) {
  AppLogger.instance.info(
    '[danmu-setting] $name=$value',
    screen: '播放',
    operation: 'danmu-setting',
  );
}

/// 粉色开关（与设置页 settingsSwitch 同形态：开 = 粉红轨道
/// 白钮，关 = 深灰轨道白钮，灰置时钮变灰）。
Widget _panelSwitch({
  required bool value,
  required ValueChanged<bool>? onChanged,
}) {
  return Switch(
    value: value,
    onChanged: onChanged,
    activeThumbColor: Colors.white,
    activeTrackColor: _kPink,
    inactiveThumbColor: onChanged == null ? Colors.grey : Colors.white,
    inactiveTrackColor: Colors.white.withValues(alpha: 0.18), // R138 半透明防显灰
    trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
  );
}

class _DanmuPanel extends StatefulWidget {
  const _DanmuPanel({
    super.key,
    required this.show,
    required this.onShowChanged,
    required this.matchedLabel,
    required this.title,
    required this.episode,
    required this.onManualPick,
    required this.onAutoMatchTurnedOn,
  });

  final bool show;
  final ValueChanged<bool> onShowChanged;
  final String? matchedLabel;
  final String title;
  final int episode;
  final ValueChanged<DanmuFetchResult> onManualPick;
  final VoidCallback onAutoMatchTurnedOn;

  @override
  State<_DanmuPanel> createState() => _DanmuPanelState();
}

class _DanmuPanelState extends State<_DanmuPanel> {
  late bool _show = widget.show;
  late String? _matchedLabel = widget.matchedLabel;

  DanmuSettings get _settings => DanmuSettings.instance;

  Future<void> _openManualSelect() async {
    final result = await showDialog<DanmuFetchResult>(
      context: context,
      barrierColor: Colors.black38,
      builder: (_) => _DanmuSelectPanel(
        title: widget.title,
        episode: widget.episode,
      ),
    );
    if (result == null || !mounted) return;
    setState(() => _matchedLabel = result.matchedLabel);
    widget.onManualPick(result);
    // 手动选了弹幕即视为想看：显示开关若关着一并打开
    // （写回默认，与面板「显示弹幕」同一语义）。
    if (!_show) {
      setState(() => _show = true);
      widget.onShowChanged(true);
    }
  }

  Widget _switchRow({
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    final enabled = onChanged != null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: enabled ? Colors.white : Colors.white38,
                    fontSize: 16,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: TextStyle(
                      color: enabled ? Colors.white54 : Colors.white30,
                      fontSize: 13,
                      height: 1.35,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          _panelSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }

  Widget _sliderRow({
    required String title,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String valueLabel,
    required ValueChanged<double> onChanged,
    required String logName,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          SizedBox(
            width: 68,
            child: Text(
              title,
              style: const TextStyle(color: Colors.white, fontSize: 15),
            ),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderThemeData(
                trackHeight: 3,
                activeTrackColor: _kPink,
                inactiveTrackColor: Colors.white24,
                thumbColor: Colors.white,
                overlayColor: _kPink.withValues(alpha: 0.18),
                thumbShape: const RoundSliderThumbShape(
                  enabledThumbRadius: 14,
                ),
                overlayShape: const RoundSliderOverlayShape(
                  overlayRadius: 22,
                ),
              ),
              child: Slider(
                value: value.clamp(min, max).toDouble(),
                min: min,
                max: max,
                divisions: divisions,
                onChanged: onChanged,
                onChangeEnd: (v) => _logSetting(logName, v),
              ),
            ),
          ),
          SizedBox(
            width: 46,
            child: Text(
              valueLabel,
              textAlign: TextAlign.right,
              style: const TextStyle(color: Colors.white54, fontSize: 14),
            ),
          ),
        ],
      ),
    );
  }

  Widget _selectRow() {
    final matched = _matchedLabel;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Material(
        color: _kCardBg,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => unawaited(_openManualSelect()),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '选择弹幕',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        matched == null
                            ? '未匹配到弹幕，可点右上角弹幕按钮手动选择'
                            : '当前：$matched',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 13,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right, color: Colors.white38),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final width = size.width - 24 > 460 ? 460.0 : size.width - 24;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
      child: Container(
        width: width,
        constraints: BoxConstraints(maxHeight: size.height * 0.92),
        decoration: BoxDecoration(
          color: _kPanelBg,
          borderRadius: BorderRadius.circular(24),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 8, 6),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '弹幕',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Flexible(
              child: ListenableBuilder(
                listenable: _settings,
                builder: (context, _) {
                  final s = _settings;
                  return SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _switchRow(
                          title: '显示弹幕',
                          value: _show,
                          onChanged: (v) {
                            setState(() => _show = v);
                            _logSetting('show', v);
                            widget.onShowChanged(v);
                          },
                        ),
                        _selectRow(),
                        _switchRow(
                          title: '自动匹配弹幕',
                          value: s.autoMatch,
                          onChanged: (v) {
                            s.setAutoMatch(v);
                            _logSetting('autoMatch', v);
                            if (v) widget.onAutoMatchTurnedOn();
                          },
                        ),
                        // 审计结论：CatFlix 无源自带弹幕通道
                        // （danmuSearchUrl 未保留、无弹幕字段），
                        // 不可用态占位，不画假开关。
                        _switchRow(
                          title: '优先用视频自带的弹幕',
                          subtitle: '源或平台自带弹幕时先用它，没有再用软件的'
                              '弹幕源；关掉则反过来。当前源没有自带弹幕'
                              '通道，此项暂不可用',
                          value: true,
                          onChanged: null,
                        ),
                        _switchRow(
                          title: '覆盖整个屏幕（含黑边）',
                          value: s.coverScreen,
                          onChanged: (v) {
                            s.setCoverScreen(v);
                            _logSetting('coverScreen', v);
                          },
                        ),
                        _switchRow(
                          title: '炫彩弹幕',
                          subtitle: '把一部分白色弹幕换成彩色和渐变描边，'
                              '对之后出现的弹幕生效',
                          value: s.colorful,
                          onChanged: (v) {
                            s.setColorful(v);
                            _logSetting('colorful', v);
                          },
                        ),
                        _sliderRow(
                          title: '不透明度',
                          value: s.opacity * 100,
                          min: 0,
                          max: 100,
                          divisions: 100,
                          valueLabel: '${(s.opacity * 100).round()}%',
                          onChanged: (v) => s.setOpacity(v / 100),
                          logName: 'opacity',
                        ),
                        _sliderRow(
                          title: '字号',
                          value: s.fontSize,
                          min: DanmuSettings.fontSizeMin,
                          max: DanmuSettings.fontSizeMax,
                          divisions: 22,
                          valueLabel: '${s.fontSize.round()}',
                          onChanged: s.setFontSize,
                          logName: 'fontSize',
                        ),
                        _sliderRow(
                          title: '粗细',
                          value: s.weight.toDouble(),
                          min: 0,
                          max: 2,
                          divisions: 2,
                          valueLabel: s.weightLabel,
                          onChanged: (v) => s.setWeight(v.round()),
                          logName: 'weight',
                        ),
                        _sliderRow(
                          title: '描边',
                          value: s.stroke,
                          min: DanmuSettings.strokeMin,
                          max: DanmuSettings.strokeMax,
                          divisions: 30,
                          valueLabel: s.stroke.toStringAsFixed(1),
                          onChanged: s.setStroke,
                          logName: 'stroke',
                        ),
                        _sliderRow(
                          title: '显示区域',
                          value: s.areaPercent,
                          min: DanmuSettings.areaMin,
                          max: DanmuSettings.areaMax,
                          divisions: 95,
                          valueLabel: '${s.areaPercent.round()}%',
                          onChanged: s.setAreaPercent,
                          logName: 'areaPercent',
                        ),
                        _sliderRow(
                          title: '滚动时长',
                          value: s.scrollSeconds,
                          min: DanmuSettings.scrollSecondsMin,
                          max: DanmuSettings.scrollSecondsMax,
                          divisions: 16,
                          valueLabel: '${s.scrollSeconds.round()}秒',
                          onChanged: s.setScrollSeconds,
                          logName: 'scrollSeconds',
                        ),
                        _switchRow(
                          title: '屏蔽顶部弹幕',
                          value: s.blockTop,
                          onChanged: (v) {
                            s.setBlockTop(v);
                            _logSetting('blockTop', v);
                          },
                        ),
                        _switchRow(
                          title: '屏蔽底部弹幕',
                          value: s.blockBottom,
                          onChanged: (v) {
                            s.setBlockBottom(v);
                            _logSetting('blockBottom', v);
                          },
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 单个源在手动选择面板里的搜索状态（逐源独立加载/报错，
/// 一个源挂了不拖垮其它源的结果）。
class _SourceSearch {
  _SourceSearch(this.source);

  final DanmuSource source;
  bool loading = true;
  String? error;
  List<DanmuAnimeOption> animes = const <DanmuAnimeOption>[];

  /// 已展开集列表的番剧 id（同时只展开一条）。
  String? expandedAnimeId;
  bool episodesLoading = false;
  String? episodesError;
  List<DanmuEpisodeOption> episodes = const <DanmuEpisodeOption>[];

  /// 正在加载弹幕的集 id（行内转圈，防重复点）。
  String? pickingEpisodeId;
}

/// R74「选择弹幕」手动选择面板（照视频：标题「选择弹幕」+
/// 右上 ×，顶部搜索框预填当前片名，下方逐个源的搜索结果；
/// 点番剧展开集列表，点一集加载该集弹幕替换当前）。
class _DanmuSelectPanel extends StatefulWidget {
  const _DanmuSelectPanel({
    super.key,
    required this.title,
    required this.episode,
  });

  final String title;
  final int episode;

  @override
  State<_DanmuSelectPanel> createState() => _DanmuSelectPanelState();
}

class _DanmuSelectPanelState extends State<_DanmuSelectPanel> {
  late final TextEditingController _keyword =
      TextEditingController(text: widget.title);
  List<_SourceSearch> _sections = <_SourceSearch>[];
  int _searchGen = 0;
  String? _pickError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _search());
  }

  @override
  void dispose() {
    _searchGen++;
    _keyword.dispose();
    super.dispose();
  }

  /// 逐个已启用源并发搜索（源顺序即展示顺序）；单源失败
  /// 在该源段内显示原因。日志只记源个数，逐源结果由
  /// danmu_client 记 host + 条数，不记关键词。
  void _search() {
    final keyword = _keyword.text.trim();
    final sources = DanmuStore.instance.enabledSources;
    AppLogger.instance.info(
      '[danmu-manual-search] start sources=${sources.length}',
      screen: '播放',
      operation: 'danmu-manual-search',
    );
    final gen = ++_searchGen;
    setState(() {
      _pickError = null;
      _sections = sources.map(_SourceSearch.new).toList();
    });
    if (keyword.isEmpty) {
      setState(() {
        for (final section in _sections) {
          section.loading = false;
          section.error = '输入关键词后搜索';
        }
      });
      return;
    }
    for (final section in _sections) {
      unawaited(() async {
        try {
          final animes = await DanmuClient.instance
              .searchAnimeForManual(section.source, keyword);
          if (!mounted || gen != _searchGen) return;
          setState(() {
            section.loading = false;
            section.animes = animes;
          });
        } on DanmuException catch (e) {
          if (!mounted || gen != _searchGen) return;
          setState(() {
            section.loading = false;
            section.error = e.message;
          });
        }
      }());
    }
  }

  Future<void> _toggleAnime(_SourceSearch section, DanmuAnimeOption anime) async {
    if (section.expandedAnimeId == anime.animeId) {
      setState(() => section.expandedAnimeId = null);
      return;
    }
    setState(() {
      section.expandedAnimeId = anime.animeId;
      section.episodesLoading = true;
      section.episodesError = null;
      section.episodes = const <DanmuEpisodeOption>[];
    });
    try {
      final episodes =
          await DanmuClient.instance.fetchEpisodesForManual(anime);
      if (!mounted || section.expandedAnimeId != anime.animeId) return;
      setState(() {
        section.episodesLoading = false;
        section.episodes = episodes;
      });
    } on DanmuException catch (e) {
      if (!mounted || section.expandedAnimeId != anime.animeId) return;
      setState(() {
        section.episodesLoading = false;
        section.episodesError = e.message;
      });
    }
  }

  Future<void> _pickEpisode(
    _SourceSearch section,
    DanmuEpisodeOption episode,
  ) async {
    if (section.pickingEpisodeId != null) return;
    setState(() {
      section.pickingEpisodeId = episode.episodeId;
      _pickError = null;
    });
    try {
      final result =
          await DanmuClient.instance.fetchEpisodeForManual(episode);
      if (!mounted) return;
      if (result.comments.isEmpty) {
        setState(() {
          section.pickingEpisodeId = null;
          _pickError = '该集暂无弹幕，换一集或换个源试试';
        });
        return;
      }
      Navigator.of(context).pop(result);
    } on DanmuException catch (e) {
      if (!mounted) return;
      setState(() {
        section.pickingEpisodeId = null;
        _pickError = e.message;
      });
    }
  }

  Widget _sectionBody(_SourceSearch section) {
    if (section.loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 14),
        child: Center(
          child: SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(
              color: Colors.white54,
              strokeWidth: 2,
            ),
          ),
        ),
      );
    }
    if (section.error != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Text(
          section.error!,
          style: const TextStyle(color: Colors.white38, fontSize: 13),
        ),
      );
    }
    if (section.animes.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 10),
        child: Text(
          '未搜索到结果',
          style: TextStyle(color: Colors.white38, fontSize: 13),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final anime in section.animes) ...[
          InkWell(
            onTap: () => unawaited(_toggleAnime(section, anime)),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      anime.title.isEmpty ? '（无标题）' : anime.title,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 15),
                    ),
                  ),
                  Icon(
                    section.expandedAnimeId == anime.animeId
                        ? Icons.expand_less
                        : Icons.expand_more,
                    color: Colors.white38,
                    size: 20,
                  ),
                ],
              ),
            ),
          ),
          if (section.expandedAnimeId == anime.animeId)
            _episodesBody(section),
        ],
      ],
    );
  }

  Widget _episodesBody(_SourceSearch section) {
    if (section.episodesLoading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Center(
          child: SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(
              color: Colors.white54,
              strokeWidth: 2,
            ),
          ),
        ),
      );
    }
    if (section.episodesError != null) {
      return Padding(
        padding: const EdgeInsets.only(left: 12, top: 4, bottom: 10),
        child: Text(
          section.episodesError!,
          style: const TextStyle(color: Colors.white38, fontSize: 13),
        ),
      );
    }
    if (section.episodes.isEmpty) {
      return const Padding(
        padding: EdgeInsets.only(left: 12, top: 4, bottom: 10),
        child: Text(
          '该番剧暂无集数',
          style: TextStyle(color: Colors.white38, fontSize: 13),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final episode in section.episodes)
          InkWell(
            onTap: () => unawaited(_pickEpisode(section, episode)),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 9, 4, 9),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      episode.episodeTitle.isEmpty
                          ? '第${episode.number ?? '?'}集'
                          : episode.episodeTitle,
                      style: TextStyle(
                        color: episode.number == widget.episode
                            ? _kPink
                            : Colors.white70,
                        fontSize: 14,
                      ),
                    ),
                  ),
                  if (episode.number == widget.episode)
                    const Text(
                      '当前集',
                      style: TextStyle(color: _kPink, fontSize: 12),
                    ),
                  if (section.pickingEpisodeId == episode.episodeId)
                    const Padding(
                      padding: EdgeInsets.only(left: 8),
                      child: SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(
                          color: Colors.white54,
                          strokeWidth: 2,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final width = size.width - 24 > 460 ? 460.0 : size.width - 24;
    final noSource = DanmuStore.instance.enabledSources.isEmpty;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
      child: Padding(
        // 键盘弹起时面板上移，不被键盘盖住搜索框。
        padding:
            EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: Container(
          width: width,
          constraints: BoxConstraints(maxHeight: size.height * 0.92),
          decoration: BoxDecoration(
            color: _kPanelBg,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 8, 6),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '选择弹幕',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 2, 20, 10),
                child: TextField(
                  controller: _keyword,
                  style: const TextStyle(color: Colors.white, fontSize: 15),
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    hintText: '搜索番剧名',
                    hintStyle: const TextStyle(color: Colors.white38),
                    prefixIcon:
                        const Icon(Icons.search, color: Colors.white38),
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.cancel,
                          color: Colors.white38, size: 18),
                      onPressed: () {
                        _keyword.clear();
                        setState(() {});
                      },
                    ),
                    filled: true,
                    fillColor: _kCardBg,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                ),
              ),
              if (_pickError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Text(
                    _pickError!,
                    style: const TextStyle(color: _kPink, fontSize: 13),
                  ),
                ),
              Flexible(
                child: noSource
                    ? const Padding(
                        padding: EdgeInsets.fromLTRB(20, 8, 20, 24),
                        child: Text(
                          '未配置弹幕源（设置 → 播放 → 弹幕源），'
                          '添加并启用后可在这里手动选择。',
                          style:
                              TextStyle(color: Colors.white54, fontSize: 14),
                        ),
                      )
                    : SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final section in _sections) ...[
                              Padding(
                                padding:
                                    const EdgeInsets.only(top: 10, bottom: 2),
                                child: Text(
                                  section.source.name.isEmpty
                                      ? '弹幕源'
                                      : section.source.name,
                                  style: const TextStyle(
                                    color: Colors.white38,
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              _sectionBody(section),
                            ],
                          ],
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
