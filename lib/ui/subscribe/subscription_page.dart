import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../../core/app_toast.dart';
import '../../data/subscription_manager.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';

/// R46：添加资源表单（对齐 biecuile 资源添加视频 0:17–0:21 / 0:52
/// 的 sheet 形态）：底部弹层 + 抓手 + 标题 + 右上圆形 ×，深灰圆角
/// 字段（图标 + 占位文案），整宽粉色主按钮，按钮下灰色说明行。
///
/// 只承载 CatFlix 真实存在的两条添加路径：
/// - 地址模式（视频「TVBox 影视源」行）：名称（可不填）+ 配置/源
///   地址，输入时实时识别 MD5 / JS / PY / TVBox 配置（JSON）类型；
///   保存前真实检测一次地址可达性（视频脚注「保存前会拉取一次
///   配置」的口径），不可达时不硬拦——给出警告并允许「仍然添加」
///   （源站临时故障不应阻止先存下来）。
/// - 粘贴模式（视频「粘贴站点 / 配置文本」行，0:52）：粘贴一个或
///   几个站点对象（{"key":…,"name":…,"type":3,"api":"http://…/xx.js"}，
///   逗号分隔亦可）、整份 TVBox 配置（{"spider":…,"sites":[…]}），
///   或既有的订阅列表 JSON / 一行一个地址，实时解析预览可添加/
///   跳过条数。CatFlix 没有本地配置承载位，映射口径与换源链一致：
///   提取其中可部署的 .js/.md5/.py 地址（站点 api 或配置 spider）
///   逐条登记为源，点卡片走既有换源/缓存链部署；csp_/jar/php
///   站点、parses 解析接口无对应引擎，跳过并在表单里明说。
///
/// 视频里的 Emby / Jellyfin / Kazumi / 网络挂载（WebDAV·SFTP·FTP）/
/// 直播频道 / HTML 网页 / 本地文件·文件夹·ZIP 导入，CatFlix 均无
/// 对应引擎或文件选择插件，添加列表里诚实省略（见 R46 回报）。
///
/// 返回本次真正添加成功的条目（取消/无新增返回 null），调用方据此
/// 刷新列表、弹成功提示并对新条目测速。
Future<List<SubscriptionEntry>?> showAddSourceSheet(
  BuildContext context, {
  required SubscriptionManager manager,
  required bool pasteMode,
}) {
  return showModalBottomSheet<List<SubscriptionEntry>>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _AddSourceSheet(manager: manager, pasteMode: pasteMode),
  );
}

