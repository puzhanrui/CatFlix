import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/app_toast.dart';
import '../../core/models/site.dart';
import '../../core/logging/app_logger.dart';
import '../../engine/runtime.dart';
import '../../engine/source_probe.dart';
import '../../widgets/theme.dart';
import '../music/music_keepalive.dart';
import 'config_page.dart';
import 'qr_code.dart';

/// R77：配置二维码页（平台表「配置中心」/ 配置站点击先到这里，
/// 对标 biecuile 帧：顶部大二维码 + 通用配置 + 局域网地址，
/// 下方通用配置 / 弹幕服务 / Apple Music 三卡片，点卡片弹底单）。
///
/// 红线（R72 教训 + 用户 2026-12-12 强调）：卡片名称、地址、
/// 二维码内容以源自身下发为准，App 只读取呈现、点击跳转，
/// 不自己拼造、不写死任何源的端口/路径。发现顺序：
/// 1. 源 /config JSON：卡片形态列表（name/title + url/link/
///    homeUrl）、danmu/music/config 类字段、music 桶与各站点
///    homeUrl/api/ext 里的地址——源给了就用源地址生成二维码。
///    R80：type=7 网页源的入口字段是 homeUrl（UZN 规范），
///    按站名/kind 定类纳入，不看值里有没有 music 字样；
///    api=/spider/webpage/7/<id> 是 POST 派发前缀，GET 它
///    派生候选全 404 是预期，旧派生探活已删；
/// 2. 源配置页 HTML（detectConfigPath 命中的 /website 或 /）
///    及其同源脚本包：全量抽路径引用后按模块段/相邻 title
///    分类，候选经差分探活（对照必然不存在路径 + 配置页
///    指纹）才出卡，无证据不出卡；
/// 3. 仍无「通用配置」地址时才降级定位源自带配置页本身：
///    端口 = SourceManager.activePort（源 /load 上报的实际
///    端口，帧里 2333/2335 两会话不一致正是动态端口）、
///    路径 = detectConfigPath 实测命中的路径、主机 = 本机
///    局域网 IP——这只是定位源那一页，不造内容；
/// 4. 弹幕 / Apple Music 源没下发就不画卡片、不拼地址，
///    页脚如实注明已查入口；发现过程全程 stage 日志留证
///    （只记 host:port/path，不记 query/凭据），供真机日志
///    核对源到底下发了什么。
///
/// 地址形态：源给的地址主机是回环/未指定时，二维码版换成本机
/// 局域网 IP（同 Wi-Fi 扫码可达）、应用内打开版用 127.0.0.1
/// （不依赖 Wi-Fi）；源给的已是局域网/外网地址则原样使用。
/// 取不到局域网 IP 时不画码，只给应用内打开 / 复制 127 地址
/// 并说明——绝不给假码。
class ConfigQrPage extends StatefulWidget {
  const ConfigQrPage({super.key});

  @override
  State<ConfigQrPage> createState() => _ConfigQrPageState();
}

/// 一张卡片：名称与地址来自源下发（[origin] 记录出处供日志）。
class _QrCard {
  const _QrCard({
    required this.name,
    required this.qrUrl,
    required this.localUrl,
    required this.origin,
  });

  final String name;

  /// 二维码/复制/浏览器用地址（局域网形态）；无局域网 IP 且
  /// 源地址为回环时为 null（不画码，诚实降级）。
  final String? qrUrl;

  /// 应用内打开用地址（本机服务为 127.0.0.1 形态）。
  final String localUrl;

  /// 出处：config-field / config-cards / website-html /
  /// website-js / site-ext / fallback-config-page。
  final String origin;

  /// 日志用 host:port/path（不含 query，防凭据进日志）。
  String get logAddr {
    final uri = Uri.tryParse(qrUrl ?? localUrl);
    if (uri == null) return '(unparsed)';
    // R78：日志只记 host 形态（loopback/lan/public）+端口+路径，
    // 不记用户局域网 IP（日志要发出来看）。
    final host = uri.host;
    final form = (host == '127.0.0.1' || host == 'localhost')
        ? 'loopback'
        : (host.startsWith('192.168.') ||
                host.startsWith('10.') ||
                RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(host))
            ? 'lan'
            : 'public';
    return '$form:${uri.port}${uri.path}';
  }
}

class _ConfigQrPageState extends State<ConfigQrPage> {
  static const MethodChannel _openUrlChannel =
      MethodChannel('catflix/open_url');

  bool _loading = true;
  String? _error;
  List<_QrCard> _cards = const <_QrCard>[];
  List<String> _missing = const <String>[];
  String _sourceName = '';
  int _port = 0;
  String? _lanIp;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _log(String message) => AppLogger.instance.info(
        message,
        screen: '配置',
        operation: 'config-qr',
      );

