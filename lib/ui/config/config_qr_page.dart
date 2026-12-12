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
import 'config_page.dart';
import 'qr_code.dart';

/// R77：配置二维码页（平台表「配置中心」/ 配置站点击先到这里，
/// 对标 biecuile 帧：顶部大二维码 + 通用配置 + 局域网地址，
/// 下方通用配置 / 弹幕服务 / Apple Music 三卡片，点卡片弹底单）。
///
/// 红线（R72 教训 + 用户 2026-12-12 强调）：卡片名称、地址、
/// 二维码内容以源自身下发为准，App 只读取呈现、点击跳转，
/// 不自己拼造、不写死任何源的端口/路径。发现顺序：
/// 1. 源 /config JSON：卡片形态列表（name/title + url/link）、
///    danmu/music/config 类字段、music 桶与各站点 api/ext 里的
///    地址——源给了就用源地址生成二维码；
/// 2. 源配置页 HTML（detectConfigPath 命中的 /website 或 /）
///    及其同源脚本包：扫 danmu/music 上下文里的地址；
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

  void _openInApp(_QrCard card) {
    _log('[stage=config-qr-open-app] card=${card.name} addr=${card.logAddr}');
    // 通用配置走既有 ConfigPage 全流程（heal + 路径探测 +
    // 失败态）；其余卡片直达源下发的地址。
    final isGeneral = identical(card, _topCard) &&
        card.origin == 'fallback-config-page';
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
      backgroundColor: Colors.black,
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
                      color: Colors.white24,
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
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: () => Navigator.pop(sheetCtx),
                      child: Container(
                        width: 32,
                        height: 32,
                        decoration: const BoxDecoration(
                          color: Color(0xFF2C2C2E),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.close,
                            size: 16, color: Colors.white70),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                // 白卡 150 见方圆角 16，内含码 116（含静区，
                // 模块本体约 91~95）居中；旧版 144 方码无外卡。
                Center(
                  child: Container(
                    width: 150,
                    height: 150,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    alignment: Alignment.center,
                    child: _qrOrPlaceholder(card, 116),
                  ),
                ),
                const SizedBox(height: 12),
                SelectableText(
                  address,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 13, color: Colors.white70),
                ),
                const SizedBox(height: 6),
                Text(
                  card.qrUrl != null
                      ? '同一 Wi-Fi 下的设备扫码即可打开（配置网盘账号、Cookie 等）'
                      : '未获取到局域网地址，扫码不可用；可在应用里打开，'
                          '或复制本机地址使用',
                  textAlign: TextAlign.center,
                  style:
                      const TextStyle(fontSize: 12, color: Colors.white38),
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
                  '用浏览器打开',
                  () {
                    Navigator.pop(sheetCtx);
                    _openInBrowser(card);
                  },
                ),
                const SizedBox(height: 10),
                _sheetSecondaryButton(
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

  Widget _sheetSecondaryButton(String label, VoidCallback onPressed) {
    return FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: const Color(0xFF33101F),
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
  Widget _qrOrPlaceholder(_QrCard card, double size) {
    final url = card.qrUrl;
    if (url == null) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: const Color(0xFF1C1C22),
          borderRadius: BorderRadius.circular(size * 0.06),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.wifi_off, size: size * 0.28, color: Colors.white38),
            const SizedBox(height: 8),
            const Text(
              '未获取到局域网地址',
              style: TextStyle(fontSize: 12, color: Colors.white38),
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
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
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
          ? const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text('正在读取源下发的配置地址…',
                      style: TextStyle(color: Colors.white70)),
                ],
              ),
            )
          : _error != null && _cards.isEmpty
              ? _errorBody()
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
                              style: const TextStyle(
                                fontSize: 28,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 14),
                            SelectableText(
                              top.qrUrl ?? top.localUrl,
                              textAlign: TextAlign.left,
                              style: const TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.w700,
                                height: 1.3,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              top.qrUrl != null
                                  ? '同一 Wi-Fi 下的设备扫码即可打开'
                                  : '未获取到局域网地址，扫码不可用，可点下方卡片在应用里打开',
                              textAlign: TextAlign.left,
                              style: const TextStyle(
                                  fontSize: 12, color: Colors.white38),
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
                        itemBuilder: (_, index) => _cardTile(_cards[index]),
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
                          style: const TextStyle(
                              fontSize: 11, color: Colors.white38),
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
  /// 占位说明，不画假码。
  Widget _cardTile(_QrCard card) {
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
              style: const TextStyle(fontSize: 14, color: Colors.white),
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

  Widget _errorBody() {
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
              style: const TextStyle(fontSize: 13, color: Colors.white70),
            ),
            const SizedBox(height: 8),
            Text(
              '当前源：${_sourceName.isEmpty ? '未知' : _sourceName} · 端口：$_port',
              style: const TextStyle(fontSize: 12, color: Colors.white38),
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
    // 1) /config：卡片列表 / danmu·music·config 字段 / 站点 ext。
    final fromConfig = await _fromConfig();
    // 1b) R78：站点池身份关联扫描（kind 定类 + 该站 ext/api）。
    final fromSites = _fromSites();
    // 2) 配置页 HTML + 同源脚本：danmu/music 上下文地址。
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
    // 1c) R78：音乐卡仍缺且有网页型音乐站时，探活源自己声明
    // 的 api 入口是否为 HTML 页，是才出卡（不拼造路径）。
    if (!byKind.containsKey('music')) {
      final probed = await _probeMusicSiteApi();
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

  /// 读源 /config 并递归扫描。日志记录顶层 keys 与命中字段
  /// 路径（host:port/path），真机一跑就知道源下发了什么。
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
      // R78：各桶形态留证（music 卡缺失定性用）：只记 keys、
      // sites 条数与站点字段形态（api 是蜘蛛端点还是地址、
      // ext 类型/keys），不记凭据与完整地址。
      for (final bucket in const ['music', 'read', 'comic', 'pan']) {
        final value = decoded[bucket];
        if (value is Map) {
          final sites = value['sites'];
          _log('[stage=config-qr-bucket] bucket=$bucket '
              'keys=${value.keys.map((k) => k.toString()).join(',')} '
              'sites=${sites is List ? sites.length : 'none'}');
          if (bucket == 'music' && sites is List) {
            for (final site in sites.take(4)) {
              if (site is! Map) continue;
              final api = site['api']?.toString() ?? '';
              final ext = site['ext'];
              _log('[stage=config-qr-bucket] musicSite '
                  'name=${site['name']} type=${site['type']} '
                  'apiKind=${api.contains('/spider/') ? 'spider' : (api.startsWith('http') ? 'url' : 'other')} '
                  'extKind=${ext is Map ? 'map:${ext.keys.map((k) => k.toString()).join(',')}' : ext.runtimeType}');
            }
          }
        } else if (value != null) {
          _log('[stage=config-qr-bucket] bucket=$bucket '
              'kind=${value.runtimeType}');
        }
      }
    }
    final hits = <String>[];
    void consider(String kind, String name, String rawUrl, String origin,
        String fieldPath) {
      if (out.containsKey(kind)) return;
      // 蜘蛛端点（/spider/...）是站内调用接口，不是可扫码打开
      // 的服务页，不当卡片地址（音乐/弹幕蜘蛛 api 含关键词也
      // 不例外）。
      if (rawUrl.contains('/spider/')) return;
      final card = _tryMakeCard(name: name, rawUrl: rawUrl, origin: origin);
      if (card == null) return;
      out[kind] = card;
      hits.add('$kind<-$fieldPath ${card.logAddr}');
    }

    void walk(Object? node, String path) {
      if (node is Map) {
        // 卡片形态：{name/title/label, url/link/href/address}
        final name = _firstString(node, const ['name', 'title', 'label']);
        final url =
            _firstString(node, const ['url', 'link', 'href', 'address']);
        if (name != null && url != null && _looksLikeAddress(url)) {
          final kind = _classify('$path $name', url) ?? 'extra:$name';
          consider(kind, name, url, 'config-cards', path);
        }
        // R78：站点形态 {name, api, ext} 按站名定类，再扫该站
        // 自己的 api/ext 地址——旧逻辑只看字段路径与地址内容，
        // 音乐站 ext 里的地址若不带 music 字样就认不出归属
        // （Apple Music 卡缺失主因）。api 是蜘蛛端点仍被
        // consider 挡下，只认源给的真实服务地址。
        if (name != null && (node.containsKey('api') || node.containsKey('ext'))) {
          final kind = _classify('$path $name', '');
          if (kind != null) {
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
        for (final candidate in _extractAddresses(node)) {
          final kind = _classify(path, candidate);
          if (kind == null) continue;
          consider(kind, _defaultName(kind), candidate, 'config-field', path);
        }
      }
    }

    walk(decoded, '');
    _log('[stage=config-qr-config] hits=${hits.isEmpty ? 'none' : hits.join(' | ')}');
    return out;
  }

  String? _firstString(Map<dynamic, dynamic> map, List<String> keys) {
    for (final key in keys) {
      final value = map[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return null;
  }

  bool _looksLikeAddress(String value) {
    final v = value.trim();
    return v.startsWith('http://') ||
        v.startsWith('https://') ||
        v.startsWith('/');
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
    for (final match
        in RegExp(r'https?://[^\s"<>\\]+').allMatches(text)) {
      final url = match.group(0)!;
      if (!out.contains(url)) out.add(url);
    }
    return out;
  }

  /// R78：站点池身份关联扫描。旧逻辑只扫 /config 字符串、
  /// 不看兄弟字段 name，音乐站 ext 里的地址不带 music 字样
  /// 就认不出归属。这里按站点 kind 定类，扫该站自己的
  /// ext（JSON 串先解码）与 api；蜘蛛端点仍不当卡片地址。
  Map<String, _QrCard> _fromSites() {
    final out = <String, _QrCard>{};
    var musicSites = 0;
    for (final site in sites) {
      final kind = switch (site.kind) {
        SiteKind.music => 'music',
        SiteKind.live => null,
        SiteKind.vod =>
          _classify(site.fullName, '') == 'danmu' ? 'danmu' : null,
      };
      if (site.kind == SiteKind.music) musicSites++;
      if (kind == null || out.containsKey(kind)) continue;
      final candidates = <String>[];
      void collect(Object? value) {
        if (value is String) {
          candidates.addAll(_extractAddresses(value));
          // 无前导斜杠的相对路径（源给的站内入口形态）。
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
      _log('[stage=config-qr-site-scan] kind=$kind type=${site.type} '
          'appleName=${site.fullName.toLowerCase().contains('apple')} '
          'apiForm=${site.api.contains('/spider/') ? 'spider' : (site.api.startsWith('http') ? 'url' : 'other')} '
          'apiSegs=${site.api.split('/').where((s) => s.isNotEmpty).length} '
          'keyInApi=${site.key.isNotEmpty && site.api.contains(site.key)} '
          'extLen=${site.ext.length} candidates=${candidates.length} '
          'hit=${out.containsKey(kind)}');
    }
    _log('[stage=config-qr-site-scan] musicSites=$musicSites '
        'hits=${out.keys.join(',')}');
    return out;
  }

  /// R79：音乐站网页入口探活。R78 只探 type=7/webpage 站的
  /// api 原样与尾斜杠、只认 200+HTML 且不记形态，真机两源
  /// 均未出卡且无从定性（豆儿 type=7 api=/spider/webpage/7/
  /// <id> 两探 html=false；唐三 6 个 type=3 音乐站被
  /// isWebpage 门槛整批跳过、一条探活日志都没有）。
  /// 现：全部音乐站按「站名含 Apple Music → webpage 型 →
  /// 其余」优先序探；候选以站点 api 形态为据派生（见
  /// [_musicProbeCandidates]），不写死端口；判定接受真实
  /// 网页响应（见 [_probeHtml]），派生候选另须正文带
  /// apple/music/音乐标记，防 SPA 兜底把任意路径都回配置
  /// 页壳误认成音乐页。仍探不到不画假卡。卡名用站点原名。
  Future<_QrCard?> _probeMusicSiteApi() async {
    final music = sites.where((s) => s.kind == SiteKind.music).toList();
    if (music.isEmpty) return null;
    int rank(Site s) {
      final name = s.fullName.toLowerCase();
      if (name.contains('apple music') || name.contains('applemusic')) {
        return 0;
      }
      if (s.type == 7 ||
          s.key.toLowerCase().contains('webpage') ||
          s.api.contains('/webpage/')) {
        return 1;
      }
      return 2;
    }

    // 稳定排序：同级保持源下发顺序（List.sort 不保证稳定，
    // 带原始下标作次序键）。
    final ordered = <({int rank, int index, Site site})>[
      for (var i = 0; i < music.length; i++)
        (rank: rank(music[i]), index: i, site: music[i]),
    ]..sort((a, b) =>
        a.rank != b.rank ? a.rank.compareTo(b.rank) : a.index.compareTo(b.index));
    // 有 Apple Music 站名时只探它与 webpage 型站，避免拿
    // 其它音乐站的页面顶 Apple Music 卡名；没有才全探。
    final hasApple = ordered.any((e) => e.rank == 0);
    for (final entry in ordered) {
      if (hasApple && entry.rank == 2) continue;
      final site = entry.site;
      for (final candidate in _musicProbeCandidates(site)) {
        final result = await _probeHtml(
          candidate.path,
          declared: candidate.declared,
        );
        if (result.ok) {
          return _tryMakeCard(
            name: site.fullName.isEmpty ? 'Apple Music' : site.fullName,
            rawUrl: result.resolvedPath ?? candidate.path,
            origin: 'site-api-probe',
          );
        }
      }
    }
    return null;
  }

  /// 探活候选路径：declared=源 api 原样声明的入口；
  /// 其余按 api 段形态派生（蜘蛛 api 通式 /spider/{key}/
  /// {type}，见 node_cat_client._spiderUri；网页型实测形态
  /// /spider/webpage/{type}/{id}）。派生只重组源给的段
  /// （key/type/id），不引入新词段、不写死端口。
  List<({String path, bool declared})> _musicProbeCandidates(Site site) {
    final out = <({String path, bool declared})>[];
    final seen = <String>{};
    void add(String path, bool declared) {
      if (path.isEmpty || !path.startsWith('/')) return;
      if (seen.add(path)) out.add((path: path, declared: declared));
    }

    // api 可能是站内路径，也可能是绝对 URL（取其 path）。
    var api = site.api.trim();
    if (api.startsWith('http://') || api.startsWith('https://')) {
      final uri = Uri.tryParse(api);
      if (uri == null) return out;
      api = uri.path;
    }
    if (!api.startsWith('/')) return out;
    add(api, true);
    if (!api.endsWith('/')) add('$api/', true);

    final segments =
        api.split('/').where((s) => s.isNotEmpty).toList(growable: false);
    final type = site.type?.toString() ?? '';
    if (segments.length >= 2 && segments[0] == 'spider') {
      final second = segments[1];
      if (second == 'webpage' && segments.length >= 4) {
        // /spider/webpage/{type}/{id...}：去 type 段、
        // 补 index.html、去 id 段（由近及远）。
        final rest = segments.sublist(3).join('/');
        add('/spider/webpage/$rest', false);
        add('/spider/webpage/${segments[2]}/$rest/index.html', false);
        add('/spider/webpage/${segments[2]}', false);
        add('/spider/webpage/${segments[2]}/', false);
      } else if (second != 'webpage') {
        // 普通蜘蛛站 /spider/{key}/{type}：换成网页型形态
        // /spider/webpage/{type}/{key} 与去 type 段形态。
        final segType = segments.length >= 3 ? segments[2] : type;
        if (segType.isNotEmpty) {
          add('/spider/webpage/$segType/$second', false);
        }
        add('/spider/webpage/$second', false);
        add('/spider/$second', false);
        add('/spider/$second/', false);
      }
    }
    // key 未出现在 api 里时，补 key 形态候选（key 只认
    // 安全段字符，防拼出怪路径）。
    final key = site.key.trim();
    if (key.isNotEmpty &&
        !api.contains(key) &&
        RegExp(r'^[A-Za-z0-9_\-\.]+$').hasMatch(key)) {
      if (type.isNotEmpty) {
        add('/spider/webpage/$type/$key', false);
        add('/spider/$key/$type', false);
      }
      add('/spider/webpage/$key', false);
    }
    return out;
  }

  /// 日志用路径形态：长 id 段（≥16 位十六进制/字母数字）
  /// 抹成 <id>，不把源的站点 id 抄进日志。
  String _redactPath(String path) => path
      .split('/')
      .map((s) => RegExp(r'^[A-Za-z0-9]{16,}$').hasMatch(s) ? '<id>' : s)
      .join('/');

  /// 源配置页正文指纹（_fromWebsite 填）：探活响应与配置页
  /// 完全一致 = SPA 兜底壳，不是音乐页，拒绝。
  int _configPageBytes = -1;
  String _configPageHead = '';

  /// GET 本机源服务路径探活。判定（R79 放宽，R78 只认
  /// 200 且 ctype 含 html 或正文以 doctype/<html 开头）：
  /// - 带浏览器 Accept/UA 请求（网页型蜘蛛可能按 UA/Accept
  ///   分流，Dart 默认 */* 可能拿到 JSON）；
  /// - 跟随重定向，终点为同机网页则接受，卡片地址用终点
  ///   路径（源自己跳转到的地址）；
  /// - 200 且（ctype 含 html 或正文前 8KB 含 html 标记）
  ///   接受——正文标记不再要求在开头（注释/BOM/script
  ///   开头的壳也算）；
  /// - declared 入口 401/403 且正文为 html 接受（真实网页
  ///   需登录，应用内 WebView 可走登录；派生候选不放宽）；
  /// - 派生候选另须正文含 apple/music/音乐标记；
  /// - 与源配置页正文完全一致拒绝（SPA 兜底壳）。
  /// 每探一条形态日志：路径（抹 id）/status/ctype/重定向
  /// 数/终点形态/正文形态/字节数/判定，不记正文内容。
  Future<({bool ok, String? resolvedPath})> _probeHtml(
    String path, {
    required bool declared,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      final request = await client
          .getUrl(Uri.parse('http://127.0.0.1:$port$path'))
          .timeout(const Duration(seconds: 3));
      request.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8');
      request.headers.set(HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) '
          'Version/15.0 Mobile/15E148 Safari/604.1');
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response =
          await request.close().timeout(const Duration(seconds: 3));
      final status = response.statusCode;
      final ctype = response.headers.contentType?.mimeType ?? '';
      final redirects = response.redirects;
      final bytes = <int>[];
      await for (final chunk
          in response.timeout(const Duration(seconds: 3))) {
        bytes.addAll(chunk);
        if (bytes.length > 1024 * 1024) break;
      }
      final head = utf8.decode(
        bytes.take(8192).toList(),
        allowMalformed: true,
      );
      final lower = head.toLowerCase();
      final hasHtmlMark = lower.contains('<!doctype html') ||
          lower.contains('<html') ||
          lower.contains('<head') ||
          lower.contains('<body');
      final bodyForm = bytes.isEmpty
          ? 'empty'
          : hasHtmlMark
              ? 'html'
              : lower.trimLeft().startsWith('{') ||
                      lower.trimLeft().startsWith('[')
                  ? 'json'
                  : 'other';
      final isHtml = ctype.contains('html') || hasHtmlMark;
      final sameAsConfig = _configPageBytes >= 0 &&
          bytes.length == _configPageBytes &&
          head.startsWith(_configPageHead) &&
          _configPageHead.isNotEmpty;
      final hasMusicMark = lower.contains('apple') ||
          lower.contains('music') ||
          head.contains('音乐');
      // 重定向终点：同机同端口才用作卡片地址。
      String? resolvedPath;
      if (redirects.isNotEmpty) {
        final last = redirects.last.location;
        if ((last.host == '127.0.0.1' || last.host == 'localhost') &&
            (last.port == port || !last.hasPort)) {
          resolvedPath = last.path.isEmpty ? '/' : last.path;
        }
      }
      final String reason;
      final bool ok;
      if (sameAsConfig) {
        ok = false;
        reason = 'same-as-config-page';
      } else if (!isHtml) {
        ok = false;
        reason = 'not-html';
      } else if (status == 200) {
        if (!declared && !hasMusicMark) {
          ok = false;
          reason = 'derived-no-music-mark';
        } else {
          ok = true;
          reason = redirects.isEmpty ? 'ok' : 'ok-redirected';
        }
      } else if (declared && (status == 401 || status == 403)) {
        ok = true;
        reason = 'ok-auth-html';
      } else {
        ok = false;
        reason = 'status-$status';
      }
      _log('[stage=config-qr-site-probe] path=${_redactPath(path)} '
          'declared=$declared status=$status ctype=${ctype.isEmpty ? 'none' : ctype} '
          'redirects=${redirects.length} '
          'final=${resolvedPath == null ? 'same' : _redactPath(resolvedPath)} '
          'body=$bodyForm bytes=${bytes.length} '
          'musicMark=$hasMusicMark html=$ok reason=$reason');
      return (ok: ok, resolvedPath: ok ? resolvedPath : null);
    } catch (e) {
      _log('[stage=config-qr-site-probe] path=${_redactPath(path)} '
          'declared=$declared html=false reason=error-${e.runtimeType}');
      return (ok: false, resolvedPath: null);
    } finally {
      client.close(force: true);
    }
  }

  /// 读源配置页 HTML 及其同源脚本包，扫 danmu/music/配置
  /// 上下文里的地址。/website 本身是源的配置页（帧实证：
  /// 登录/设置/同步/备份 + 网盘 Tab），不是二维码页；这里
  /// 只找它下发/引用的服务地址，找不到就如实记 none。
  ConfigPathProbe? _probeCache;

  /// 配置页路径探测只做一次（website 扫描与通用配置降级共用）。
  Future<ConfigPathProbe> _probeConfigPath() async {
    return _probeCache ??= await SourceProbe().detectConfigPath(port);
  }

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
    // R79：记配置页正文字节数+头部指纹，供音乐探活识别
    // SPA 兜底壳（任意路径都回同一配置页）。
    _configPageBytes = utf8.encode(html).length;
    _configPageHead = html.length > 512 ? html.substring(0, 512) : html;
    final hits = <String>[];
    void scan(String text, String origin) {
      for (final found in _scanContextAddresses(text)) {
        if (out.containsKey(found.kind)) continue;
        if (found.url.contains('/spider/')) continue;
        // 防脚本包里无关上下文误认：绝对地址只认本机/私网
        // 服务（源下发的弹幕/音乐服务在本机），相对路径只认
        // 路径本身带 danmu/music/apple 段的。
        final lowerUrl = found.url.toLowerCase();
        final selfKeyword = lowerUrl.contains('danmu') ||
            lowerUrl.contains('dandan') ||
            lowerUrl.contains('music') ||
            lowerUrl.contains('apple');
        if (found.url.startsWith('/')) {
          if (!selfKeyword) continue;
        } else {
          final host = Uri.tryParse(found.url)?.host.toLowerCase() ?? '';
          final localService = host == '127.0.0.1' ||
              host == 'localhost' ||
              host.startsWith('192.168.') ||
              host.startsWith('10.') ||
              RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(host);
          if (!localService && !selfKeyword) continue;
        }
        final card = _tryMakeCard(
          name: _defaultName(found.kind),
          rawUrl: found.url,
          origin: origin,
        );
        if (card == null) continue;
        out[found.kind] = card;
        hits.add('${found.kind}<-$origin ${card.logAddr}');
      }
    }

    scan(html, 'website-html');
    // 同源脚本包（SPA 的地址常在 JS 里）：最多 6 个、限大小
    // （R78 由 2 放宽，music 地址可能在后续 chunk）。
    final scriptSrcs = RegExp(r'''<script[^>]+src=["']([^"']+)["']''')
        .allMatches(html)
        .map((m) => m.group(1)!)
        .take(6)
        .toList();
    for (final src in scriptSrcs) {
      if (out.containsKey('danmu') && out.containsKey('music')) break;
      final uri = Uri.parse('http://127.0.0.1:$port$pagePath').resolve(src);
      if (uri.host != '127.0.0.1' || uri.port != port) continue;
      final js = await _getText(uri, maxBytes: 1024 * 1024);
      if (js != null) scan(js, 'website-js');
    }
    _log('[stage=config-qr-website] path=$pagePath '
        'htmlBytes=${html.length} scripts=${scriptSrcs.length} '
        'hits=${hits.isEmpty ? 'none' : hits.join(' | ')}');
    return out;
  }

  /// 在文本里找关键词（danmu/弹幕/music/apple）上下文窗口内
  /// 的地址。窗口外/无上下文的地址不猜归属。
  List<({String kind, String url})> _scanContextAddresses(String text) {
    final out = <({String kind, String url})>[];
    final lower = text.toLowerCase();
    const keywords = <String, String>{
      'danmu': 'danmu',
      'dandan': 'danmu',
      '弹幕': 'danmu',
      'apple music': 'music',
      'applemusic': 'music',
      'music': 'music',
    };
    keywords.forEach((keyword, kind) {
      var from = 0;
      while (true) {
        final index = lower.indexOf(keyword, from);
        if (index < 0) break;
        from = index + keyword.length;
        final start = index - 160 < 0 ? 0 : index - 160;
        final end =
            index + 200 > text.length ? text.length : index + 200;
        final window = text.substring(start, end);
        for (final candidate in _extractAddresses(window)) {
          // 站内相对路径也可能是源给的服务入口（如 /danmu）。
          out.add((kind: kind, url: candidate));
        }
        for (final match
            in RegExp(r'''["'](/[A-Za-z0-9_\-/]+)["']''').allMatches(window)) {
          final path = match.group(1)!;
          if (path.length > 1) out.add((kind: kind, url: path));
        }
        if (out.length > 24) return;
      }
    });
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
