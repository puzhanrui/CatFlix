import 'dart:async';
import 'dart:io' show HandshakeException, SocketException;
import 'package:http/http.dart' as http;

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
import '../home/source_switch_sheet.dart';
import '../settings/config_center_page.dart';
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
///
/// R65：push-detail/push-play 失败行改记 e.toString()（含状态码
/// 与蜘蛛错误摘要）；push-site 补记 activeId/srcId/hasPwd；
/// episodes==0 时补记原始 JSON 形态；提取码经 detail body 的
/// `pwd` 透传；无候选站时弹选源底弹、选后自动重试；失败文案
/// 按原因分流（未登录/需提取码/分享失效/站点不支持/网络失败）。
///
/// R71：配置中心做实后，失败不再只有「复制链接」：失败底弹多一枚
/// 「去配置中心登录${网盘}」按钮，直达配置中心 → 网盘登录页；
/// 未登录分流的下一步文案同步改指配置中心（此前写「源配置页」，
/// 用户在平台底弹点「配置」进的是空页，无处可登——见 R71 说明）。
class PushPlaySheet {
  PushPlaySheet._();

  /// 打开 push 解析。 [url] 可为 push://… 或裸分享链接。
  /// [title] 页面给的标题（可空），[headers] fm.play 附带头
  /// （直链形态时透传播放器；网盘解析形态由蜘蛛 play 给头）。
  /// [password] 分享提取码（fm.pan.play 独立字段带来，
  /// 见 html_home_page.dart _fmPlay）；非空时随 detail
  /// body 的 `pwd` 字段发给各站蜘蛛（见 node_cat_client）。
  /// [retried] 内部用：无候选站选源后自动重试时为 true，
  /// 防止重试后仍无候选站时再次弹选源死循环。
  static Future<void> show(
    BuildContext context, {
    required Store store,
    required String url,
    String title = '',
    Map<String, String> headers = const <String, String>{},
    String password = '',
    bool retried = false,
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
    // R65 P0：push-site 补记当前 worker 身份（activeId）与
    // retained 池所属源（srcId），对照池—worker 是否同源
    //（审计 H2）；hasPwd 只记是否带提取码，绝不记其值。
    final srcIdPart =
        usingCurrent ? '' : 'srcId=${store.lastCatSourceId} ';
    AppLogger.instance.info(
      'push 候选站[stage=push-site] pan=${pan.type} '
      'pool=${usingCurrent ? 'current' : 'retained'} poolSize=${pool.length} '
      'activeId=${AppRuntime.instance.manager.activeId} '
      '${srcIdPart}hasPwd=${password.isNotEmpty} '
      'candidates=${candidates.map((s) => s.key).join(',')}',
      screen: '播放',
      operation: 'push',
    );
    if (candidates.isEmpty) {
      // R65 P2：无候选站不再只给纯文本对话框——就地弹选源
      // 底弹（复用 showSourceSwitchSheet），选源成功且新池
      // 有候选站时自动重试刚才这条 push 播放；选后仍无候选
      // 站（或用户直接关弹层）回落诚实提示，带「去添加猫源」
      // 入口（一个带网盘站的猫源都没有时去资源页添加）。
      if (!retried && context.mounted) {
        final beforeId = store.activeSourceId;
        final navigator = Navigator.of(context);
        await showSourceSwitchSheet(
          context,
          store,
          hint: '选个猫源来解析这条${pan.label}分享',
        );
        // 换源后原页（HTML 整页）可能已随 activeHtmlEntry
        // 清空而卸载，context.mounted 不可靠；用换源前抓到
        // 的 Navigator 的 overlay context 重试（Overlay 是
        // Navigator 的子树，应用存活期间恒有效）。
        final effectiveCtx =
            context.mounted ? context : navigator.overlay?.context;
        if (effectiveCtx != null) {
          final newPool =
              store.sites.isNotEmpty ? store.sites : store.lastCatSites;
          if (store.activeSourceId.isNotEmpty &&
              store.activeSourceId != beforeId &&
              rankPanSites(newPool, pan).isNotEmpty) {
            await show(
              effectiveCtx,
              store: store,
              url: url,
              title: title,
              headers: headers,
              password: password,
              retried: true,
            );
            return;
          }
          await _showUnsupported(
            effectiveCtx,
            store: store,
            showAddSource: true,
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
      }
      await _showUnsupported(
        context,
        store: store,
        showAddSource: true,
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
        password: password,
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
  /// [showAddSource] 为真时多一个「去添加猫源」按钮（R65 P2：
  /// 无候选站回落时用，跳到资源页添加；磁力等不支持的链接
  /// 不给此按钮，与加源无关）。
  static Future<void> _showUnsupported(
    BuildContext context, {
    required String shareUrl,
    required String message,
    Store? store,
    bool showAddSource = false,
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
          if (showAddSource && store != null)
            TextButton(
              onPressed: () {
                Navigator.pop(dialogCtx);
                store.setSelectedTab('resource');
              },
              child: const Text('去添加猫源'),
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
/// R70：带 [size]（detail 资源卡片的 "[大小]" 前缀解析值，如
/// "11.7GB"；线路集无大小字段时为空，列表不画占位）。
class _PushEpisode {
  const _PushEpisode({
    required this.site,
    required this.flag,
    required this.token,
    required this.name,
    this.size = '',
  });

  final Site site;
  final String flag;
  final String token;
  final String name;
  final String size;
}

/// R65 P3：push 解析失败原因分流（纯展示启发式，不碰解析逻辑）。
///
/// 依据：异常类型 + 蜘蛛回的错误摘要关键词（HttpFailure.message
/// 已由 NodeCatClient 脱敏截断 160 字）。蜘蛛内部细节 Dart 侧
/// 看不到，分流只是「最可能的下一步」，不是确诊；拿不准时
/// 归 unknown，走通用文案。HttpFailure 原文绝不直接甩给用户。
enum _PushFailKind { login, needPassword, expired, unsupported, network, unknown }

/// 单站失败记录：站名 + 分流 + 给用户看的短原因。
class _PushFailure {
  const _PushFailure(this.siteName, this.kind, this.short);
  final String siteName;
  final _PushFailKind kind;
  final String short;
}

_PushFailKind _classifyPushError(Object e) {
  if (e is TimeoutException) return _PushFailKind.network;
  if (e is StateError ||
      e is SocketException ||
      e is http.ClientException ||
      e is HandshakeException) {
    return _PushFailKind.network;
  }
  if (e is HttpFailure) {
    final m = e.message;
    final lower = m.toLowerCase();
    // 该站 key 不在当前已加载 worker 上（retained 池与 worker
    // 换源后失配，审计 H2）：Fastify 路由原文。
    if (m.contains('Route') && m.contains('not found')) {
      return _PushFailKind.unsupported;
    }
    if (m.contains('提取码') ||
        m.contains('密码') ||
        lower.contains('pwd') ||
        lower.contains('password')) {
      return _PushFailKind.needPassword;
    }
    if (m.contains('登录') ||
        m.contains('未登录') ||
        lower.contains('cookie') ||
        m.contains('HTTP 401') ||
        m.contains('HTTP 403')) {
      return _PushFailKind.login;
    }
    if (m.contains('失效') ||
        m.contains('过期') ||
        m.contains('不存在') ||
        m.contains('已删除') ||
        m.contains('已取消')) {
      return _PushFailKind.expired;
    }
    // R70：蜘蛛明说「不支持的我的盘 / 不支持该网盘」是站点
    // 不支持（此前落入 unknown，文案只剩笼统「解析失败」；
    // 2026-12-11 日志：无提取码分享 nodejs_mypan 报 HTTP 500
    // 「不支持的我的盘」）。放最后：提取码/登录/失效等更具体
    // 的信号优先，纯「不支持」才归此类。
    if (m.contains('不支持')) {
      return _PushFailKind.unsupported;
    }
    return _PushFailKind.unknown;
  }
  return _PushFailKind.unknown;
}

/// 分流对应的短原因（用户可见）。
String _shortForKind(_PushFailKind kind, Object? e) {
  if (e is TimeoutException) return '解析超时';
  switch (kind) {
    case _PushFailKind.login:
      return '需登录';
    case _PushFailKind.needPassword:
      return '需要提取码';
    case _PushFailKind.expired:
      return '分享已失效';
    case _PushFailKind.unsupported:
      return '站点不支持';
    case _PushFailKind.network:
      return '网络/引擎异常';
    case _PushFailKind.unknown:
      return '解析失败';
  }
}

/// 分流对应的下一步操作（用户可见）。
String _nextStepFor(_PushFailKind kind, PanKind pan) {
  switch (kind) {
    case _PushFailKind.login:
      return '下一步：请先去配置中心登录${pan.label}，再回来重试。';
    case _PushFailKind.needPassword:
      return '下一步：这条分享可能需要提取码；请确认提取码后重试，'
          '或复制链接到其他应用打开。';
    case _PushFailKind.expired:
      return '下一步：分享可能已失效或被删除，换一条有效的分享链接试试。';
    case _PushFailKind.unsupported:
      return '下一步：换个带${pan.label}解析站的猫源再试，'
          '或复制链接到其他应用打开。';
    case _PushFailKind.network:
      return '下一步：请检查网络与引擎状态后重试。';
    case _PushFailKind.unknown:
      return '常见原因：该网盘未在配置中心登录、分享已失效/需提取码、'
          '或当前源的网盘站不支持${pan.label}。可复制链接到其他应用打开。';
  }
}

/// R65 P0：detail 原始 JSON 形态摘要（只记顶层 key 名 +
/// list 长度，不记任何值；复用 html_home_page._jsonShape
/// 的思路）。episodes==0 时记进 push-detail 日志，区分
/// 「蜘蛛回空记录」与「body 非 Map 得 null」（审计 H3）。
String _rawDetailShape(Map<String, dynamic>? data) {
  if (data == null) return 'null';
  final keys = data.keys.map((k) => k.toString()).take(12).join(',');
  final list = data['list'];
  final listLen = list is List ? list.length : -1;
  return 'keys=[$keys] listLen=$listLen';
}

class _PushResolveSheet extends StatefulWidget {
  const _PushResolveSheet({
    required this.store,
    required this.shareUrl,
    required this.pan,
    required this.candidates,
    required this.title,
    this.password = '',
  });

  final Store store;
  final String shareUrl;
  final PanKind pan;
  final List<Site> candidates;
  final String title;

  /// 分享提取码（fm.pan.play 独立字段带来）；随 detail
  /// body 的 `pwd` 字段发给各站蜘蛛，见 node_cat_client。
  final String password;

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
    final failures = <_PushFailure>[];
    for (final site in widget.candidates) {
      if (!mounted || gen != _generation) return;
      setState(() => _status = '正在用「${site.displayName}」解析${widget.pan.label}…');
      try {
        // R65 P0：不用 fetchDetailInfo，改取原始 detail 再解析，
        // 以便 episodes==0 时记原始 JSON 形态（_rawDetailShape）；
        // 网络调用仍只有一次，行为与 fetchDetailInfo 相同。
        final data = await client.detail(site, widget.shareUrl,
            timeout: const Duration(seconds: 20),
            password: widget.password);
        final info =
            data == null ? null : NodeCatClient.parseDetailInfo(data);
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
                  name: card.fileName.isEmpty ? card.name : card.fileName,
                  // R70：文件列表带大小（蜘蛛给 "[大小]" 前缀时才有，
                  // 无则为空，见 ResourceCard.size）。
                  size: card.size));
            }
          }
        }
        AppLogger.instance.info(
          'push detail[stage=push-detail] site=${site.key} '
          'lines=${info?.lines.length ?? 0} episodes=${episodes.length}'
          '${episodes.isEmpty ? ' rawShape=${_rawDetailShape(data)}' : ''}',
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
        failures.add(_PushFailure(site.displayName,
            _PushFailKind.unsupported, '未返回文件列表'));
      } catch (e) {
        if (!mounted || gen != _generation) return;
        // R65 P0：失败行改记 e.toString()——HttpFailure.message
        // 含状态码与蜘蛛错误摘要（NodeCatClient 已脱敏截断），
        // 是区分登录态/路由失配/分享失效的唯一钥匙；此前只记
        // runtimeType，三个站的失败看起来完全一样。
        // 日志绝不记完整分享链接/提取码（本行只记站 key）。
        AppLogger.instance.warn(
          'push detail 失败[stage=push-detail] site=${site.key} '
          'error=$e',
          screen: '播放',
          operation: 'push',
        );
        final kind = _classifyPushError(e);
        failures.add(_PushFailure(
            site.displayName, kind, _shortForKind(kind, e)));
      }
    }

    // detail 全空时的兜底：个别蜘蛛不实现 detail(分享链接)，
    // 但 play(flag='', id=分享链接) 能直接出直链。只试首选站，
    // 有界一次，不连环敲站。
    // R65 P3：兜底结果进最终文案（此前失败只记日志，用户
    // 看不到它试过/为什么失败）。
    String? fallbackFailure;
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
        fallbackFailure = '未返回可播放直链';
      } catch (e) {
        AppLogger.instance.warn(
          'push play 兜底失败[stage=push-play] site=${site.key} '
          'error=$e',
          screen: '播放',
          operation: 'push',
        );
        final kind = _classifyPushError(e);
        fallbackFailure = _shortForKind(kind, e);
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
      _failure = _failureMessage(failures, fallbackFailure);
    });
  }

  /// R65 P3：按分流组装最终失败文案——逐站短原因 + 全部
  /// 同一种原因时按该原因给下一步操作；原因混杂或拿不准时
  /// 走通用文案。绝不把 HttpFailure 原文/异常类型名甩给用户。
  String _failureMessage(
      List<_PushFailure> failures, String? fallbackFailure) {
    if (failures.isEmpty) {
      return '暂不支持该网盘解析：未试任何站点。'
          '可复制链接到其他应用打开。';
    }
    final tried =
        failures.map((f) => '${f.siteName}：${f.short}').join('；');
    var msg = '暂不支持该网盘解析：已试 $tried。';
    if (fallbackFailure != null) msg += '直接解析也失败（$fallbackFailure）。';
    // R70：无提取码单独点名——日志实证：无提取码分享
    // nodejs_push 回 0 集、mypan 报「不支持的我的盘」；文案把
    // 「分享未带提取码」与「蜘蛛不支持」两条事实都写出来，不
    // 再笼统报错。不断言无提取码就是 0 集的原因（蜘蛛侧限制
    // 也可能单独导致 0 集），只陈述事实 + 下一步。
    if (widget.password.isEmpty) {
      msg += '该分享未带提取码。';
    }
    final kinds = <_PushFailKind>{};
    for (final f in failures) kinds.add(f.kind);
    if (kinds.length == 1) {
      msg += _nextStepFor(kinds.single, widget.pan);
    } else {
      msg += '常见原因：该网盘未在配置中心登录、分享已失效/需提取码、'
          '或当前源的网盘站不支持${widget.pan.label}。可复制链接到其他应用打开。';
    }
    return msg;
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
      // R65 P0：失败行改记 e.toString()（含状态码与蜘蛛摘要）；
      // 用户文案改按分流给短原因 + 下一步，不甩异常类型名。
      AppLogger.instance.warn(
        'push play 失败[stage=push-play] site=${episode.site.key} '
        'error=$e',
        screen: '播放',
        operation: 'push',
      );
      final kind = _classifyPushError(e);
      final short = _shortForKind(kind, e);
      setState(() {
        _loading = false;
        _resolvingEpisode = false;
        if (_episodes.isEmpty) {
          _failure = '网盘解析失败（$short）。${_nextStepFor(kind, widget.pan)}';
        } else {
          _status = '解析直链失败（$short），可换一个文件或复制链接';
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
                      // R70：有大小时副标题「大小 · 线路」（如「11.7GB ·
                      // 夸克极速」），无大小时只画线路，不画占位。
                      subtitle: Text(
                        episode.size.isEmpty
                            ? episode.flag
                            : '${episode.size} · ${episode.flag}',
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
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // R71：解析失败时给「去配置中心登录网盘」直达按钮
                    // （配置中心 → 网盘登录页），不再只有复制链接。
                    if (_failure != null) ...[
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: AppTheme.pink,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () {
                          AppLogger.instance.info(
                            'push 失败去配置中心[stage=push-config-center] '
                            'pan=${widget.pan.type}',
                            screen: '播放',
                            operation: 'push',
                          );
                          final navigator = Navigator.of(context);
                          navigator.pop();
                          Navigator.of(navigator.context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => ConfigCenterPage(
                                store: widget.store,
                                initialTab: 0,
                              ),
                            ),
                          );
                        },
                        icon: const Icon(Icons.settings_rounded, size: 18),
                        label: Text('去配置中心登录${widget.pan.label}'),
                      ),
                      const SizedBox(height: 8),
                    ],
                    OutlinedButton.icon(
                      onPressed: () {
                        unawaited(Clipboard.setData(
                            ClipboardData(text: widget.shareUrl)));
                        showAppToast(context, '分享链接已复制');
                      },
                      icon: const Icon(Icons.copy, size: 16),
                      label: const Text('复制分享链接'),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