  Future<void> _load() async {
    // R78：整链兜底——heal/枚举/发现任一环节抛错都进失败态
    // （重试 + 直达源自带配置页），绝不留空白或无限转圈。
    try {
      await _loadInner();
    } catch (e) {
      _log('[stage=config-qr-error] type=${e.runtimeType}');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取源下发地址失败，可重试或直接打开源自带配置页';
      });
    }
  }

  Future<void> _loadInner() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    _sourceName = AppRuntime.instance.store.activeSourceName;
    _port = AppRuntime.instance.manager.activePort;
    _log('[stage=config-qr-open] source=$_sourceName port=$_port');
    if (_port <= 0) {
      setState(() {
        _loading = false;
        _error = '源引擎未就绪，请先添加并切换订阅';
      });
      return;
    }
    // 与 ConfigPage 同款自愈护栏：仅当前源就是 manager 的 JS
    // 源时才 heal，避免 PY 源为当前源时翻回旧 JS 源。
    if (AppRuntime.instance.store.activeSourceId ==
        AppRuntime.instance.manager.activeId) {
      await AppRuntime.instance.manager
          .healActiveWorker(reason: 'config-qr-page');
      if (!mounted) return;
      _port = AppRuntime.instance.manager.activePort;
    }
    _lanIp = await _lanIpv4();
    if (!mounted) return;
    _log('[stage=config-qr-lan] lan=${_lanIp == null ? 'none' : 'present'} port=$_port');

    final discovery = _SourceDiscovery(
        port: _port,
        lanIp: _lanIp,
        sites: AppRuntime.instance.store.sites,
      );
    final result = await discovery.run();
    if (!mounted) return;
    _log('[stage=config-qr-cards] source=$_sourceName '
        'cards=${result.cards.map((c) => '${c.name}@${c.logAddr} via ${c.origin}').join(' | ')} '
        'missing=${result.missing.join(',')}');
    setState(() {
      _loading = false;
      _cards = result.cards;
      // R78：成功态渲染留证，下一轮日志可区分「卡算出」与
      // 「卡画出」（R77 卡算出但 QR build 抛错整页灰白）。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _log('[stage=config-qr-render] cards=${_cards.length} '
              'missing=${_missing.join(',')}');
        }
      });
      _missing = result.missing;
      if (_cards.isEmpty) {
        _error = '源未下发可用的配置地址（已查 /config 与源配置页），'
            '可直接打开源自带配置页';
      }
    });
  }

  /// 本机局域网 IPv4：NetworkInterface 枚举非回环地址，优先
  /// en0 与私网段，排除链路本地与 198.18/15 基准段（代理
  /// TUN 的 fake-ip 接口，日志里出现过，不能当局域网地址）。
  Future<String?> _lanIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final candidates = <({int score, String ip})>[];
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          final parts = ip.split('.').map(int.tryParse).toList();
          if (parts.length != 4 || parts.any((p) => p == null)) continue;
          final a = parts[0]!, b = parts[1]!;
          if (a == 127 || a == 169 && b == 254) continue; // 回环/链路本地
          if (a == 198 && (b == 18 || b == 19)) continue; // 基准段/TUN
          var score = 0;
          if (a == 192 && b == 168) score += 40;
          if (a == 10) score += 30;
          if (a == 172 && b >= 16 && b <= 31) score += 20;
          if (iface.name == 'en0') score += 10;
          candidates.add((score: score, ip: ip));
        }
      }
      candidates.sort((x, y) => y.score.compareTo(x.score));
      return candidates.isEmpty ? null : candidates.first.ip;
    } catch (e) {
      _log('[stage=config-qr-lan] enumerate failed type=${e.runtimeType}');
      return null;
    }
  }

  _QrCard? get _topCard {
    for (final card in _cards) {
      if (card.name.contains('通用配置') || card.name.contains('配置')) {
        return card;
      }
    }
    return _cards.isEmpty ? null : _cards.first;
  }

  /// R81：音乐/有声类卡片（Apple Music / Audio Book 等，
  /// 卡名源下发、只按名判定）走保活单例，与平台表网页站
  /// 同一 WebView：返回不停播、迷你条回页。配置/弹幕卡
  /// 不是播放页，仍走 ConfigPage 路由（pop 即销毁无碍）。
  static bool _isKeepAliveCard(_QrCard card) {
    final name = card.name.toLowerCase();
    return name.contains('music') ||
        name.contains('audio') ||
        name.contains('音乐') ||
        name.contains('有声');
  }

  void _openInApp(_QrCard card) {
    _log('[stage=config-qr-open-app] card=${card.name} addr=${card.logAddr}');
    // 通用配置走既有 ConfigPage 全流程（heal + 路径探测 +
    // 失败态）；其余卡片直达源下发的地址。
    final isGeneral = identical(card, _topCard) &&
        card.origin == 'fallback-config-page';
    if (!isGeneral && _isKeepAliveCard(card)) {
      // 保活层挂在 MainShell（本页路由之下），先打开保活页
      // 再退回 shell 呈现；siteKey 无站点身份传空，同一页
      // 按 URL 复用（平台表先开过则不重载、播放不断）。
      MusicKeepAlive.instance.open(
        title: card.name,
        url: card.localUrl,
        siteKey: '',
        sourceId: AppRuntime.instance.store.activeSourceId,
      );
      Navigator.of(context).pop();
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => isGeneral
          ? const ConfigPage()
          : ConfigPage(initialUrl: card.localUrl, title: card.name),
    ));
  }

  Future<void> _openInBrowser(_QrCard card) async {
    final url = card.qrUrl ?? card.localUrl;
    _log('[stage=config-qr-open-browser] card=${card.name} '
        'addr=${card.logAddr}');
    var opened = false;
    try {
      opened = await _openUrlChannel
              .invokeMethod<bool>('openUrl', <String, String>{'url': url}) ??
          false;
    } catch (_) {
      opened = false;
    }
    if (!mounted) return;
    if (!opened) {
      // 原生通道未接通/系统拒绝：复制地址降级，不假装已打开
      // （帧里 biecuile 同款提示「无法打开浏览器…」）。
      await Clipboard.setData(ClipboardData(text: url));
      if (!mounted) return;
      showAppToast(context, '无法打开浏览器，地址已复制，请粘贴到浏览器打开',
          isError: true);
    }
  }

  Future<void> _copyAddress(_QrCard card) async {
    final url = card.qrUrl ?? card.localUrl;
    await Clipboard.setData(ClipboardData(text: url));
    _log('[stage=config-qr-copy] card=${card.name} addr=${card.logAddr}');
    if (!mounted) return;
    showAppToast(context, '地址已复制');
  }

  void _showCardSheet(_QrCard card) {
    _log('[stage=config-qr-sheet] card=${card.name} addr=${card.logAddr}');
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      // R87：底单底随主题（深黑同历史/浅 F7）；白卡保留见下。
      backgroundColor: context.pageBg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetCtx) {
        final address = card.qrUrl ?? card.localUrl;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // R79 形态对齐 biecuile 底单帧：顶部抓手条、
                // 标题左 + 深灰圆底关闭 X 右。
                Center(
                  child: Container(
                    width: 36,
                    height: 5,
                    decoration: BoxDecoration(
                      color: sheetCtx.text1.withValues(alpha: 0.24),
                      borderRadius: BorderRadius.circular(2.5),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        card.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: sheetCtx.text1,
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: () => Navigator.pop(sheetCtx),
                      child: Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          // 深色保历史 2C2C2E 零回退，浅色用 chip 面。
                          color: sheetCtx.isDark
                              ? const Color(0xFF2C2C2E)
                              : sheetCtx.chip,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(Icons.close,
                            size: 16, color: sheetCtx.text2),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                // 白卡 150 见方圆角 16，内含码 116（含静区，
                // 模块本体约 91~95）居中；旧版 144 方码无外卡。
                // R87：白卡与码本身两档主题都保持白底黑码
                // （扫码对比/静区需要），只卡外随主题。
                Center(
                  child: Container(
                    width: 150,
                    height: 150,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    alignment: Alignment.center,
                    child: _qrOrPlaceholder(sheetCtx, card, 116),
                  ),
                ),
                const SizedBox(height: 12),
                SelectableText(
                  address,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: sheetCtx.text2),
                ),
                const SizedBox(height: 6),
                Text(
                  card.qrUrl != null
                      ? '同一 Wi-Fi 下的设备扫码即可打开（配置网盘账号、Cookie 等）'
                      : '未获取到局域网地址，扫码不可用；可在应用里打开，'
                          '或复制本机地址使用',
                  textAlign: TextAlign.center,
                  style:
                      TextStyle(fontSize: 12, color: sheetCtx.text3),
                ),
                const SizedBox(height: 18),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppTheme.pink,
                    foregroundColor: Colors.white,
                    minimumSize: const Size.fromHeight(46),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: () {
                    Navigator.pop(sheetCtx);
                    _openInApp(card);
                  },
                  child: const Text(
                    '在应用里打开',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(height: 10),
                _sheetSecondaryButton(
                  sheetCtx,
                  '用浏览器打开',
                  () {
                    Navigator.pop(sheetCtx);
                    _openInBrowser(card);
                  },
                ),
                const SizedBox(height: 10),
                _sheetSecondaryButton(
                  sheetCtx,
                  '复制地址',
                  () {
                    Navigator.pop(sheetCtx);
                    _copyAddress(card);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _sheetSecondaryButton(
      BuildContext context, String label, VoidCallback onPressed) {
    return FilledButton(
      style: FilledButton.styleFrom(
        // 深色保历史深粉底零回退；浅色改浅粉底，粉字可读。
        backgroundColor: context.isDark
            ? const Color(0xFF33101F)
            : const Color(0xFFFFE3EE),
        foregroundColor: AppTheme.pink,
        minimumSize: const Size.fromHeight(46),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
        ),
      ),
      onPressed: onPressed,
      child: Text(
        label,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
    );
  }

  /// 有局域网地址才画真码；没有就占位说明，绝不画假码。
  Widget _qrOrPlaceholder(BuildContext context, _QrCard card, double size) {
    final url = card.qrUrl;
    if (url == null) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          // 无码占位面随主题（深 surface 同历史 1C1C22）。
          color: context.surface,
          borderRadius: BorderRadius.circular(size * 0.06),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.wifi_off, size: size * 0.28, color: context.text3),
            const SizedBox(height: 8),
            Text(
              '未获取到局域网地址',
              style: TextStyle(fontSize: 12, color: context.text3),
            ),
          ],
        ),
      );
    }
    return QrCodeView(data: url, size: size);
  }

  @override
  Widget build(BuildContext context) {
    final top = _topCard;
    return Scaffold(
      backgroundColor: context.pageBg,
      appBar: AppBar(
        backgroundColor: context.pageBg,
        foregroundColor: context.text1,
        title: const Text('配置中心'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '重新读取源下发地址',
            onPressed: _loading ? null : _load,
          ),
        ],
      ),
      body: _loading
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 12),
                  Text('正在读取源下发的配置地址…',
                      style: TextStyle(color: context.text2)),
                ],
              ),
            )
          : _error != null && _cards.isEmpty
              ? _errorBody(context)
              : ListView(
                  // R79 形态对齐（biecuile IMG_3853 量测，414pt）：
                  // 独立页保留大码 + 标题 + 地址结构（不做首页
                  // 轮播渐隐改造）——大码封顶 220、标题 28 粗体
                  // 居中、地址 20 粗体左对齐可换行；下方高白卡
                  // 横滑（见 _cardTile），左对齐起始、第三张露
                  // 出边缘提示可滑。横向内边距由各区块自带
                  // （20），横滑行才能贴右缘露出下一张。
                  padding: const EdgeInsets.fromLTRB(0, 10, 0, 24),
                  children: [
                    if (top != null) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Center(
                              child: _qrOrPlaceholder(
                                context,
                                top,
                                (MediaQuery.sizeOf(context).width * 0.54)
                                    .clamp(188.0, 220.0)
                                    .toDouble(),
                              ),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              top.name,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 28,
                                fontWeight: FontWeight.w700,
                                color: context.text1,
                              ),
                            ),
                            const SizedBox(height: 14),
                            SelectableText(
                              top.qrUrl ?? top.localUrl,
                              textAlign: TextAlign.left,
                              style: TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.w700,
                                height: 1.3,
                                color: context.text1,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              top.qrUrl != null
                                  ? '同一 Wi-Fi 下的设备扫码即可打开'
                                  : '未获取到局域网地址，扫码不可用，可点下方卡片在应用里打开',
                              textAlign: TextAlign.left,
                              style: TextStyle(
                                  fontSize: 12, color: context.text3),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),
                    ],
                    // 高白卡横滑：卡 130 宽 + 间距 12，左内边距
                    // 20 起排；414 宽第三张露出约 110、375 宽
                    // 露出约 71，均提示可滑且不溢出。两卡时同
                    // 尺寸左排不放大；源多给卡片继续横滑。
                    SizedBox(
                      // 卡 190 + 间距 8 + 卡名行高约 20，留 6 余量
                      // 防字体行高差异溢出。
                      height: 224,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        itemCount: _cards.length,
                        separatorBuilder: (_, __) =>
                            const SizedBox(width: 12),
                        itemBuilder: (ctx, index) => _cardTile(ctx, _cards[index]),
                      ),
                    ),
                    if (_missing.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Text(
                          '源未下发：${_missing.join('、')}'
                          '（已查源 /config 与配置页，未下发的项不拼地址）',
                          textAlign: TextAlign.left,
                          style: TextStyle(
                              fontSize: 11, color: context.text3),
                        ),
                      ),
                    ],
                  ],
                ),
    );
  }

  /// 高白卡：130×190、圆角 16，QR 本体约 96 在卡内垂直
  /// 居中偏上（QrCodeView 122 含 4 模块静区，模块本体
  /// 约 96；顶距 30 使本体上边距约 43、下边距约 51）；
  /// 卡名 14 在卡下方左对齐。无局域网地址时白卡内灰字
  /// 占位说明，不画假码。R87：高白卡面两档都保留白底
  /// （码的静区/扫码对比，卡内占位灰字亦按白底配），
  /// 卡名在卡外随主题。
  Widget _cardTile(BuildContext context, _QrCard card) {
    return GestureDetector(
      onTap: () => _showCardSheet(card),
      child: SizedBox(
        width: 130,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 130,
              height: 190,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 30, 4, 0),
                child: _cardQr(card),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              card.name,
              textAlign: TextAlign.left,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, color: context.text1),
            ),
          ],
        ),
      ),
    );
  }

  Widget _cardQr(_QrCard card) {
    final url = card.qrUrl;
    if (url == null) {
      return const SizedBox(
        width: 122,
        height: 122,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.wifi_off, size: 34, color: Colors.black26),
            SizedBox(height: 8),
            Text(
              '未获取到局域网地址',
              style: TextStyle(fontSize: 12, color: Colors.black45),
            ),
          ],
        ),
      );
    }
    return QrCodeView(data: url, size: 122);
  }

  Widget _errorBody(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, size: 48, color: Colors.orange),
            const SizedBox(height: 12),
            Text(
              _error ?? '配置地址不可用',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: context.text2),
            ),
            const SizedBox(height: 8),
            Text(
              '当前源：${_sourceName.isEmpty ? '未知' : _sourceName} · 端口：$_port',
              style: TextStyle(fontSize: 12, color: context.text3),
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _load, child: const Text('重试')),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const ConfigPage()),
              ),
              child: const Text('直接打开源自带配置页'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 源下发地址发现：只读源的 /config 与配置页，不拼造。
class _SourceDiscovery {
  _SourceDiscovery({required this.port, required this.lanIp, this.sites = const <Site>[]});

  final int port;
  final String? lanIp;

  /// R78：当前源站点池（源下发，含 Apple Music 网页站）。
  final List<Site> sites;

  void _log(String message) => AppLogger.instance.info(
        message,
        screen: '配置',
        operation: 'config-qr',
      );

  Future<({List<_QrCard> cards, List<String> missing})> run() async {
    // 1) /config：卡片列表 / danmu·music·config 字段 / 站点 homeUrl·ext。
    final fromConfig = await _fromConfig();
    // 1b) 站点池身份关联扫描（kind 定类 + 该站 homeUrl/ext/api）。
    final fromSites = await _fromSites();
    // 2) 配置页 HTML + 同源脚本：全收集路径引用后分类+差分探活。
    final fromWebsite = await _fromWebsite();
    // 3) 合并：config 优先，website 补缺；通用配置仍缺时
    //    降级定位源自带配置页（activePort + 实测路径）。
    final byKind = <String, _QrCard>{};
    for (final entry in fromWebsite.entries) {
      byKind[entry.key] = entry.value;
    }
    for (final entry in fromConfig.entries) {
      byKind[entry.key] = entry.value;
    }
    for (final entry in fromSites.entries) {
      byKind.putIfAbsent(entry.key, () => entry.value);
    }
    // 1c) R80：音乐卡仍缺时，POST type=7 音乐站 api/home
    // {filter:true} 看响应有没有 url/homeUrl 字段；再对源
    // 声明的 api 原样 GET 差分一探。旧 /spider/webpage 派生
    // 候选（去段/补 index.html/换形态共 9 个）已删——R79
    // 真机全 404 json，定性为 POST 派发前缀无 GET 路由，
    // 再探只是刷日志。
    if (!byKind.containsKey('music')) {
      final probed = await _probeMusicSiteDeclared();
      if (probed != null) byKind['music'] = probed;
    }
    if (!byKind.containsKey('general')) {
      final probe = await _probeConfigPath();
      _log('[stage=config-qr-fallback] detectConfigPath '
          'found=${probe.path ?? 'none'} tried=${probe.summary}');
      if (probe.found) {
        byKind['general'] = _makeCard(
          name: '通用配置',
          rawUrl: probe.path!,
          origin: 'fallback-config-page',
        );
      }
    }
    final cards = <_QrCard>[
      if (byKind['general'] != null) byKind['general']!,
      if (byKind['danmu'] != null) byKind['danmu']!,
      if (byKind['music'] != null) byKind['music']!,
      // 源卡片列表里超出三类的项原样保留（名称/地址都是源的）。
      for (final entry in byKind.entries)
        if (!const <String>{'general', 'danmu', 'music'}.contains(entry.key))
          entry.value,
    ];
    final missing = <String>[
      if (!byKind.containsKey('danmu')) '弹幕服务',
      if (!byKind.containsKey('music')) 'Apple Music',
    ];
    return (cards: cards, missing: missing);
  }

  /// 把源给的地址（绝对 URL 或站内路径）做成卡片：回环主机
  /// 的二维码版换局域网 IP、应用内版用 127；源给的局域网/
  /// 外网地址原样。返回 null = 不是可用 http(s) 地址。
  _QrCard? _tryMakeCard({
    required String name,
    required String rawUrl,
    required String origin,
  }) {
    final raw = rawUrl.trim();
    if (raw.isEmpty) return null;
    Uri? uri;
    if (raw.startsWith('/')) {
      uri = Uri.parse('http://127.0.0.1:$port$raw');
    } else {
      uri = Uri.tryParse(raw);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        return null;
      }
    }
    final host = uri.host.toLowerCase();
    final isLoopback =
        host == '127.0.0.1' || host == 'localhost' || host == '0.0.0.0';
    final String localUrl;
    final String? qrUrl;
    if (isLoopback) {
      localUrl = uri.replace(host: '127.0.0.1').toString();
      qrUrl = lanIp == null ? null : uri.replace(host: lanIp).toString();
    } else {
      // 源给的已是局域网/外网地址：原样用，不换主机。
      localUrl = uri.toString();
      qrUrl = uri.toString();
    }
    return _QrCard(
        name: name, qrUrl: qrUrl, localUrl: localUrl, origin: origin);
  }

  _QrCard _makeCard({
    required String name,
    required String rawUrl,
    required String origin,
  }) =>
      _tryMakeCard(name: name, rawUrl: rawUrl, origin: origin)!;

  /// R80：源声明入口（homeUrl / POST home 返回的 url）的
  /// 相对形态按源服务根解析：/x 原样、x/y → /x/y、./x → /x、
  /// #/route → /#/route（相对根的 hash 路由）；绝对 URL 原样。
  String _normalizeDeclared(String raw) {
    var v = raw.trim().replaceAll(r'\/', '/');
    if (v.startsWith('http://') || v.startsWith('https://')) return v;
    if (v.startsWith('/')) return v;
    if (v.startsWith('./')) v = v.substring(2);
    return '/$v';
  }

  /// R80：homeUrl 形态日志串（存在性+相对/绝对/hash+段数+
  /// 是否同端口），不记原文（可能带 id/token）。
  String _declaredForm(String raw) {
    final v = raw.trim();
    if (v.isEmpty) return 'homeUrl=absent';
    if (v.startsWith('http://') || v.startsWith('https://')) {
      final uri = Uri.tryParse(v);
      final segs =
          uri?.path.split('/').where((s) => s.isNotEmpty).length ?? 0;
      final samePort = uri != null && uri.hasPort && uri.port == port;
      final loopback = uri != null &&
          (uri.host == '127.0.0.1' || uri.host == 'localhost');
      return 'homeUrl=present form=absolute segs=$segs '
          'samePort=$samePort loopback=$loopback';
    }
    final form = v.startsWith('#')
        ? 'hash'
        : v.startsWith('/')
            ? 'relative'
            : 'relative-noslash';
    final segs = v.split('/').where((s) => s.isNotEmpty).length;
    return 'homeUrl=present form=$form segs=$segs samePort=true';
  }

  /// 分类：按字段路径/名称/地址内容判定属于哪张卡。
  /// 返回 'general' | 'danmu' | 'music' | null（无法判定不猜）。
  String? _classify(String context, String value) {
    final ctx = context.toLowerCase();
    final val = value.toLowerCase();
    bool has(List<String> words) =>
        words.any((w) => ctx.contains(w) || val.contains(w));
    if (has(const <String>['danmu', 'dandan', '弹幕'])) return 'danmu';
    if (has(const <String>['apple music', 'applemusic', 'music', '音乐'])) {
      return 'music';
    }
    if (has(const <String>[
      '通用配置',
      '配置中心',
      'website',
      'configurl',
      'config_url',
      'configpage',
    ])) {
      return 'general';
    }
    return null;
  }

  String _defaultName(String kind) => switch (kind) {
        'danmu' => '弹幕服务',
        'music' => 'Apple Music',
        _ => '通用配置',
      };

  /// R80：声明入口出卡前校验。外部 https 地址源已声明、
  /// 直用（探活可能被对方站点策略挡，挡了不等于入口假）；
  /// 本机/相对形态（拼 activePort 后）差分探活通过才出卡
  /// ——本地 HTML 型 homeUrl 形如 /spider/webpage/7/<id>/web，
  /// 缺 /web 后缀的形态探活自然拒绝，不出假卡。
  Future<_QrCard?> _validatedDeclaredCard({
    required String name,
    required String rawUrl,
    required String origin,
  }) async {
    final uri = rawUrl.startsWith('/')
        ? Uri.tryParse('http://127.0.0.1:$port$rawUrl')
        : Uri.tryParse(rawUrl);
    if (uri == null) return null;
    final host = uri.host.toLowerCase();
    final isLocal = host == '127.0.0.1' || host == 'localhost';
    if (!isLocal) {
      return _tryMakeCard(name: name, rawUrl: rawUrl, origin: origin);
    }
    // hash 路由与同文档，服务器指纹必然相同，按声明出卡。
    if (rawUrl.contains('#/')) {
      return _tryMakeCard(name: name, rawUrl: rawUrl, origin: origin);
    }
    final result =
        await _probeCandidate(uri, declared: true, evidence: origin);
    if (!result.ok) return null;
    return _tryMakeCard(
      name: name,
      rawUrl: result.resolvedUrl ?? rawUrl,
      origin: origin,
    );
  }

  /// 读源 /config 并递归扫描。日志记录逐桶 keys（含 video
  /// 非 sites 键、color）与命中字段路径，真机一跑就知道
  /// 源下发了什么、homeUrl 到底有没有下发。
  Future<Map<String, _QrCard>> _fromConfig() async {
    final out = <String, _QrCard>{};
    final body = await _getText(
      Uri.parse('http://127.0.0.1:$port/config'),
      maxBytes: 2 * 1024 * 1024,
    );
    if (body == null) {
      _log('[stage=config-qr-config] /config unreadable port=$port');
      return out;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      _log('[stage=config-qr-config] /config not-json bytes=${body.length}');
      return out;
    }
    if (decoded is Map) {
      _log('[stage=config-qr-config] topKeys='
          '${decoded.keys.map((k) => k.toString()).join(',')}');
      // R80：逐桶 keys 全记（video 的非 sites 键如
      // danmuSearchUrl/homePageUrl、color 数组长度都在内），
      // 不再只看 music/read/comic/pan 四桶。
      var type7Logged = 0;
      decoded.forEach((bucketKey, value) {
        final bucket = bucketKey.toString();
        if (value is Map) {
          final bucketSites = value['sites'];
          _log('[stage=config-qr-bucket] bucket=$bucket '
              'keys=${value.keys.map((k) => k.toString()).join(',')} '
              'sites=${bucketSites is List ? bucketSites.length : 'none'}');
          if (bucketSites is List) {
            for (final site in bucketSites) {
              if (site is! Map) continue;
              final api = site['api']?.toString() ?? '';
              final isType7 = site['type']?.toString() == '7' ||
                  api.contains('/webpage/');
              // type=7 站字段键名清单：homeUrl 有没有下发
              // 一眼可见（只记键名与形态，不记值）。
              if (isType7 && type7Logged < 8) {
                type7Logged++;
                _log('[stage=config-qr-bucket] type7Site bucket=$bucket '
                    'name=${site['name']} type=${site['type']} '
                    'keys=${site.keys.map((k) => k.toString()).join(',')} '
                    '${_declaredForm(site['homeUrl']?.toString() ?? '')}');
              }
              if (bucket == 'music') {
                final ext = site['ext'];
                _log('[stage=config-qr-bucket] musicSite '
                    'name=${site['name']} type=${site['type']} '
                    'keys=${site.keys.map((k) => k.toString()).join(',')} '
                    'apiKind=${api.contains('/spider/') ? 'spider' : (api.startsWith('http') ? 'url' : 'other')} '
                    'extKind=${ext is Map ? 'map:${ext.keys.map((k) => k.toString()).join(',')}' : ext.runtimeType} '
                    '${_declaredForm(site['homeUrl']?.toString() ?? '')}');
              }
            }
          }
        } else if (value is List) {
          _log('[stage=config-qr-bucket] bucket=$bucket '
              'kind=list len=${value.length}');
        } else if (value != null) {
          _log('[stage=config-qr-bucket] bucket=$bucket '
              'kind=${value.runtimeType}');
        }
      });
    }
    final hits = <String>[];
    // R80：homeUrl 候选先收集，walk 后差分校验再出卡
    // （本地形态），校验通过优先于 ext 命中。
    final pendingHome =
        <({String kind, String name, String url, String fieldPath})>[];
    void consider(String kind, String name, String rawUrl, String origin,
        String fieldPath) {
      if (out.containsKey(kind)) return;
      // 蜘蛛端点（/spider/...）是 POST 派发接口，不是可扫码
      // 打开的服务页，不当卡片地址。homeUrl 声明入口不走
      // 这里（pendingHome 差分校验后出卡，见下）。
      if (rawUrl.contains('/spider/')) return;
      final card = _tryMakeCard(name: name, rawUrl: rawUrl, origin: origin);
      if (card == null) return;
      out[kind] = card;
      hits.add('$kind<-$fieldPath ${card.logAddr}');
    }

    void walk(Object? node, String path) {
      if (node is Map) {
        // 卡片形态：{name/title/label, url/link/href/address/homeUrl}
        final name = _firstString(node, const ['name', 'title', 'label']);
        final urlEntry = _firstStringEntry(
            node, const ['url', 'link', 'href', 'address', 'homeUrl']);
        if (name != null &&
            urlEntry != null &&
            _looksLikeAddress(urlEntry.value)) {
          if (urlEntry.key == 'homeUrl') {
            // R80：homeUrl 是站点网页入口，只在能按站名/路径
            // 定类时出卡（不进 extra，避免普通 type7 站被
            // 当成配置卡片）；不看值里有没有 music 字样。
            final kind = _classify('$path $name', '');
            if (kind != null &&
                !pendingHome.any((e) => e.kind == kind)) {
              pendingHome.add((
                kind: kind,
                name: name,
                url: _normalizeDeclared(urlEntry.value),
                fieldPath: '$path.homeUrl',
              ));
            }
          } else {
            final kind =
                _classify('$path $name', urlEntry.value) ?? 'extra:$name';
            consider(kind, name, urlEntry.value, 'config-cards', path);
          }
        }
        // 站点形态 {name, api, ext, homeUrl} 按站名/桶路径定类，
        // 再扫该站自己的 homeUrl（优先，源声明入口）/ext/api。
        if (name != null &&
            (node.containsKey('api') ||
                node.containsKey('ext') ||
                node.containsKey('homeUrl'))) {
          final kind = _classify('$path $name', '');
          if (kind != null) {
            final homeUrl = node['homeUrl']?.toString() ?? '';
            if (homeUrl.trim().isNotEmpty &&
                !pendingHome.any((e) => e.kind == kind)) {
              pendingHome.add((
                kind: kind,
                name: name,
                url: _normalizeDeclared(homeUrl),
                fieldPath: '$path.homeUrl',
              ));
            }
            void scanSiteValue(Object? value, String field) {
              if (value is String) {
                for (final candidate in _extractAddresses(value)) {
                  consider(kind, name, candidate, 'site-ext', '$path.$field');
                }
              } else if (value is Map) {
                value.forEach((k, v) => scanSiteValue(v, '$field.$k'));
              } else if (value is List) {
                for (var i = 0; i < value.length; i++) {
                  scanSiteValue(value[i], '$field[$i]');
                }
              }
            }

            scanSiteValue(node['ext'], 'ext');
            scanSiteValue(node['api'], 'api');
          }
        }
        node.forEach((key, value) {
          walk(value, path.isEmpty ? '$key' : '$path.$key');
        });
      } else if (node is List) {
        for (var i = 0; i < node.length; i++) {
          walk(node[i], '$path[$i]');
        }
      } else if (node is String) {
        // 字符串字段：本身是地址，或 ext 类 JSON 串里嵌地址。
        // homeUrl 字段已在站点形态里按定类处理，这里跳过，
        // 防按值内容误定类/蜘蛛否决干扰。
        if (path.endsWith('.homeUrl') || path == 'homeUrl') return;
        for (final candidate in _extractAddresses(node)) {
          final kind = _classify(path, candidate);
          if (kind == null) continue;
          consider(kind, _defaultName(kind), candidate, 'config-field', path);
        }
      }
    }

    walk(decoded, '');
    for (final pending in pendingHome) {
      final card = await _validatedDeclaredCard(
        name: pending.name,
        rawUrl: pending.url,
        origin: 'config-homeurl',
      );
      if (card != null) {
        out[pending.kind] = card;
        hits.add('${pending.kind}<-${pending.fieldPath} ${card.logAddr}');
      }
    }
    _log('[stage=config-qr-config] hits=${hits.isEmpty ? 'none' : hits.join(' | ')}');
    return out;
  }

  String? _firstString(Map<dynamic, dynamic> map, List<String> keys) =>
      _firstStringEntry(map, keys)?.value;

  ({String key, String value})? _firstStringEntry(
      Map<dynamic, dynamic> map, List<String> keys) {
    for (final key in keys) {
      final value = map[key];
      if (value is String && value.trim().isNotEmpty) {
        return (key: key, value: value.trim());
      }
    }
    return null;
  }

  bool _looksLikeAddress(String value) {
    final v = value.trim();
    return v.startsWith('http://') ||
        v.startsWith('https://') ||
        v.startsWith('/') ||
        v.startsWith('#/') ||
        RegExp(r'^[A-Za-z0-9_\-\.]+(/[A-Za-z0-9_\-\.]+)+/?$').hasMatch(v);
  }

  /// 从字符串里抽地址：整串即地址，或内嵌的 http(s) URL
  /// （ext JSON 串等）。只抽不改，内容仍是源给的。
  List<String> _extractAddresses(String text) {
    // ext JSON 串里地址常带转义斜杠，先还原再抽（内容不变）。
    text = text.replaceAll(r'\/', '/');
    final trimmed = text.trim();
    final out = <String>[];
    if (_looksLikeAddress(trimmed) && !trimmed.contains(' ')) {
      out.add(trimmed);
    }
    for (final match in RegExp(r'https?://[^\s"<>\\]+').allMatches(text)) {
      final url = match.group(0)!;
      if (!out.contains(url)) out.add(url);
    }
    return out;
  }

  /// 站点池身份关联扫描。按站点 kind 定类，优先该站
  /// homeUrl（R80，源声明网页入口，不看值内容），再扫
  /// ext（JSON 串先解码）与 api；蜘蛛端点仍不当卡片地址
  /// （homeUrl 声明例外）。type=7/音乐站无论是否出卡都
  /// 记形态日志，homeUrl 下发与否真机可查。
  Future<Map<String, _QrCard>> _fromSites() async {
    final out = <String, _QrCard>{};
    var musicSites = 0;
    var type7Sites = 0;
    for (final site in sites) {
      final kind = switch (site.kind) {
        SiteKind.music => 'music',
        SiteKind.live => null,
        SiteKind.vod =>
          _classify(site.fullName, '') == 'danmu' ? 'danmu' : null,
      };
      if (site.kind == SiteKind.music) musicSites++;
      if (site.isWebpage) type7Sites++;
      final worthLog =
          site.isWebpage || site.kind == SiteKind.music || kind != null;
      if (kind == null || out.containsKey(kind)) {
        if (worthLog) {
          _log('[stage=config-qr-site-scan] kind=${kind ?? 'none'} '
              'type=${site.type} siteKind=${site.kind.name} '
              'appleName=${site.fullName.toLowerCase().contains('apple')} '
              '${_declaredForm(site.homeUrl)} '
              'apiForm=${site.api.contains('/spider/') ? 'spider' : (site.api.startsWith('http') ? 'url' : 'other')} '
              'extLen=${site.ext.length} '
              'hit=${kind != null && out.containsKey(kind)}');
        }
        continue;
      }
      // 1) homeUrl 优先：源声明入口，相对按 activePort 解析
      // （_tryMakeCard 对 / 路径拼本机端口），绝对原样。
      if (site.homeUrl.trim().isNotEmpty) {
        final card = await _validatedDeclaredCard(
          name: site.fullName.isEmpty ? _defaultName(kind) : site.fullName,
          rawUrl: _normalizeDeclared(site.homeUrl),
          origin: 'site-homeurl',
        );
        if (card != null) out[kind] = card;
      }
      // 2) ext/api 里的真实服务地址（蜘蛛端点排除）。
      if (!out.containsKey(kind)) {
        final candidates = <String>[];
        void collect(Object? value) {
          if (value is String) {
            candidates.addAll(_extractAddresses(value));
            final t = value.trim();
            if (RegExp(r'^[A-Za-z0-9_\-\.]+(/[A-Za-z0-9_\-\.]+)+/?$')
                .hasMatch(t)) {
              candidates.add('/$t');
            }
            try {
              collect(jsonDecode(value));
            } catch (_) {
              // 非 JSON 串，忽略。
            }
          } else if (value is Map) {
            for (final v in value.values) {
              collect(v);
            }
          } else if (value is List) {
            for (final v in value) {
              collect(v);
            }
          }
        }

        collect(site.ext);
        collect(site.api);
        for (final candidate in candidates) {
          if (candidate.contains('/spider/')) continue;
          final card = _tryMakeCard(
            name: site.fullName.isEmpty ? _defaultName(kind) : site.fullName,
            rawUrl: candidate,
            origin: 'site-ext',
          );
          if (card != null) {
            out[kind] = card;
            break;
          }
        }
      }
      _log('[stage=config-qr-site-scan] kind=$kind type=${site.type} '
          'siteKind=${site.kind.name} '
          'appleName=${site.fullName.toLowerCase().contains('apple')} '
          '${_declaredForm(site.homeUrl)} '
          'apiForm=${site.api.contains('/spider/') ? 'spider' : (site.api.startsWith('http') ? 'url' : 'other')} '
          'apiSegs=${site.api.split('/').where((s) => s.isNotEmpty).length} '
          'keyInApi=${site.key.isNotEmpty && site.api.contains(site.key)} '
          'extLen=${site.ext.length} hit=${out.containsKey(kind)}');
    }
    _log('[stage=config-qr-site-scan] musicSites=$musicSites '
        'type7Sites=$type7Sites hits=${out.keys.join(',')}');
    return out;
  }

  /// R80：音乐卡仍缺时的声明入口探活（派生候选已删净）：
  /// 1. type=7 音乐站 POST api/home {filter:true}（蜘蛛
  ///    派发正道），只记响应顶层键名；含 url/homeUrl 字段
  ///    （顶层或一层嵌套）则按声明入口解析出卡；
  /// 2. 音乐站 api 原样 GET 差分一探（声明入口若真是网页
  ///    则出卡，404 json 自然拒绝）。
  /// 优先序：站名含 Apple Music → webpage 型 → 其余；
  /// 有 Apple Music 站时不拿其它音乐站顶卡名。
  Future<_QrCard?> _probeMusicSiteDeclared() async {
    final music = sites.where((s) => s.kind == SiteKind.music).toList();
    if (music.isEmpty) return null;
    int rank(Site s) {
      final name = s.fullName.toLowerCase();
      if (name.contains('apple music') || name.contains('applemusic')) {
        return 0;
      }
      if (s.isWebpage || s.api.contains('/webpage/')) return 1;
      return 2;
    }

    final ordered = <({int rank, int index, Site site})>[
      for (var i = 0; i < music.length; i++)
        (rank: rank(music[i]), index: i, site: music[i]),
    ]..sort((a, b) =>
        a.rank != b.rank ? a.rank.compareTo(b.rank) : a.index.compareTo(b.index));
    final hasApple = ordered.any((e) => e.rank == 0);
    final targets = <Site>[
      for (final e in ordered)
        if (!hasApple || e.rank != 2) e.site,
    ];
    // 1) POST home（仅 type=7 网页源，api 是派发前缀）。
    for (final site in targets) {
      if (!site.isWebpage) continue;
      final card = await _postMusicHome(site);
      if (card != null) return card;
    }
    // 2) api 原样 GET 差分一探。
    for (final site in targets) {
      final api = site.api.trim();
      if (api.isEmpty) continue;
      final uri = api.startsWith('http://') || api.startsWith('https://')
          ? Uri.tryParse(api)
          : Uri.tryParse(
              'http://127.0.0.1:$port${api.startsWith('/') ? api : '/$api'}');
      if (uri == null) continue;
      final result = await _probeCandidate(uri, declared: true);
      if (result.ok) {
        return _tryMakeCard(
          name: site.fullName.isEmpty ? 'Apple Music' : site.fullName,
          rawUrl: result.resolvedUrl ?? uri.toString(),
          origin: 'site-api-probe',
        );
      }
    }
    return null;
  }

  /// POST {api}/home {filter:true}：只记 status + 顶层键名
  /// 形态；url/homeUrl 字段按声明入口出卡，不记值原文。
  Future<_QrCard?> _postMusicHome(Site site) async {
    var api = site.api.trim();
    if (api.isEmpty) return null;
    if (!api.startsWith('http://') && !api.startsWith('https://')) {
      api = 'http://127.0.0.1:$port${api.startsWith('/') ? api : '/$api'}';
    }
    final uri = Uri.parse('${api.replaceAll(RegExp(r'/+$'), '')}/home');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      final request =
          await client.postUrl(uri).timeout(const Duration(seconds: 3));
      request.headers.contentType =
          ContentType('application', 'json', charset: 'utf-8');
      request.write(jsonEncode(const <String, dynamic>{'filter': true}));
      final response =
          await request.close().timeout(const Duration(seconds: 5));
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 5))) {
        bytes.addAll(chunk);
        if (bytes.length > 512 * 1024) break;
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      Object? decoded;
      try {
        decoded = jsonDecode(text);
      } catch (_) {
        decoded = null;
      }
      String? declaredUrl;
      var topKeys = 'none';
      if (decoded is Map) {
        topKeys = decoded.keys.map((k) => k.toString()).join(',');
        for (final key in const ['homeUrl', 'url']) {
          final v = decoded[key];
          if (v is String && v.trim().isNotEmpty) {
            declaredUrl = v.trim();
            break;
          }
        }
        if (declaredUrl == null) {
          // 一层嵌套（如 {data:{url:...}}）同样认。
          for (final v in decoded.values) {
            if (v is! Map) continue;
            for (final key in const ['homeUrl', 'url']) {
              final inner = v[key];
              if (inner is String && inner.trim().isNotEmpty) {
                declaredUrl = inner.trim();
                break;
              }
            }
            if (declaredUrl != null) break;
          }
        }
      }
      _log('[stage=config-qr-site-home-post] type=${site.type} '
          'status=${response.statusCode} bytes=${bytes.length} '
          'topKeys=$topKeys '
          '${declaredUrl == null ? 'declaredUrl=absent' : _declaredForm(declaredUrl)}');
      if (declaredUrl == null) return null;
      return _tryMakeCard(
        name: site.fullName.isEmpty ? 'Apple Music' : site.fullName,
        rawUrl: _normalizeDeclared(declaredUrl),
        origin: 'site-home-post',
      );
    } catch (e) {
      _log('[stage=config-qr-site-home-post] type=${site.type} '
          'reason=error-${e.runtimeType}');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 日志用路径形态：长 id 段（≥16 位十六进制/字母数字）
  /// 抹成 <id>，不把源的站点 id 抄进日志。
  String _redactPath(String path) => path
      .split('/')
      .map((s) => RegExp(r'^[A-Za-z0-9]{16,}$').hasMatch(s) ? '<id>' : s)
      .join('/');

  // ---------- R80 差分探活 ----------

  /// 配置页指纹（_fromWebsite 填）：候选与之同指纹 =
  /// SPA 兜底壳，不是目标页，拒绝。
  _Fingerprint? _configFingerprint;

  /// 对照指纹缓存（key=对照 URL）：同前缀只探一次。
  final Map<String, _Fingerprint?> _controlCache =
      <String, _Fingerprint?>{};

  /// 必然不存在的同前缀对照路径：/website/<模块>/... 换
  /// 模块段（区分模块是否存在）；其余换末段。
  Uri _controlUri(Uri candidate) {
    final segs =
        candidate.path.split('/').where((s) => s.isNotEmpty).toList();
    const token = 'catflix-nonexistent-probe';
    if (segs.length >= 3 && segs[0] == 'website') {
      segs[1] = token;
    } else if (segs.isNotEmpty) {
      segs[segs.length - 1] = token;
    } else {
      segs.add(token);
    }
    return candidate.replace(path: '/${segs.join('/')}');
  }

  /// GET 抓指纹：字节数 + 头部 512 + script src 集合 +
  /// status/ctype/html 标记/musicMark（仅日志）。
  Future<_Fingerprint?> _fetchFingerprint(Uri uri) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      final request =
          await client.getUrl(uri).timeout(const Duration(seconds: 3));
      request.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8');
      request.headers.set(HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) '
          'Version/15.0 Mobile/15E148 Safari/604.1');
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response =
          await request.close().timeout(const Duration(seconds: 3));
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 3))) {
        bytes.addAll(chunk);
        if (bytes.length > 1024 * 1024) break;
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      final lower = text.toLowerCase();
      final head = text.length > 512 ? text.substring(0, 512) : text;
      final headLower =
          lower.length > 8192 ? lower.substring(0, 8192) : lower;
      final hasHtmlMark = headLower.contains('<!doctype html') ||
          headLower.contains('<html') ||
          headLower.contains('<head') ||
          headLower.contains('<body');
      final scripts = RegExp(r'''<script[^>]+src=["']([^"']+)["']''')
          .allMatches(text)
          .map((m) => m.group(1)!)
          .toSet();
      String? resolvedUrl;
      if (response.redirects.isNotEmpty) {
        final last = response.redirects.last.location;
        if (last.host == uri.host && (last.port == uri.port || !last.hasPort)) {
          resolvedUrl = uri.replace(path: last.path).toString();
        }
      }
      return _Fingerprint(
        status: response.statusCode,
        ctype: response.headers.contentType?.mimeType ?? '',
        bytes: bytes.length,
        head: head,
        scripts: scripts,
        isHtml: (response.headers.contentType?.mimeType ?? '')
                .contains('html') ||
            hasHtmlMark,
        musicMark: lower.contains('apple') ||
            lower.contains('music') ||
            text.contains('音乐'),
        redirects: response.redirects.length,
        resolvedUrl: resolvedUrl,
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 差分判定：先探同前缀必然不存在路径取对照指纹；候选
  /// 与对照或配置页同指纹拒绝（SPA 兜底/不存在模块）；
  /// 不同指纹 + 200 + HTML 出卡。declared 入口 401/403
  /// 且 HTML 且指纹不同也接受（真实网页需登录）。
  /// musicMark 只记日志，不再当门槛（R79 派生候选靠它
  /// 防误认，现差分指纹已能区分）。
  Future<({bool ok, String? resolvedUrl})> _probeCandidate(
    Uri uri, {
    required bool declared,
    String evidence = '',
  }) async {
    final controlUri = _controlUri(uri);
    final controlKey = controlUri.toString();
    if (!_controlCache.containsKey(controlKey)) {
      _controlCache[controlKey] = await _fetchFingerprint(controlUri);
      final c = _controlCache[controlKey];
      _log('[stage=config-qr-control-probe] '
          'path=${_redactPath(controlUri.path)} '
          'status=${c?.status ?? 'error'} bytes=${c?.bytes ?? -1} '
          'html=${c?.isHtml ?? false} scripts=${c?.scripts.length ?? -1}');
    }
    final control = _controlCache[controlKey];
    final fp = await _fetchFingerprint(uri);
    if (fp == null) {
      _log('[stage=config-qr-candidate-probe] '
          'path=${_redactPath(uri.path)} declared=$declared '
          'evidence=$evidence html=false reason=error');
      return (ok: false, resolvedUrl: null);
    }
    final sameAsControl = control != null && fp.sameAs(control);
    final sameAsConfig =
        _configFingerprint != null && fp.sameAs(_configFingerprint!);
    final String reason;
    final bool ok;
    if (sameAsControl) {
      ok = false;
      reason = 'same-as-control';
    } else if (sameAsConfig) {
      ok = false;
      reason = 'same-as-config-page';
    } else if (!fp.isHtml) {
      ok = false;
      reason = 'not-html';
    } else if (fp.status == 200) {
      ok = true;
      reason = fp.redirects == 0 ? 'ok' : 'ok-redirected';
    } else if (declared && (fp.status == 401 || fp.status == 403)) {
      ok = true;
      reason = 'ok-auth-html';
    } else {
      ok = false;
      reason = 'status-${fp.status}';
    }
    _log('[stage=config-qr-candidate-probe] '
        'path=${_redactPath(uri.path)} declared=$declared '
        'evidence=$evidence status=${fp.status} '
        'ctype=${fp.ctype.isEmpty ? 'none' : fp.ctype} '
        'redirects=${fp.redirects} bytes=${fp.bytes} '
        'scripts=${fp.scripts.length} musicMark=${fp.musicMark} '
        'html=$ok reason=$reason');
    return (ok: ok, resolvedUrl: ok ? fp.resolvedUrl : null);
  }

  // ---------- R80 website 全收集后分类 ----------

  /// 配置页路径探测只做一次（website 扫描与通用配置降级共用）。
  ConfigPathProbe? _probeCache;

  Future<ConfigPathProbe> _probeConfigPath() async {
    return _probeCache ??= await SourceProbe().detectConfigPath(port);
  }

  /// 模块段/路径段/title 分类（website 专用词表：含单独
  /// apple 与音乐，R79 词表缺这两项）。
  String? _classifyEvidence(String text) {
    final lower = text.toLowerCase();
    if (lower.contains('danmu') ||
        lower.contains('dandan') ||
        text.contains('弹幕')) {
      return 'danmu';
    }
    if (lower.contains('music') ||
        lower.contains('apple') ||
        text.contains('音乐')) {
      return 'music';
    }
    return null;
  }

  bool _isAssetPath(String path) {
    final lower = path.toLowerCase().split('?').first.split('#').first;
    return const <String>[
      '.js', '.css', '.png', '.jpg', '.jpeg', '.gif', '.svg',
      '.ico', '.woff', '.woff2', '.ttf', '.map', '.json',
    ].any(lower.endsWith);
  }

  /// 读源配置页 HTML 及其同源脚本包，全量抽路径引用
  /// （/website/<模块>/fe、/<模块>/setting、hash 路由、
  /// path/title 相邻对、绝对地址），统计 /website/ 模块段
  /// 清单记日志；按模块段/相邻 title/路径段分类为
  /// danmu/music 候选，差分探活通过才出卡。页面只给出
  /// 模块名、无完整页面路径时，才按同构形态补
  /// /website/<m>/fe、/website/<m>/setting 探活。
  Future<Map<String, _QrCard>> _fromWebsite() async {
    final out = <String, _QrCard>{};
    final probe = await _probeConfigPath();
    if (!probe.found) {
      _log('[stage=config-qr-website] no config page tried=${probe.summary}');
      return out;
    }
    final pagePath = probe.path!;
    final html = await _getText(
      Uri.parse('http://127.0.0.1:$port$pagePath'),
      maxBytes: 1024 * 1024,
    );
    if (html == null) {
      _log('[stage=config-qr-website] $pagePath unreadable');
      return out;
    }
    // 配置页指纹：差分探活识别 SPA 兜底壳。
    _configFingerprint = _Fingerprint(
      status: 200,
      ctype: 'text/html',
      bytes: utf8.encode(html).length,
      head: html.length > 512 ? html.substring(0, 512) : html,
      scripts: RegExp(r'''<script[^>]+src=["']([^"']+)["']''')
          .allMatches(html)
          .map((m) => m.group(1)!)
          .toSet(),
      isHtml: true,
      musicMark: false,
      redirects: 0,
      resolvedUrl: null,
    );
    final texts = <({String text, String origin})>[
      (text: html, origin: 'website-html'),
    ];
    // 同源脚本包（SPA 路由表常在 JS 里）：最多 6 个、限
    // 大小，全量扫（不再两卡齐了就停，模块清单要全）。
    final scriptSrcs = RegExp(r'''<script[^>]+src=["']([^"']+)["']''')
        .allMatches(html)
        .map((m) => m.group(1)!)
        .take(6)
        .toList();
    var scriptsFetched = 0;
    for (final src in scriptSrcs) {
      final uri = Uri.parse('http://127.0.0.1:$port$pagePath').resolve(src);
      if (uri.host != '127.0.0.1' || uri.port != port) continue;
      final js = await _getText(uri, maxBytes: 1024 * 1024);
      if (js != null) {
        scriptsFetched++;
        texts.add((text: js, origin: 'website-js'));
      }
    }

    // 全收集：模块段计数 + 候选（kind/url/evidence/origin）。
    final moduleCounts = <String, int>{};
    final candidates =
        <({String kind, String url, String evidence, String origin, int score})>[];
    final seenCandidate = <String>{};
    void addCandidate(String kind, String url, String evidence, String origin,
        int score) {
      if (url.contains('/spider/')) return;
      if (!seenCandidate.add('$kind|$url')) return;
      candidates.add((
        kind: kind,
        url: url,
        evidence: evidence,
        origin: origin,
        score: score,
      ));
    }

    int pathScore(String path) {
      // 页面形态优先：/fe、/setting 结尾 > hash 路由 >
      // 短路径 > 深层 api 形态。
      if (path.endsWith('/fe') || path.endsWith('/setting')) return 0;
      if (path.contains('#/')) return 1;
      final segs = path.split('/').where((s) => s.isNotEmpty).length;
      return 2 + segs;
    }

    for (final entry in texts) {
      final text = entry.text.replaceAll(r'\/', '/');
      // /website/<模块>/ 段清单（见过的模块全记，不只 hits）。
      for (final m
          in RegExp(r'''/website/([A-Za-z][A-Za-z0-9_-]*)(?=[/\s"'#?])''')
              .allMatches(text)) {
        final module = m.group(1)!.toLowerCase();
        moduleCounts[module] = (moduleCounts[module] ?? 0) + 1;
      }
      // path/title 相邻对（路由表形态，两种键序）。
      final pairPatterns = <RegExp>[
        RegExp(
            r'''(?:path|route|href|url)\s*:\s*["']([^"']+)["'][^}]{0,160}?(?:title|name|label)\s*:\s*["']([^"']+)["']'''),
        RegExp(
            r'''(?:title|name|label)\s*:\s*["']([^"']+)["'][^}]{0,160}?(?:path|route|href|url)\s*:\s*["']([^"']+)["']'''),
      ];
      for (var i = 0; i < pairPatterns.length; i++) {
        for (final m in pairPatterns[i].allMatches(text)) {
          final path = i == 0 ? m.group(1)! : m.group(2)!;
          final title = i == 0 ? m.group(2)! : m.group(1)!;
          final kind = _classifyEvidence(title) ?? _classifyEvidence(path);
          if (kind == null || _isAssetPath(path)) continue;
          final url = path.startsWith('#')
              ? '$pagePath$path'
              : path.startsWith('/')
                  ? path
                  : '$pagePath#/${path.replaceAll(RegExp(r'^\./'), '')}';
          addCandidate(kind, url, 'title-pair', entry.origin, pathScore(url));
        }
      }
      // 引号内站内路径（含 query/hash/点号段）。
      for (final m in RegExp(
              r'''["'`](/(?:[A-Za-z0-9_\-./~%]+)(?:\?[^"'`\s]*)?(?:#[^"'`\s]*)?)["'`]''')
          .allMatches(text)) {
        final path = m.group(1)!;
        if (path.length <= 1 || _isAssetPath(path)) continue;
        if (path == pagePath || path == '/website' || path == '/website/') {
          continue;
        }
        final kind = _classifyEvidence(path);
        if (kind == null) continue;
        addCandidate(kind, path, 'path-segment', entry.origin, pathScore(path));
      }
      // hash 路由（#/music 形态，相对配置页 SPA）。
      for (final m
          in RegExp(r'''["'`](#/[A-Za-z0-9_\-/]+)["'`]''').allMatches(text)) {
        final route = m.group(1)!;
        final kind = _classifyEvidence(route);
        if (kind == null) continue;
        addCandidate(kind, '$pagePath$route', 'hash-route', entry.origin, 1);
      }
      // 绝对地址：按地址内容分类，本机/私网服务的才收
      // （防脚本包里无关外链误认）。
      for (final url in _extractAddresses(text)) {
        if (!url.startsWith('http://') && !url.startsWith('https://')) {
          continue;
        }
        if (_isAssetPath(url)) continue;
        final kind = _classifyEvidence(url);
        if (kind == null) continue;
        final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
        final localService = host == '127.0.0.1' ||
            host == 'localhost' ||
            host.startsWith('192.168.') ||
            host.startsWith('10.') ||
            RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(host);
        if (!localService) continue;
        addCandidate(kind, url, 'absolute-url', entry.origin, 3);
      }
    }

    // 模块名同构补全：模块段能定类、但没有该模块的完整
    // 页面路径（/website/<m>/fe|setting 或模块根）时，
    // 才补 /website/<m>/fe、/website/<m>/setting 探活。
    moduleCounts.forEach((module, count) {
      final kind = _classifyEvidence(module);
      if (kind == null) return;
      final hasPagePath = candidates.any((c) =>
          c.kind == kind &&
          (c.url == '/website/$module/fe' ||
              c.url == '/website/$module/setting' ||
              c.url == '/website/$module' ||
              c.url == '/website/$module/'));
      if (hasPagePath) return;
      addCandidate(
          kind, '/website/$module/fe', 'module-synth', 'website-html', 0);
      addCandidate(kind, '/website/$module/setting', 'module-synth',
          'website-html', 0);
    });

    final moduleSummary = (moduleCounts.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value)))
        .map((e) => '${e.key}x${e.value}')
        .join(',');
    _log('[stage=config-qr-website] path=$pagePath '
        'htmlBytes=${html.length} scripts=$scriptsFetched/${scriptSrcs.length} '
        'modules=${moduleSummary.isEmpty ? 'none' : moduleSummary} '
        'candidates=${candidates.length}');

    // 差分探活出卡：每类按 score 序探，首个通过即出卡；
    // hash 路由与配置页同文档，服务器指纹必然相同，按
    // 源自带路由表证据直接出卡（不探）。
    candidates.sort((a, b) => a.score.compareTo(b.score));
    final hits = <String>[];
    for (final kind in const ['danmu', 'music']) {
      var probed = 0;
      for (final c in candidates.where((c) => c.kind == kind)) {
        if (out.containsKey(kind)) break;
        if (c.url.contains('#/')) {
          final card = _tryMakeCard(
            name: _defaultName(kind),
            rawUrl: c.url,
            origin: c.origin,
          );
          if (card != null) {
            out[kind] = card;
            hits.add('$kind<-${c.origin}/${c.evidence} ${card.logAddr}');
            _log('[stage=config-qr-candidate-probe] '
                'path=${_redactPath(c.url)} evidence=${c.evidence} '
                'html=true reason=hash-route-evidence');
          }
          continue;
        }
        if (probed >= 6) break; // 每类探活上限，防候选刷屏拖慢页面
        probed++;
        final uri = c.url.startsWith('http')
            ? Uri.tryParse(c.url)
            : Uri.tryParse('http://127.0.0.1:$port${c.url}');
        if (uri == null) continue;
        final result =
            await _probeCandidate(uri, declared: false, evidence: c.evidence);
        if (result.ok) {
          final card = _tryMakeCard(
            name: _defaultName(kind),
            rawUrl: result.resolvedUrl ?? c.url,
            origin: c.origin,
          );
          if (card != null) {
            out[kind] = card;
            hits.add('$kind<-${c.origin}/${c.evidence} ${card.logAddr}');
          }
        }
      }
    }
    _log('[stage=config-qr-website] '
        'hits=${hits.isEmpty ? 'none' : hits.join(' | ')}');
    return out;
  }

  /// GET 文本（限大小、3s 超时）；非 200/失败返回 null。
  Future<String?> _getText(Uri uri, {required int maxBytes}) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      final request = await client.getUrl(uri).timeout(
            const Duration(seconds: 3),
          );
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response = await request.close().timeout(
            const Duration(seconds: 3),
          );
      if (response.statusCode != 200) {
        try {
          await response.drain<void>();
        } catch (_) {
          // 排空失败不影响判定：非 200 一律不可用。
        }
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(
        const Duration(seconds: 3),
      )) {
        bytes.addAll(chunk);
        if (bytes.length > maxBytes) break;
      }
      return utf8.decode(bytes.take(maxBytes).toList(), allowMalformed: true);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}

/// R80：页面指纹（差分探活）：字节数 + 头部 + script src
/// 集合三者全同才算同指纹。
class _Fingerprint {
  const _Fingerprint({
    required this.status,
    required this.ctype,
    required this.bytes,
    required this.head,
    required this.scripts,
    required this.isHtml,
    required this.musicMark,
    required this.redirects,
    required this.resolvedUrl,
  });

  final int status;
  final String ctype;
  final int bytes;
  final String head;
  final Set<String> scripts;
  final bool isHtml;
  final bool musicMark;
  final int redirects;
  final String? resolvedUrl;

  bool sameAs(_Fingerprint other) =>
      bytes == other.bytes &&
      head == other.head &&
      scripts.length == other.scripts.length &&
      scripts.containsAll(other.scripts);
}
