import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/node_cat_client.dart';
import '../../core/app_toast.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../core/models/site.dart';
import '../../data/store.dart';
import '../../engine/runtime.dart';
import '../../player/play_url_guard.dart';
import '../../player/player_session.dart';
import '../../widgets/theme.dart';
import 'player_page.dart';

/// R59：push:// 网盘分享链接的统一解析入口（HTML 源 fm.play、
/// 详情页 play 返回 push、网页导航 push 链接共用）。
///
/// 阶段链：push-parse（剥前缀+识别网盘）→ push-site（挑候选
/// 站）→ push-detail（detail(分享链接) 拿文件/选集列表）→
/// push-play（play(flag, token) 拿直链）→ 播放器。
///
/// 诚实边界：CatFlix 无独立网盘解析引擎（无各网盘官方 API
/// 客户端、无网盘 cookie 设置项；登录在猫源自带配置页完成）。
/// 解析只能靠当前猫源、或换 HTML/直播源前留存的上一猫源
/// （Store.lastCatSites，引擎 worker 未卸载仍可服务）里的
/// 推送/网盘站点。无候选站或全部解析失败时弹诚实提示 +
/// 复制链接，绝不静默拒绝、绝不编造直链。
///
/// 日志只记网盘类型/host/站点 key/计数，不记完整分享链接。
class PushPlaySheet {
  PushPlaySheet._();

  /// 打开 push 解析。 [url] 可为 push://… 或裸分享链接。
  /// [title] 页面给的标题（可空），[headers] fm.play 附带头
  /// （直链形态时透传播放器；网盘解析形态由蜘蛛 play 给头）。
  static Future<void> show(
    BuildContext context, {
    required Store store,
    required String url,
    String title = '',
    Map<String, String> headers = const <String, String>{},
  }) async {
    final inner = (parsePushInner(url) ?? url).trim();
    final innerCheck = checkPlayUrl(inner);
    final pan = classifyPan(inner);
    AppLogger.instance.info(
      'push 链接[stage=push-parse] pan=${pan.type} host=${innerCheck.host} '
      'innerScheme=${innerCheck.scheme}',
      screen: '播放',
      operation: 'push',
    );

    // 内层本身是媒体直链（push://https://…/x.mp4 等）：直接播，
    // 不绕网盘站。判据与 HTML 嗅探一致：可播 scheme + 媒体后缀
    // （路径或 query）；无后缀的 http 内层按分享链接处理。
    if (innerCheck.ok && _looksLikeMedia(inner)) {
      AppLogger.instance.info(
        'push 内层为媒体直链[stage=push-direct] host=${innerCheck.host}',
        screen: '播放',
        operation: 'push',
      );
      _openPlayer(context,
          store: store,
          line: PlayResult(url: inner, headers: headers, flag: 'push'),
          title: title);
      return;
    }

    if (!innerCheck.ok && innerCheck.scheme != 'http' &&
        innerCheck.scheme != 'https') {
      // magnet/ed2k/thunder 等：无 BT/电驴引擎，诚实提示+复制。
      await _showUnsupported(
        context,
        shareUrl: inner,
        message: '暂不支持该链接解析：${innerCheck.reason}。'
            'CatFlix 没有磁力/电驴下载引擎，可复制链接到其他应用打开。',
      );
      return;
    }

    final usingCurrent = store.sites.isNotEmpty;
    final pool = usingCurrent ? store.sites : store.lastCatSites;
    final candidates = rankPanSites(pool, pan);
    AppLogger.instance.info(
      'push 候选站[stage=push-site] pan=${pan.type} '
      'pool=${usingCurrent ? 'current' : 'retained'} poolSize=${pool.length} '
      'candidates=${candidates.map((s) => s.key).join(',')}',
      screen: '播放',
      operation: 'push',
    );
    if (candidates.isEmpty) {
      await _showUnsupported(
        context,
        shareUrl: inner,
        message: pool.isEmpty
            ? '暂不支持该网盘解析：当前没有可用的猫源站点。'
                '请先切换到带推送/网盘站的猫源（并在源配置页登录${pan.label}），'
                '再回来点这个链接；或复制链接到其他应用打开。'
            : '暂不支持该网盘解析：当前源里没有能解析${pan.label}的推送/网盘站点。'
                '可切换带网盘站的猫源后重试，或复制链接到其他应用打开。',
      );
      return;
    }

    if (!context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => _PushResolveSheet(
        store: store,
        shareUrl: inner,
        pan: pan,
        candidates: candidates,
        title: title,
      ),
    );
  }

