import '../core/models/site.dart';

/// R59：播放 URL 统一校验 + push:// 网盘分享链接解析。
///
/// 背景（R58 真机日志）：玩偶 HTML 源 fm.play 传
/// `push://https://<网盘分享链接>`，旧版只认 http/https/rtmp/
/// rtsp，直接拒绝。push:// 是 TVBox/FongMi 生态的「推送」约定：
/// 内层是网盘分享链接，须交给能解析该网盘的蜘蛛站点
/// detail(分享链接) → 线路/文件列表 → play(flag, token) 拿直链。
/// CatFlix 没有独立网盘解析引擎（无夸克/UC/阿里等官方 API
/// 客户端、无网盘 cookie 设置项；网盘登录在猫源自带配置页内
/// 完成，见 settings_tab_page 注释），所以解析只能走当前/
/// 上一猫源的站点接口，见 push_play_sheet.dart。
///
/// 本文件只做纯解析/分类，不发请求、不记日志；日志由调用方
/// 按 stage 打（只记网盘类型 + host，绝不记完整分享链接）。

/// 一次播放 URL 校验的结果。
class PlayUrlCheck {
  const PlayUrlCheck({
    required this.ok,
    required this.scheme,
    required this.host,
    this.isPush = false,
    this.pushInner = '',
    this.reason = '',
  });

  /// 可直接进播放器（http/https/rtmp/rtsp/file/本地绝对路径）。
  final bool ok;

  /// 小写 scheme；无 scheme 时为空串。
  final String scheme;

  /// host（日志用）；解析不出为空串。push 时为内层链接 host。
  final String host;

  /// 是 push:// 推送链接（须先走网盘解析，不能进播放器）。
  final bool isPush;

  /// push 内层链接（分享链接或直链）；非 push 为空串。
  final String pushInner;

  /// 不可播时的可读原因（直接展示给用户）。
  final String reason;
}

/// 可直接播放的 scheme 白名单。
const Set<String> kPlayableSchemes = <String>{
  'http',
  'https',
  'rtmp',
  'rtsp',
  'file',
};

/// 解析 push:// 内层链接。非 push 返回 null。
///
/// 形态兼容：`push://https://…`（主流）、`push:https://…`、
/// 内层整体 URL 编码（`push://https%3A%2F%2F…`）、内层为
/// magnet:/ed2k: 等非 http 链接（原样返回，分类阶段判不支持）。
String? parsePushInner(String url) {
  final trimmed = url.trim();
  final lower = trimmed.toLowerCase();
  String? inner;
  if (lower.startsWith('push://')) {
    inner = trimmed.substring('push://'.length).trim();
  } else if (lower.startsWith('push:')) {
    inner = trimmed.substring('push:'.length).trim();
    // push:///https://… 多斜杠形态收敛。
    final stripped = inner.replaceFirst(RegExp(r'^/+'), '');
    final strippedLower = stripped.toLowerCase();
    if (strippedLower.startsWith('http://') ||
        strippedLower.startsWith('https://') ||
        strippedLower.startsWith('magnet:')) {
      inner = stripped;
    }
  }
  if (inner == null || inner.isEmpty) return inner;
  // 内层整体编码时解一次（只在解完像链接时才采用）。
  if (!inner.contains('://') && inner.contains('%')) {
    try {
      final decoded = Uri.decodeComponent(inner);
      if (decoded.contains('://') || decoded.toLowerCase().startsWith('magnet:')) {
        return decoded.trim();
      }
    } catch (_) {}
  }
  return inner;
}

bool isPushUrl(String url) => parsePushInner(url) != null;

/// 媒体直链判据（与 HTML 嗅探 _mediaSuffixes / push 内层直链
/// 判据一致）：路径或 query 带媒体后缀即当直链。签名直链常把
/// 真实后缀埋在 query（如 ?file=x.m3u8&sign=…），故 query 也查。
bool _looksLikeDirectMedia(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  const suffixes = <String>[
    '.m3u8',
    '.mp4',
    '.mkv',
    '.mov',
    '.flv',
    '.ts',
    '.avi',
    '.webm',
    '.mp3',
    '.m4a',
    '.aac',
  ];
  final path = uri.path.toLowerCase();
  if (suffixes.any(path.endsWith)) return true;
  final query = uri.query.toLowerCase();
  return suffixes.any(query.contains);
}

