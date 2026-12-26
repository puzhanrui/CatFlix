import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/logging/app_logger.dart';
import '../../core/models/video_item.dart';
import '../../widgets/cached_cover_image.dart';
import '../../widgets/theme.dart';
import '../music/music_keepalive.dart';
import 'hero_trailer.dart';

/// R27：豆瓣图床防盗链需 Referer，否则轮播大图 403 只剩灰占位（录屏实证）。
/// 与 home_page.dart 的 picHeadersFor 同规则（两文件互相 import 会成环，
/// 故各留一份）。
/// R38 F2：只带 Referer 不够（见 home_page.dart 的 R38 F1 注释），
/// doubanio 域名同时带 Referer 与 iPhone Safari UA。
/// R40 P2：R38 的 UA 项已删——NetworkImage 用 headers.add() 追加 UA，
/// 线上会折叠成含 Dart 的双值 UA 被豆瓣 WAF 拒（见 home_page.dart
/// picHeadersFor 的 R40 注释）；默认 UA 已由 main() 的 HttpOverrides
/// 换成 iPhone UA，此处只留 Referer，勿加回 'User-Agent'。
Map<String, String>? _picHeaders(String pic) {
  if (pic.contains('doubanio.com')) {
    return const {
      'Referer': 'https://movie.douban.com/',
    };
  }
  return null;
}

/// R33：全幅 hero 轮播（对标 biecuile 媒体页）——海报全宽顶到上缘，
/// 单张全幅（viewportFraction 1.0，无圆角、无标题字：标题是海报 artwork 自带），
/// 底部渐隐入黑；年/评分/dots 由 home_page 按当前页渲染。
/// resetKey 变化时归位到第 0 页（切分类防越界）。
class HeroCarousel extends StatefulWidget {
  const HeroCarousel({
    super.key,
    required this.items,
    required this.resetKey,
    this.height = 400,
    this.onTap,
    this.onPageChanged,
    this.autoScroll = true,
    this.trailerEnabled = false,
    this.heroVisible = true,
    this.onTrailerPlayingChanged,
  });

  final List<VideoItem> items;
  /// 分类/源标识，变化时 controller 跳回 0。
  final String resetKey;
  /// 海报区高度（对标截图：375pt 宽屏上约 400pt）。
  final double height;
  final void Function(VideoItem item)? onTap;
  final void Function(int index)? onPageChanged;

  /// R46：轮播自动滚动开关（设置 → 首页与导航）；关时只手动滑动，
  /// 已武装的 Timer 在 didUpdateWidget 里取消。默认开（原行为）。
  final bool autoScroll;

  /// R133：大海报预告片开关（仅 TMDB 模式由 home_page 传 true；
  /// 豆瓣模式只显示海报）。当前页停留约 1.5 秒后静音预告淡入，
  /// 见 hero_trailer.dart。
  final bool trailerEnabled;

  /// R133：hero 是否还在屏幕内（home_page 按 ListView 滚动位置
  /// 传入）；滚出后停播释放，滚回重新走停留→淡入。
  final bool heroVisible;

  /// R137：当前页预告是否正在播放（dong 问入口图标挡不挡
  /// 电影）：home_page 据此把唱片入口变淡到约四成，
  /// 预告停/切页恢复。只在变化时回调。
  final void Function(bool playing)? onTrailerPlayingChanged;

  @override
  State<HeroCarousel> createState() => _HeroCarouselState();
}

class _HeroCarouselState extends State<HeroCarousel> {
  /// R42：自动轮播间隔/动画时长。间隔从上一页停稳（或用户松手）起算。
  static const Duration _autoInterval = Duration(milliseconds: 4500);
  static const Duration _autoAnimDuration = Duration(milliseconds: 600);

  final PageController _controller = PageController(viewportFraction: 1.0);
  String _lastResetKey = '';