  static bool _looksLikeMedia(String url) {
    const suffixes = <String>[
      '.m3u8', '.mp4', '.mkv', '.mov', '.flv', '.ts', '.avi',
      '.webm', '.mp3', '.m4a', '.aac',
    ];
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    final path = uri.path.toLowerCase();
    if (suffixes.any(path.endsWith)) return true;
    final query = uri.query.toLowerCase();
    return suffixes.any(query.contains);
  }

  static void _openPlayer(
    BuildContext context, {
    required Store store,
    required PlayResult line,
    required String title,
    String? episodeName,
  }) {
    final playTitle = title.trim().isEmpty ? '网盘播放' : title.trim();
    final session = PlayerSession.instance;
    session.start(
      line: line,
      sessionKey: 'push::${line.flag}::$playTitle::${episodeName ?? ''}',
      store: store,
      title: playTitle,
      episodeName: episodeName,
    );
    session.beginFullscreen();
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage.session(session),
    ));
  }

  /// 诚实提示：说明为什么不能解析 + 复制链接按钮。
  static Future<void> _showUnsupported(
    BuildContext context, {
    required String shareUrl,
    required String message,
  }) async {
    AppLogger.instance.warn(
      'push 无法解析[stage=push-unsupported] '
      'host=${Uri.tryParse(shareUrl)?.host ?? ''}',
      screen: '播放',
      operation: 'push',
    );
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: AppTheme.darkSurface,
        title: const Text('无法解析该链接',
            style: TextStyle(color: Colors.white, fontSize: 16)),
        content: Text(message,
            style: const TextStyle(color: Colors.white70, fontSize: 14)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text('关闭'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.pink,
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              unawaited(Clipboard.setData(ClipboardData(text: shareUrl)));
              Navigator.pop(dialogCtx);
              showAppToast(context, '分享链接已复制');
            },
            child: const Text('复制链接'),
          ),
        ],
      ),
    );
  }
}

/// 一条可点播文件（线路 flag + 集 token + 展示名）。
class _PushEpisode {
  const _PushEpisode({
    required this.site,
    required this.flag,
    required this.token,
    required this.name,
  });

  final Site site;
  final String flag;
  final String token;
  final String name;
}

class _PushResolveSheet extends StatefulWidget {
  const _PushResolveSheet({
    required this.store,
    required this.shareUrl,
    required this.pan,
    required this.candidates,
    required this.title,
  });

  final Store store;
  final String shareUrl;
  final PanKind pan;
  final List<Site> candidates;
  final String title;

  @override
  State<_PushResolveSheet> createState() => _PushResolveSheetState();
}