/// R46：添加类 sheet 的统一外壳——深色毛玻璃（[GlassSurface]，
/// tint 0.42 保可读）、顶部抓手、标题行 + 32pt 圆形 ×。浅色下
/// GlassSurface 的深色罩会让黑字不可读，回落 cardColor 实心
/// （与 R46 资源页添加列表 sheet 的既有处理一致）。
/// 资源页的添加方式列表与本文件两个表单共用，形态不各写一份。
class AddSheetShell extends StatelessWidget {
  const AddSheetShell({super.key, required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final dark = context.isDark;
    final content = SafeArea(
      top: false,
      child: Padding(
        // 键盘弹出时把表单顶上去（isScrollControlled 的 sheet 不
        // 自动避让键盘）。
        padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom),
        // shrinkWrap：否则 viewport 撑满整屏，sheet 变全高。
        // （SingleChildScrollView 无 shrinkWrap 参数，用 ListView。）
        child: ListView(
          shrinkWrap: true,
          children: [
              const SizedBox(height: 8),
              Center(
                child: Container(
                  width: 36,
                  height: 5,
                  decoration: BoxDecoration(
                    color: dark
                        ? Colors.white.withValues(alpha: 0.35)
                        : Colors.black.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        style: const TextStyle(
                            fontSize: 20, fontWeight: FontWeight.bold),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    // 视觉圆 32pt（视频同尺寸），命中区放大到 44pt。
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => Navigator.pop(context),
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: Container(
                            width: 32,
                            height: 32,
                            decoration: BoxDecoration(
                              color: dark
                                  ? Colors.white.withValues(alpha: 0.12)
                                  : Colors.black.withValues(alpha: 0.06),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.close, size: 18),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              child,
          ],
        ),
      ),
    );
    const radius = BorderRadius.vertical(top: Radius.circular(24));
    if (!dark) {
      return Container(
        decoration: BoxDecoration(
          color: context.surface,
          borderRadius: radius,
        ),
        child: content,
      );
    }
    return GlassSurface(borderRadius: radius, tintOpacity: 0.42, child: content);
  }
}

class _AddSourceSheet extends StatefulWidget {
  const _AddSourceSheet({required this.manager, required this.pasteMode});

  final SubscriptionManager manager;
  final bool pasteMode;

  @override
  State<_AddSourceSheet> createState() => _AddSourceSheetState();
}

class _AddSourceSheetState extends State<_AddSourceSheet> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _address = TextEditingController();
  final TextEditingController _paste = TextEditingController();

  /// 地址模式状态：保存前检测中 / 检测未通过（警告 + 仍然添加）/
  /// 表单级错误文案（校验失败、重复地址）。
  bool _checking = false;
  String? _unreachableNote;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    _paste.dispose();
    super.dispose();
  }

  // R87：字段填充随主题（深色半透明 chip、浅色浅灰，
  // 与历史值一致，深色零回退）。
  Color get _fieldColor => context.isDark
      ? const Color(0xE62A2A33)
      : const Color(0xFFE8E8EE);

  // ---------- 地址规范化与校验 ----------

  /// 返回 (规范化地址, 错误文案)，二者恰有一个非空。
  /// 规范化：去首尾空白与包裹的引号/尖括号；无 scheme 且像域名
  /// 时补 https://。含空白 = 多个地址粘在一起，引导去粘贴模式。
  (String?, String?) _normalize(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return (null, '请输入源地址');
    if (text.startsWith('{') || text.startsWith('[')) {
      return (null, '这是配置/站点文本，请用「粘贴站点 / 配置文本」添加');
    }
    // 分享文案常在地址后带中文标点，剥掉尾随的 。，；,
    while (text.isNotEmpty && '。，；,'.contains(text[text.length - 1])) {
      text = text.substring(0, text.length - 1).trim();
    }
    if ((text.startsWith('"') && text.endsWith('"')) ||
        (text.startsWith('<') && text.endsWith('>'))) {
      text = text.substring(1, text.length - 1).trim();
    }
    if (RegExp(r'\s').hasMatch(text)) {
      return (null, '地址里有空格：多个地址请用「粘贴站点 / 配置文本」添加');
    }
    if (!text.contains('://')) {
      if (!text.contains('.')) return (null, '地址格式不对，应为 http(s):// 开头的完整地址');
      text = 'https://$text';
    }
    final uri = Uri.tryParse(text);
    // host 不强制含点：局域网主机名（http://nas:8096/…）是真实形态。
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return (null, '地址格式不对，应为 http(s):// 开头的完整地址');
    }
    return (text, null);
  }

  /// 查重归一键：尾随斜杠差异（…/config.json/ 与 …/config.json）
  /// 视为同一地址，避免同一源登记两遍。
  String _addressKey(String address) {
    var a = address.trim();
    while (a.length > 1 && a.endsWith('/')) {
      a = a.substring(0, a.length - 1);
    }
    return a;
  }

  String _kindText(SubscriptionKind kind) {
    switch (kind) {
      case SubscriptionKind.md5:
        return '已识别为 MD5 源';
      case SubscriptionKind.js:
        return '已识别为 JS 源';
      case SubscriptionKind.py:
        return '已识别为 PY 源';
      case SubscriptionKind.json:
        return '已识别为 TVBox 配置（JSON）';
      case SubscriptionKind.live:
        return '已识别为直播列表（m3u/txt）';
      case SubscriptionKind.html:
        return '已识别为 HTML 网页源';
      case SubscriptionKind.music:
        return '已识别为网页音乐';
      case SubscriptionKind.lx:
        return '已识别为洛雪音源';
    }
  }

  /// 保存前可达性检测：只等响应头（正文可达数 MB，不下载），
  /// 拿到任何 HTTP 响应即返回状态码；异常/超时返回 null。
  /// 检测目标与换源第一个请求一致（md5 测 .md5、js 测脚本等）。
  Future<int?> _probeStatus(String address) async {
    final d = SubscriptionDescriptor.classify(address);
    final url = d.md5Url ??
        d.jsUrl ??
        d.pyUrl ??
        d.liveUrl ??
        d.htmlUrl ??
        d.jsonUrl ??
        address;
    final client = http.Client();
    try {
      final resp = await client
          .send(http.Request('GET', Uri.parse(url)))
          .timeout(const Duration(seconds: 12));
      return resp.statusCode;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  Future<void> _submitAddress() async {
    if (_checking) return;
    final (url, err) = _normalize(_address.text);
    if (url == null) {
      setState(() => _error = err);
      return;
    }
    SubscriptionEntry? existing;
    for (final e in widget.manager.entries) {
      if (_addressKey(e.address) == _addressKey(url)) existing = e;
    }
    if (existing != null) {
      setState(() => _error = '该地址已存在（「${existing!.name}」），不用重复添加');
      return;
    }
    // 已警告过一次且地址未改：这次点按即「仍然添加」，跳过检测。
    if (_unreachableNote == null) {
      setState(() {
        _checking = true;
        _error = null;
      });
      final status = await _probeStatus(url);
      if (!mounted) return;
      setState(() => _checking = false);
      if (status == null || status >= 400) {
        setState(() => _unreachableNote = status == null
            ? '地址暂时无法访问（网络或源站问题）。可仍然添加，之后点卡片换源时会再次拉取。'
            : '地址返回 HTTP $status，可能已失效。可仍然添加，之后点卡片换源时会再次拉取。');
        return;
      }
    }
    final ok = widget.manager.addEntry(
      name: _name.text.trim().isEmpty ? null : _name.text.trim(),
      address: url,
      // R57：.html/.htm 地址经 TVBox 行添加也写显式 kind，
      // 与 HTML 添加入口同口径。
      kind: SubscriptionDescriptor.classify(url).kind ==
              SubscriptionKind.html
          ? SubscriptionKind.html
          : null,
    );
    if (!mounted) return;
    if (!ok) {
      setState(() => _error = '该地址已存在，不用重复添加');
      return;
    }
    final added =
        widget.manager.entries.where((e) => e.address == url).toList();
    Navigator.of(context).pop(added);
  }

  // ---------- 粘贴模式解析 ----------

  /// 解析粘贴文本，返回 (可添加的 (名称, 地址) 列表, 跳过条数,
  /// 错误文案)。支持（与视频 0:52 的粘贴口径对齐）：
  /// - 站点对象 {"key":…,"name":…,"type":3,"api":"http://…/xx.js"}，
  ///   一个或几个逗号分隔；api 为 .js/.md5/.py 直链才可部署；
  /// - 整份 TVBox 配置 {"spider":…,"sites":[…],"parses":[…]}：
  ///   优先提取 spider（与换源 _swapToJsonConfig 同口径），无可用
  ///   spider 时提取 sites 里可部署的 api；parses 不承载；
  /// - 订阅列表 JSON [{"name":…,"url":…}]、一行一个地址
  ///   （可写「名称|地址」），既有能力不回退。
  /// csp_/jar/php 站点与相对地址无引擎/无参照，计入跳过。
  (List<(String?, String)>, int, String?) _parsePaste(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return (const [], 0, null);
    final items = <(String?, String)>[];
    var unsupported = 0;

    // 站点 api 是否可部署：http(s) 且后缀 .js/.md5/.py/.m3u/.txt
    // （classify 的 json 分支 = 配置地址/接口地址，站点 api 落
    // 进去说明不是脚本/直播列表直链，如 csp_xxx、…/api.php）。
    // R57：.html 站点 api 不是可部署蜘蛛，同样排除（HTML 源
    // 走专用添加入口，不从粘贴文本里误登记）。
    bool deployable(String api) {
      if (!api.startsWith('http://') && !api.startsWith('https://')) {
        return false;
      }
      final kind = SubscriptionDescriptor.classify(api).kind;
      return kind != SubscriptionKind.json && kind != SubscriptionKind.html;
    }

    void collectSite(Map<dynamic, dynamic> site) {
      final api = (site['api'] ?? '').toString().trim();
      final name = site['name']?.toString().trim();
      if (deployable(api)) {
        items.add((name == null || name.isEmpty ? null : name, api));
      } else {
        unsupported++;
      }
    }

    if (text.startsWith('[') || text.startsWith('{')) {
      Object? decoded;
      try {
        decoded = jsonDecode(text);
      } catch (_) {
        // 视频口径：几个站点对象用逗号隔开（本身不是合法 JSON），
        // 包一层数组再试。
        try {
          decoded = jsonDecode('[$text]');
        } catch (_) {
          return (const [], 0, 'JSON 解析失败：检查括号与引号是否完整');
        }
      }
      final list = decoded is List ? decoded : [decoded];
      for (final item in list) {
        if (item is! Map) continue;
        if (item.containsKey('sites') ||
            item.containsKey('spider') ||
            item.containsKey('lives')) {
          // 整份配置：spider 形如 <url> 或 <url>;md5;<hex>，取首段；
          // 相对 spider 无原配置地址可参照，不可部署。
          final spider =
              (item['spider'] ?? '').toString().split(';').first.trim();
          if (deployable(spider)) {
            items.add((null, spider));
            continue;
          }
          final sites = item['sites'];
          if (sites is List) {
            for (final site in sites) {
              if (site is Map) collectSite(site);
            }
          }
          // R54：整份配置的 lives[] 一并登记为直播源条目
          // （url 为 m3u/txt 列表才可部署，csp_ 计入跳过）。
          final lives = item['lives'];
          if (lives is List) {
            for (final live in lives) {
              if (live is! Map) continue;
              final url = (live['url'] ?? live['api'] ?? '')
                  .toString()
                  .trim();
              final name = live['name']?.toString().trim();
              if (deployable(url)) {
                items.add(
                    (name == null || name.isEmpty ? null : name, url));
              } else {
                unsupported++;
              }
            }
          }
          continue;
        }
        if (item.containsKey('api')) {
          collectSite(item);
          continue;
        }
        final url =
            (item['url'] ?? item['address'] ?? item['link'])?.toString().trim();
        if (url == null || url.isEmpty) continue;
        final name = item['name']?.toString().trim();
        items.add((name == null || name.isEmpty ? null : name, url));
      }
      if (items.isEmpty) {
        return (
          const [],
          unsupported,
          unsupported > 0
              ? '没有可部署的站点：csp_/jar/php 站点 CatFlix 不支持，请粘贴 .js/.py 站点或整份配置地址'
              : '没解析到地址：应为站点对象、整份配置或 [{"name":"…","url":"…"}] 形式'
        );
      }
    } else {
      for (final line in text.split('\n')) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        final sep = trimmed.indexOf('|');
        if (sep > 0) {
          items.add((
            trimmed.substring(0, sep).trim(),
            trimmed.substring(sep + 1).trim()
          ));
        } else {
          items.add((null, trimmed));
        }
      }
    }
    // 逐条规范化 + 去重（与已有条目及本次粘贴内部）。
    final seen =
        widget.manager.entries.map((e) => _addressKey(e.address)).toSet();
    final valid = <(String?, String)>[];
    var skipped = unsupported;
    for (final (name, rawUrl) in items) {
      final (url, _) = _normalize(rawUrl);
      if (url == null || seen.contains(_addressKey(url))) {
        skipped++;
        continue;
      }
      seen.add(_addressKey(url));
      valid.add((name, url));
    }
    if (valid.isEmpty) {
      return (const [], skipped, '没有可添加的新地址（格式不对或都已存在）');
    }
    return (valid, skipped, null);
  }

  void _submitPaste() {
    final (valid, _, err) = _parsePaste(_paste.text);
    if (err != null || valid.isEmpty) {
      setState(() => _error = err ?? '没有可添加的地址');
      return;
    }
    final added = <SubscriptionEntry>[];
    for (final (name, url) in valid) {
      if (widget.manager.addEntry(name: name, address: url)) {
        added.addAll(widget.manager.entries.where((e) => e.address == url));
      }
    }
    if (!mounted) return;
    Navigator.of(context).pop(added);
  }

  Future<void> _pasteFromClipboard(TextEditingController target) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      showAppToast(context, '剪贴板是空的', isError: true);
      return;
    }
    setState(() {
      target.text = text;
      _error = null;
      _unreachableNote = null;
    });
  }