  /// R42 自动滚动状态机：单次 Timer 用完即弃、每次重新武装（不用
  /// periodic），故 reset/松手/停稳都只需 cancel+重建，永远至多一个
  /// Timer，不会叠加。[_autoTimer] 为 null 表示未武装（动画中、用户
  /// 触摸中或 items<2）。
  Timer? _autoTimer;
  /// 当前页（onPageChanged 同步），items 缩短时据此防越界。
  int _currentPage = 0;
  /// 落在轮播上的手指个数（多指时全部抬起才算松手）。
  int _activePointers = 0;
  /// 自动 animateToPage 进行中，防并发 animate / 重复武装。
  bool _animating = false;

  bool get _userInteracting => _activePointers > 0;
  bool get _autoEligible => widget.autoScroll && widget.items.length >= 2;

  /// R133：预告状态（按页下标）与当前页停留起点，驱动自动轮播
  /// 间隔：预告播放中当前张总停留约 14 秒；预告查询/加载中先给
  /// 8 秒窗口（海报 1.5 秒 + 解析/缓冲），失败则回到原 4.5 秒
  /// 节奏（按已停留时长折算，不无限停住）。
  final Map<int, HeroTrailerState> _trailerStates =
      <int, HeroTrailerState>{};
  DateTime? _dwellStart;
  String _itemsSignature = '';

  /// R133：音乐播放中不播预告（不抢音频会话）；监听单例变化。
  bool _musicPlaying = false;

  bool _trailerEligible(VideoItem item) =>
      widget.trailerEnabled &&
      (item.remarks.trim() == 'movie' || item.remarks.trim() == 'tv') &&
      int.tryParse(item.id) != null;

  Duration _interval() {
    final start = _dwellStart;
    final elapsed =
        start == null ? Duration.zero : DateTime.now().difference(start);
    Duration remain(Duration total, Duration floor) {
      final left = total - elapsed;
      return left < floor ? floor : left;
    }

    final state = _trailerStates[_currentPage];
    if (state == HeroTrailerState.playing) {
      return remain(const Duration(seconds: 14), const Duration(seconds: 5));
    }
    if (_currentPage < widget.items.length &&
        _trailerEligible(widget.items[_currentPage]) &&
        state != HeroTrailerState.failed) {
      return remain(const Duration(seconds: 8), const Duration(seconds: 2));
    }
    return remain(_autoInterval, const Duration(milliseconds: 800));
  }

  /// 按当前停留状态武装 Timer（不重置停留起点；预告状态变化时用）。
  void _armTimer() {
    _autoTimer?.cancel();
    _autoTimer = null;
    if (!mounted || !_autoEligible || _userInteracting) return;
    _autoTimer = Timer(_interval(), _advance);
  }

  /// 取消现有 Timer 后重新武装一个完整间隔（reset、松手、滚动停稳时用）。
  /// 不满足条件（items<2 / 用户触摸中）时只取消、不武装。
  void _restartAuto() {
    _dwellStart = DateTime.now();
    _armTimer();
  }

  /// 仅在未武装且不在动画/触摸中时武装（父级普通 rebuild、动画完成时
  /// 用）：已有 Timer 时绝不重置，否则 home_page 每次 rebuild（自动翻页
  /// 本身就会触发）都会把间隔推后。
  void _ensureAuto() {
    if (_autoTimer != null || _animating) return;
    _armTimer();
  }

  /// R137：上次通知父级的预告播放态（去重）。
  bool _notifiedTrailerPlaying = false;