/// 校验一条即将进播放器的 URL。push 单独标记（调用方转网盘
/// 解析）；其余非法 scheme / 缺 host 立即给可读原因，调用方
/// 应停恢复阶梯、不喂内核（R58 proxy bad_target 刷屏的一类
/// 入口即非法目标被反复打开）。
///
/// R64：裸网盘分享链接也当 push（见下方分支）：vvee 盘搜实证
/// fm.play 传裸 pan.quark.cn 链接、无 push:// 包裹，旧版判
/// ok 直接喂播放器，代理只拉回分享页 HTML，mpv 报 Failed to
/// recognize file format。分享页不是直链，须走猫源解析。
PlayUrlCheck checkPlayUrl(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) {
    return const PlayUrlCheck(
        ok: false, scheme: '', host: '', reason: '播放地址为空');
  }
  final inner = parsePushInner(trimmed);
  if (inner != null) {
    final innerUri = Uri.tryParse(inner);
    return PlayUrlCheck(
      ok: false,
      scheme: 'push',
      host: innerUri?.host ?? '',
      isPush: true,
      pushInner: inner,
      reason: '这是网盘分享链接（push://），需先解析出文件直链才能播放',
    );
  }
  // 本地绝对路径（下载/本地文件入口）。
  if (trimmed.startsWith('/')) {
    return const PlayUrlCheck(ok: true, scheme: 'file', host: '');
  }
  final uri = Uri.tryParse(trimmed);
  final scheme = uri?.scheme.toLowerCase() ?? '';
  final host = uri?.host ?? '';
  if (scheme.isEmpty) {
    return PlayUrlCheck(
        ok: false, scheme: scheme, host: host, reason: '播放地址缺少协议头，无法播放');
  }
  if (!kPlayableSchemes.contains(scheme)) {
    final label = switch (scheme) {
      'magnet' => '磁力链接',
      'ed2k' => '电驴链接',
      'thunder' => '迅雷链接',
      'ftp' => 'FTP 链接',
      _ => '$scheme:// 链接',
    };
    return PlayUrlCheck(
      ok: false,
      scheme: scheme,
      host: host,
      reason: '暂不支持直接播放$label',
    );
  }
  if (scheme == 'file') {
    if ((uri?.path ?? '').isEmpty) {
      return PlayUrlCheck(
          ok: false, scheme: scheme, host: host, reason: '本地文件路径为空');
    }
    return PlayUrlCheck(ok: true, scheme: scheme, host: host);
  }
  if (host.isEmpty) {
    return PlayUrlCheck(
        ok: false, scheme: scheme, host: host, reason: '播放地址缺少主机名，无法播放');
  }
  // R64：裸网盘分享链接（无 push:// 包裹，如 pan.quark.cn /
  // drive.uc.cn / pan.baidu.com 的分享页）不是直链，当 push
  // 交给 PushPlaySheet 走猫源解析；真正的媒体直链（路径或
  // query 带媒体后缀，如该 host 下的 .mp4/.m3u8）仍放行。
  final pan = classifyPan(trimmed);
  if (pan.type != 'unknown' && !_looksLikeDirectMedia(trimmed)) {
    return PlayUrlCheck(
      ok: false,
      scheme: scheme,
      host: host,
      isPush: true,
      pushInner: trimmed,
      reason: '这是${pan.label}分享链接，需先解析出文件直链才能播放',
    );
  }
  return PlayUrlCheck(ok: true, scheme: scheme, host: host);
}

/// 网盘类型识别结果。
class PanKind {
  const PanKind(this.type, this.label, this.siteKeywords);

  /// 机器可读类型（日志用）：quark/uc/ali/baidu/115/189/123/
  /// 139/xunlei/weiyun/lanzou/pikpak/unknown。
  final String type;

  /// 展示名：夸克网盘 / UC 网盘 / …
  final String label;

  /// 在站点 key/name/api 里找候选解析站的关键词（小写）。
  final List<String> siteKeywords;
}