class _PushResolveSheetState extends State<_PushResolveSheet> {
  bool _loading = true;
  bool _resolvingEpisode = false;
  String _status = '正在解析网盘文件…';
  String? _failure;
  List<_PushEpisode> _episodes = const <_PushEpisode>[];
  String _resolvedTitle = '';
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_resolve());
    });
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  Future<void> _resolve() async {
    final gen = ++_generation;
    final client = NodeCatClient(manager: AppRuntime.instance.manager);
    final failures = <String>[];
    for (final site in widget.candidates) {
      if (!mounted || gen != _generation) return;
      setState(() => _status = '正在用「${site.displayName}」解析${widget.pan.label}…');
      try {
        final info = await client.fetchDetailInfo(site, widget.shareUrl,
            timeout: const Duration(seconds: 20));
        if (!mounted || gen != _generation) return;
        final episodes = <_PushEpisode>[];
        if (info != null) {
          for (final line in info.lines) {
            if (line.episodes.isEmpty) {
              if (line.token.isNotEmpty) {
                episodes.add(_PushEpisode(
                    site: site,
                    flag: line.flag,
                    token: line.token,
                    name: line.name.isEmpty ? line.flag : line.name));
              }
            } else {
              for (final ep in line.episodes) {
                episodes.add(_PushEpisode(
                    site: site, flag: line.flag, token: ep.token, name: ep.name));
              }
            }
          }
          if (episodes.isEmpty) {
            for (final card in info.resources) {
              episodes.add(_PushEpisode(
                  site: site,
                  flag: card.flag,
                  token: card.token,
                  name: card.fileName.isEmpty ? card.name : card.fileName));
            }
          }
        }
        AppLogger.instance.info(
          'push detail[stage=push-detail] site=${site.key} '
          'lines=${info?.lines.length ?? 0} episodes=${episodes.length}',
          screen: '播放',
          operation: 'push',
        );
        if (episodes.isNotEmpty) {
          _resolvedTitle = (info?.title ?? '').trim();
          if (episodes.length == 1) {
            // 单文件直接解析播放，不多一层点选。
            await _playEpisode(episodes.first, gen);
            return;
          }
          setState(() {
            _loading = false;
            _episodes = episodes;
            _status = '共 ${episodes.length} 个文件，点选播放';
          });
          return;
        }
        failures.add('${site.displayName}：未返回文件列表');
      } catch (e) {
        if (!mounted || gen != _generation) return;
        AppLogger.instance.warn(
          'push detail 失败[stage=push-detail] site=${site.key} '
          'error=${e.runtimeType}',
          screen: '播放',
          operation: 'push',
        );
        failures.add('${site.displayName}：解析失败（${e.runtimeType}）');
      }
    }

    // detail 全空时的兜底：个别蜘蛛不实现 detail(分享链接)，
    // 但 play(flag='', id=分享链接) 能直接出直链。只试首选站，
    // 有界一次，不连环敲站。
    if (mounted && gen == _generation && widget.candidates.isNotEmpty) {
      final site = widget.candidates.first;
      setState(() => _status = '正在用「${site.displayName}」直接解析…');
      try {
        final results = await client.play(site, '', widget.shareUrl);
        if (!mounted || gen != _generation) return;
        final playable = _firstPlayable(results);
        AppLogger.instance.info(
          'push play 兜底[stage=push-play] site=${site.key} '
          'results=${results.length} playable=${playable != null}',
          screen: '播放',
          operation: 'push',
        );
        if (playable != null) {
          _finishToPlayer(playable, null);
          return;
        }
      } catch (e) {
        AppLogger.instance.warn(
          'push play 兜底失败[stage=push-play] site=${site.key} '
          'error=${e.runtimeType}',
          screen: '播放',
          operation: 'push',
        );
      }
    }

    if (!mounted || gen != _generation) return;
    AppLogger.instance.warn(
      'push 解析失败[stage=push-failed] pan=${widget.pan.type} '
      'tried=${widget.candidates.map((s) => s.key).join(',')}',
      screen: '播放',
      operation: 'push',
    );
    setState(() {
      _loading = false;
      _failure = '暂不支持该网盘解析：已试 ${failures.join('；')}。'
          '常见原因：该网盘未在源配置页登录、分享已失效/需提取码、'
          '或当前源的网盘站不支持${widget.pan.label}。'
          '可复制链接到其他应用打开。';
    });
  }

  PlayResult? _firstPlayable(List<PlayResult> results) {
    for (final r in results) {
      if (r.url.isEmpty || r.isWebParseOnly) continue;
      if (checkPlayUrl(r.url).ok) return r;
    }
    return null;
  }

  Future<void> _playEpisode(_PushEpisode episode, int gen) async {
    if (_resolvingEpisode) return;
    setState(() {
      _resolvingEpisode = true;
      _loading = true;
      _status = '正在获取播放直链…';
    });
    final client = NodeCatClient(manager: AppRuntime.instance.manager);
    try {
      final results =
          await client.play(episode.site, episode.flag, episode.token);
      if (!mounted || gen != _generation) return;
      final playable = _firstPlayable(results);
      AppLogger.instance.info(
        'push play[stage=push-play] site=${episode.site.key} '
        'flag=${episode.flag} results=${results.length} '
        'playable=${playable != null} '
        'host=${playable == null ? '-' : Uri.tryParse(playable.url)?.host ?? '-'}',
        screen: '播放',
        operation: 'push',
      );
      if (playable == null) {
        setState(() {
          _loading = false;
          _resolvingEpisode = false;
          if (_episodes.isEmpty) {
            _failure = '暂不支持该网盘解析：站点未返回可播放直链'
                '（可能未登录${widget.pan.label}或分享已失效）。'
                '可复制链接到其他应用打开。';
          } else {
            _status = '该文件未解析出直链（可能未登录网盘），可换一个文件或复制链接';
          }
        });
        return;
      }
      _finishToPlayer(playable, episode.name);
    } catch (e) {
      if (!mounted || gen != _generation) return;
      AppLogger.instance.warn(
        'push play 失败[stage=push-play] site=${episode.site.key} '
        'error=${e.runtimeType}',
        screen: '播放',
        operation: 'push',
      );
      setState(() {
        _loading = false;
        _resolvingEpisode = false;
        if (_episodes.isEmpty) {
          _failure = '网盘解析失败（${e.runtimeType}）：'
              '可能未在源配置页登录${widget.pan.label}，或分享已失效。'
              '可复制链接到其他应用打开。';
        } else {
          _status = '解析直链失败（可能未登录网盘），可换一个文件或复制链接';
        }
      });
    }
  }

  void _finishToPlayer(PlayResult line, String? episodeName) {
    final navigator = Navigator.of(context);
    final title = _resolvedTitle.isNotEmpty ? _resolvedTitle : widget.title;
    navigator.pop();
    // pop 后用根 navigator 的 context 继续 push 播放页。
    final rootContext = navigator.context;
    PushPlaySheet._openPlayer(rootContext,
        store: widget.store, line: line, title: title, episodeName: episodeName);
  }

  @override
  Widget build(BuildContext context) {
    final title = _resolvedTitle.isNotEmpty
        ? _resolvedTitle
        : (widget.title.trim().isEmpty
            ? '${widget.pan.label}分享'
            : widget.title.trim());
    return Container(
      constraints:
          BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.75),
      decoration: const BoxDecoration(
        color: AppTheme.darkSurface,
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    color: Colors.white70,
                    tooltip: '关闭',
                    onPressed: () {
                      _generation++;
                      Navigator.pop(context);
                    },
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                _failure ?? _status,
                style: TextStyle(
                    color: _failure != null ? Colors.orangeAccent : Colors.white54,
                    fontSize: 13),
              ),
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.only(bottom: 24),
                child: Center(child: CircularProgressIndicator()),
              ),
            if (!_loading && _episodes.isNotEmpty)
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 12),
                  itemCount: _episodes.length,
                  separatorBuilder: (_, __) => Divider(
                    height: 1,
                    thickness: 1,
                    color: Colors.white.withValues(alpha: 0.06),
                    indent: 56,
                  ),
                  itemBuilder: (_, i) {
                    final episode = _episodes[i];
                    return ListTile(
                      leading: const Icon(Icons.play_circle_outline,
                          color: AppTheme.pink),
                      title: Text(
                        episode.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontSize: 14),
                      ),
                      subtitle: Text(
                        episode.flag,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            const TextStyle(color: Colors.white38, fontSize: 12),
                      ),
                      onTap: () => unawaited(_playEpisode(episode, _generation)),
                    );
                  },
                ),
              ),
            if (!_loading)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                child: OutlinedButton.icon(
                  onPressed: () {
                    unawaited(
                        Clipboard.setData(ClipboardData(text: widget.shareUrl)));
                    showAppToast(context, '分享链接已复制');
                  },
                  icon: const Icon(Icons.copy, size: 16),
                  label: const Text('复制分享链接'),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