  void _notifyTrailerPlaying() {
    final playing =
        _trailerStates[_currentPage] == HeroTrailerState.playing;
    if (playing == _notifiedTrailerPlaying) return;
    _notifiedTrailerPlaying = playing;
    final callback = widget.onTrailerPlayingChanged;
    if (callback == null) return;
    // 状态变化可能发生在 build 期（子组件回调），推迟一帧
    // 通知，免父级 build 期 setState。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      callback(playing);
    });
  }

  void _onTrailerState(int index, HeroTrailerState state) {
    if (_trailerStates[index] == state) return;
    _trailerStates[index] = state;
    if (index != _currentPage) return;
    _notifyTrailerPlaying();
    if (state == HeroTrailerState.playing ||
        state == HeroTrailerState.failed) {
      // 播放中：延长到总停留约 14 秒；失败：折回原节奏。
      _armTimer();
    }
  }

  void _onMusicChanged() {
    final playing = MusicKeepAlive.instance.isPlaying;
    if (!mounted || playing == _musicPlaying) return;
    setState(() => _musicPlaying = playing);
  }

  void _cancelAuto() {
    _autoTimer?.cancel();
    _autoTimer = null;
  }

  /// Timer 到期：前进一页，最后一张 animateToPage(0) 回到第一张。
  /// 取舍：回绕是 600ms 反向滑过中间页（hero 至多 6 张，是一次快速
  /// 倒带）；jumpToPage(0) 是生硬切图；无限 itemCount+取模虽能正向
  /// 无缝回绕，但 reset/缩短/下标映射都变复杂且无真机验证条件，
  /// 故选简单可靠的 animateToPage(0)。
  void _advance() {
    _autoTimer = null;
    if (!mounted || _userInteracting || _animating) {
      // 触摸中：松手时 _restartAuto 会重新武装；动画中：动画完成时
      // _ensureAuto 会武装。此处不补 Timer，避免与那两条路径叠加。
      return;
    }
    final count = widget.items.length;
    // R46：自动滚动已关（Timer 本应在 didUpdateWidget 取消，此为兜底）。
    if (!widget.autoScroll || count < 2) return;
    if (!_controller.hasClients) {
      // PageView 尚未 attach（items 刚异步到达的极端时序）：隔一个
      // 间隔再试，而不是就此停摆。
      _ensureAuto();
      return;
    }
    final current = (_controller.page?.round() ?? _currentPage)
        .clamp(0, count - 1)
        .toInt();
    final next = current + 1 >= count ? 0 : current + 1;
    _animating = true;
    _controller
        .animateToPage(next,
            duration: _autoAnimDuration, curve: Curves.easeInOut)
        .whenComplete(() {
      // 动画被用户拖动打断 / reset 的 jumpToPage 打断时 future 同样
      // 完成；_ensureAuto 会按当时状态决定是否武装（触摸中则等松手）。
      _animating = false;
      if (mounted) _ensureAuto();
    });
  }

  @override
  void initState() {
    super.initState();
    _lastResetKey = widget.resetKey;
    _dwellStart = DateTime.now();
    _itemsSignature = _signature(widget.items);
    _musicPlaying = MusicKeepAlive.instance.isPlaying;
    MusicKeepAlive.instance.addListener(_onMusicChanged);
    // items 可能已就绪（home_page 只在 hero 非空时构建本组件）；
    // 异步到达的情形由 didUpdateWidget 的长度变化分支武装。
    _ensureAuto();
  }

  String _signature(List<VideoItem> items) =>
      items.map((i) => '${i.remarks}:${i.id}').join('|');

  @override
  void didUpdateWidget(covariant HeroCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // R46：自动滚动开关翻转——关转开补武装，开转关取消已武装 Timer
    // （_autoEligible 已叠加 autoScroll，其余路径不会再误武装）。
    if (widget.autoScroll != oldWidget.autoScroll) {
      if (widget.autoScroll) {
        _ensureAuto();
      } else {
        _cancelAuto();
      }
    }
    if (widget.resetKey != _lastResetKey) {
      _lastResetKey = widget.resetKey;
      _currentPage = 0;
      _trailerStates.clear();
      _itemsSignature = _signature(widget.items);
      if (_controller.hasClients) _controller.jumpToPage(0);
      // 归位后从头计时（items<2 时 _restartAuto 只取消不武装）。
      _restartAuto();
      return;
    }
    // R133：数据刷新换了一批条目（同长度也会发生）：旧预告状态
    // 按下标已失效，清掉后由新 overlay 重新上报。
    final signature = _signature(widget.items);
    if (signature != _itemsSignature) {
      _itemsSignature = signature;
      _trailerStates.clear();
    }
    final count = widget.items.length;
    if (count != oldWidget.items.length) {
      if (count < 2) {
        _cancelAuto();
      }
      if (count > 0 && _currentPage >= count) {
        // items 缩短到当前页之外：钳到最后一张并跳过去，防越界/空白页。
        _currentPage = count - 1;
        if (_controller.hasClients) _controller.jumpToPage(_currentPage);
        _restartAuto();
      } else if (count >= 2) {
        // 空/1 张变多张在此启动；已在跑的 Timer 不重置（数据刷新
        // 不应无限推后自动滚动）。
        _ensureAuto();
      }
    } else {
      // 长度与 resetKey 均未变（父级普通 rebuild）：只补武装，不重置。
      _ensureAuto();
    }
  }

  @override
  void dispose() {
    // 切 tab 时 shell 销毁本组件：Timer 与 controller 一并释放，
    // 重建时 initState 重新武装，不泄漏、不叠加。
    MusicKeepAlive.instance.removeListener(_onMusicChanged);
    _cancelAuto();
    _controller.dispose();
    // R137：轮播销毁（关轮播/切 tab）后入口恢复不透明。
    if (_notifiedTrailerPlaying) {
      _notifiedTrailerPlaying = false;
      final callback = widget.onTrailerPlayingChanged;
      if (callback != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          callback(false);
        });
      }
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    if (items.isEmpty) return SizedBox(height: widget.height, child: _fallback());
    return SizedBox(
      height: widget.height,
      // Listener 只旁听指针、不参与手势竞技：不吞点击、不影响
      // PageView 拖动与卡片 onTap。手指落下即暂停并取消 Timer，
      // 全部抬起后重新武装完整间隔。
      child: Listener(
        onPointerDown: (_) {
          _activePointers++;
          _cancelAuto();
          // R133：手指落下即暂停预告（suspended 传给 overlay），
          // 需 rebuild 才能下发；点声音胶囊也是先暂停、松手续播。
          if (mounted) setState(() {});
        },
        onPointerUp: (_) => _pointerReleased(),
        onPointerCancel: (_) => _pointerReleased(),
        // 手动滑动松手后还有惯性停稳过程：ScrollEnd 时再重置一次
        // 计时，保证手动滑到新页后有完整间隔才被自动推进。
        // 自动动画的 ScrollEnd 同样触发，与 whenComplete 的
        // _ensureAuto 只会留下一个 Timer（后者见已有 Timer 即跳过）。
        // return false 不拦截通知冒泡，保持原有行为。
        child: NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification.depth == 0 &&
                notification is ScrollEndNotification &&
                !_userInteracting) {
              _restartAuto();
            }
            return false;
          },
          child: PageView.builder(
            controller: _controller,
            itemCount: items.length,
            onPageChanged: (i) {
              _currentPage = i;
              _dwellStart = DateTime.now();
              // jumpToPage(0) 也可能触发本回调（reset 时发生在父 build 期间），
              // 直接 setState 会报 build 期 setState，故统一推迟一帧再通知。
              // R133：本组件也要 rebuild，新当前页的预告 active 才下发、
              // 旧页才停播（不只靠父级 _heroIndex 变化兜底）。
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                setState(() {});
                widget.onPageChanged?.call(i);
                // R137：切页后当前页预告态可能不同，同步入口
                // 变淡状态。
                _notifyTrailerPlaying();
              });
            },
            itemBuilder: (context, i) => _card(items[i], i),
          ),
        ),
      ),
    );
  }

  void _pointerReleased() {
    if (_activePointers > 0) _activePointers--;
    if (!_userInteracting) {
      // R133：松手后预告续播（suspended 解除需 rebuild）。
      if (mounted) setState(() {});
      _restartAuto();
    }
  }

  Widget _card(VideoItem item, int index) {
    // R64：hero 优先用 heroPic（TMDB backdrop w780 横幅，标题美术字
    // 在图内）；空时回落 pic（豆瓣/缓存老数据无 heroPic，走竖版海报
    // 旧行为，不留白）。
    // R129：老缓存快照里 heroPic 还是 w780/w500，显示时
    // 就地升到 w1280/w780（仅 TMDB 图床/代理的 /t/p/
    // 路径），不用等数据刷新封面就变清晰；新 URL 自然
    // 走新磁盘缓存文件。
    var pic = item.heroPic.isNotEmpty ? item.heroPic : item.pic;
    if (pic.contains('image.tmdb.org') || pic.contains('/t/p/')) {
      pic = pic
          .replaceFirst('/w780/', '/w1280/')
          .replaceFirst('/w500/', '/w780/');
    }
    return GestureDetector(
      // R53：opaque 让整张 hero（含海报加载中/失败的占位区）都
      // 命中点按，不依赖子项（图片/渐变层）各自的 hit test。
      // onTap 由 home_page 传入（带片名跳搜索）；未传时仍为无操作。
      behavior: HitTestBehavior.opaque,
      onTap: () => widget.onTap?.call(item),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (pic.isNotEmpty)
            // R79：磁盘缓存封面——冷启动先显缓存图不等网络；
            // headers/占位/失败日志与旧 Image.network 一致。
            CachedCoverImage(
                url: pic,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.high,
                headers: _picHeaders(pic),
                placeholder: _fallback(),
                // R38 F4：失败只记 host + 错误对象（不记完整 URL）；
                // 可见兜底不变，仍是灰色影片图标。
                errorBuilder: (_, Object e) {
                  AppLogger.instance.error(
                    '[douban-poster] Hero 海报加载失败 host=${Uri.tryParse(pic)?.host ?? '?'} error=$e',
                    screen: '首页',
                    operation: 'poster',
                  );
                  return _fallback();
                })
          else
            _fallback(),
          // 底部渐隐入黑：与海报下方黑底、评分/dots 行自然衔接（对标截图）。
          // R64：改用横幅 backdrop 后底部文字区仍需压暗——渐变提前到
          // 0.45 起（原 0.55），标题美术字多在中下部，提前起 fade 保证
          // 年份/评分/dots 行在亮色横幅上可读；home_page 顶部/底部
          // 叠加渐变仍在，两层叠加不变。
          Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                // R88：浅色尾端淡出到 pageBg（与 home_page
                // 叠加渐变同口径），中段仍压暗保白字。
                // R143 3A 长渐隐：起 fade 提前到 0.40、
                // 多段缓加深，与 home_page 叠加层一起
                // 把海报底部慢慢融进页面，不再硬切到
                // 每周趋势；深色尾端仍纯黑齐平 pageBg。
                // R147：与 home_page 同口径长渐隐，尾段
                // 逐段混向 pageBg，不再深黑跳白成白带。
                stops: const [0.34, 0.52, 0.64, 0.74, 0.86, 1.0], // R150 A长渐隐提前
                colors: context.isDark
                    ? const [
                        Colors.transparent,
                        Color(0x40000000),
                        Color(0x80000000),
                        Color(0xB3000000),
                        Color(0xE6000000),
                        Colors.black,
                      ]
                    : [
                        Colors.transparent,
                        const Color(0x26000000),
                        const Color(0x40000000),
                        Color.lerp(context.pageBg, Colors.black, 0.38)!,
                        Color.lerp(context.pageBg, Colors.black, 0.14)!,
                        context.pageBg,
                      ],
              ),
            ),
          ),
          // R133：预告层（仅 TMDB 模式当前页；视频 IgnorePointer
          // 不吞海报点按，声音小胶囊自带 GestureDetector 在
          // 卡片 onTap 之上，点胶囊不进搜索、点别处照旧）。
          if (_trailerEligible(item))
            HeroTrailerOverlay(
              key: ValueKey<String>(
                  'hero-trailer-${item.remarks.trim()}-${item.id}'),
              item: item,
              active: index == _currentPage &&
                  widget.heroVisible &&
                  !_musicPlaying,
              suspended: _userInteracting,
              onStateChanged: (state) => _onTrailerState(index, state),
            ),
        ],
      ),
    );
  }

  Widget _fallback() => Container(
        // R87：海报占位面随主题（深色 chip 2A2A33，略深于旧 grey800）。
        color: context.chip,
        child: Icon(Icons.movie_rounded, size: 48, color: context.text3),
      );
}