  // ---------- 呈现 ----------

  InputDecoration _fieldDecoration({
    required IconData icon,
    required String hint,
    Widget? suffix,
  }) {
    return InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(color: context.text3, fontSize: 15),
      prefixIcon: Icon(icon, size: 20, color: context.text3),
      suffixIcon: suffix,
      filled: true,
      fillColor: _fieldColor,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide.none,
      ),
      // R140：聚焦边柔和毛玻璃边，不再粉红一圈。
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(
            color: context.isDark
                ? Colors.white.withValues(alpha: 0.55)
                : Colors.black.withValues(alpha: 0.35),
            width: 1),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    );
  }

  Widget _primaryButton({
    required String label,
    required VoidCallback? onPressed,
    bool busy = false,
  }) {
    return SizedBox(
      height: 52,
      child: FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor: AppTheme.pink,
          disabledBackgroundColor: AppTheme.pink.withValues(alpha: 0.35),
          foregroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        child: busy
            ? Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.white),
                  ),
                  const SizedBox(width: 10),
                  Text(label),
                ],
              )
            : Text(label),
      ),
    );
  }

  Widget _note(String text, {Color? color}) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12, color: color ?? context.text2, height: 1.4),
      ),
    );
  }

  List<Widget> _addressForm() {
    final (url, _) = _normalize(_address.text);
    final derivedName =
        url == null ? null : SubscriptionEntry.deriveName(url);
    return [
      SizedBox(
        height: 52,
        child: TextField(
          controller: _name,
          textInputAction: TextInputAction.next,
          decoration: _fieldDecoration(
            icon: Icons.sell_outlined,
            hint: derivedName == null
                ? '名称（可不填）'
                : '名称（可不填，自动命名为「$derivedName」）',
          ),
        ),
      ),
      const SizedBox(height: 12),
      SizedBox(
        height: 52,
        child: TextField(
          controller: _address,
          keyboardType: TextInputType.url,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.done,
          onChanged: (_) => setState(() {
            _error = null;
            _unreachableNote = null;
          }),
          onSubmitted: (_) => unawaited(_submitAddress()),
          decoration: _fieldDecoration(
            icon: Icons.link,
            hint: '配置地址（.md5 / .js / .py / JSON / 直播 .m3u .txt）',
            suffix: IconButton(
              icon: Icon(Icons.content_paste, size: 20, color: context.text2),
              tooltip: '从剪贴板粘贴',
              onPressed: () => unawaited(_pasteFromClipboard(_address)),
            ),
          ),
        ),
      ),
      if (url != null)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Row(
            children: [
              const Icon(Icons.check_circle_outline,
                  size: 16, color: Colors.green),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${_kindText(SubscriptionDescriptor.classify(url).kind)} · ${Uri.parse(url).host}',
                  style: TextStyle(fontSize: 12, color: context.text2),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      if (_error != null) _note(_error!, color: const Color(0xFFFF6B6B)),
      if (_unreachableNote != null)
        _note(_unreachableNote!, color: Colors.orange),
      const SizedBox(height: 16),
      _primaryButton(
        label: _checking
            ? '正在检测地址…'
            : (_unreachableNote != null ? '仍然添加' : '添加'),
        busy: _checking,
        onPressed: _checking ? null : () => unawaited(_submitAddress()),
      ),
      _note('保存前会检测一次地址是否可达。添加后回到资源列表，点卡片即可换源拉取站点。'),
    ];
  }

  List<Widget> _pasteForm() {
    final (valid, skipped, parseError) = _parsePaste(_paste.text);
    final hasText = _paste.text.trim().isNotEmpty;
    return [
      SizedBox(
        height: 168,
        child: TextField(
          controller: _paste,
          maxLines: null,
          expands: true,
          textAlignVertical: TextAlignVertical.top,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (_) => setState(() => _error = null),
          decoration: _fieldDecoration(
            icon: Icons.description_outlined,
            hint: '{"key":"…","name":"…","type":3,"api":"http://…/xx.js"}\n或整份配置 / 订阅列表 / 一行一个地址',
            suffix: IconButton(
              icon: Icon(Icons.content_paste, size: 20, color: context.text2),
              tooltip: '从剪贴板粘贴',
              onPressed: () => unawaited(_pasteFromClipboard(_paste)),
            ),
          ),
        ),
      ),
      if (hasText && parseError == null)
        _note('解析到 ${valid.length} 条可添加'
            '${skipped > 0 ? '，$skipped 条重复/不支持将跳过' : ''}'),
      if (hasText && parseError != null)
        _note(parseError, color: const Color(0xFFFF6B6B)),
      if (_error != null) _note(_error!, color: const Color(0xFFFF6B6B)),
      const SizedBox(height: 16),
      _primaryButton(
        label: valid.isEmpty ? '添加' : '添加（${valid.length} 条）',
        onPressed: valid.isEmpty ? null : _submitPaste,
      ),
      _note('可粘贴一个或几个站点（逗号隔开）、整份配置，也支持订阅列表或一行一个地址。提取其中的 .js/.py 源逐条添加；csp_/jar 站点与 parses 解析接口不支持。'),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return AddSheetShell(
      title: widget.pasteMode ? '粘贴站点 / 配置文本' : '添加 TVBox 影视源',
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: widget.pasteMode ? _pasteForm() : _addressForm(),
        ),
      ),
    );
  }
}