const PanKind _unknownPan = PanKind('unknown', '网盘', <String>[]);

/// 按分享链接 host 识别网盘类型。识别不了回 unknown（仍可
/// 尝试推送/「盘」类站点，失败则诚实提示）。
PanKind classifyPan(String shareUrl) {
  final host = (Uri.tryParse(shareUrl.trim())?.host ?? '').toLowerCase();
  bool has(String s) => host == s || host.endsWith('.$s');
  if (has('pan.quark.cn') || host.contains('quark')) {
    return const PanKind('quark', '夸克网盘', <String>['夸克', 'quark']);
  }
  if (has('drive.uc.cn') || host == 'uc.cn' || host.endsWith('.uc.cn')) {
    return const PanKind('uc', 'UC 网盘', <String>['uc网盘', 'uc 网盘', 'uc']);
  }
  if (host.contains('aliyundrive') || host.contains('alipan')) {
    return const PanKind(
        'ali', '阿里云盘', <String>['阿里', 'aliyun', 'alipan', 'ali']);
  }
  if (has('pan.baidu.com') || host.contains('baidu')) {
    return const PanKind('baidu', '百度网盘', <String>['百度', 'baidu']);
  }
  if (host.contains('115.com') || host.contains('115cdn')) {
    return const PanKind('115', '115 网盘', <String>['115']);
  }
  if (has('cloud.189.cn') || host.contains('189.cn')) {
    return const PanKind('189', '天翼云盘', <String>['天翼', '189']);
  }
  if (host.contains('123pan') || host.contains('123684') ||
      host.contains('123865') || host.contains('123912')) {
    return const PanKind('123', '123 云盘', <String>['123']);
  }
  if (host.contains('139.com') || host.contains('caiyun') ||
      host.contains('yun.139')) {
    return const PanKind('139', '移动云盘', <String>['移动云', '139', '彩云']);
  }
  if (host.contains('xunlei') || host.contains('pan.xl')) {
    return const PanKind('xunlei', '迅雷云盘', <String>['迅雷', 'thunder', 'xunlei']);
  }
  if (host.contains('weiyun')) {
    return const PanKind('weiyun', '腾讯微云', <String>['微云', 'weiyun']);
  }
  if (host.contains('lanzou') || host.contains('lanzn')) {
    return const PanKind('lanzou', '蓝奏云', <String>['蓝奏', 'lanzou']);
  }
  if (host.contains('pikpak')) {
    return const PanKind('pikpak', 'PikPak', <String>['pikpak']);
  }
  return _unknownPan;
}

/// 从站点清单里挑能解析该网盘的候选站，按相关度排序。
///
/// 评分：推送站（key/name 含 push/推送）最高——TVBox 生态
/// push:// 本就由推送蜘蛛承接；其次站名/key/api 命中该网盘
/// 关键词；再次「盘」分类角标站与站名含网盘/原画/极速的站。
/// score=0 的站不试（拿分享链接去敲无关蜘蛛只会超时/误报）。
/// searchable=0 不排除：推送站常不可搜索。
List<Site> rankPanSites(List<Site> sites, PanKind pan, {int cap = 4}) {
  final scored = <({Site site, int score, int order})>[];
  for (var i = 0; i < sites.length; i++) {
    final site = sites[i];
    final key = site.key.toLowerCase();
    final name = site.name.toLowerCase();
    final api = site.api.toLowerCase();
    var score = 0;
    if (key.contains('push') || name.contains('push') ||
        site.name.contains('推送')) {
      score += 100;
    }
    for (final kw in pan.siteKeywords) {
      if (name.contains(kw) || key.contains(kw) || api.contains(kw)) {
        score += 80;
        break;
      }
    }
    if (site.categoryPrefix == '盘') score += 40;
    if (site.name.contains('网盘') ||
        site.name.contains('原画') ||
        site.name.contains('极速')) {
      score += 20;
    }
    if (score > 0) scored.add((site: site, score: score, order: i));
  }
  scored.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    return byScore != 0 ? byScore : a.order.compareTo(b.order);
  });
  return scored.take(cap).map((e) => e.site).toList();
}
