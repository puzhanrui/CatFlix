import 'dart:convert';

/// 播放结果（来自 /spider/{key}/{type}/play，P03 header 透传的载体）。
class PlayResult {
  /// 播放地址，可能是 m3u8/mp4/直链。
  final String url;

  /// 完整请求头：Referer / Cookie / User-Agent / Origin 等，原样透传给代理与 MPV。
  final Map<String, String> headers;

  /// 线路标记（flag），用于多线路分组（P04）。
  final String flag;

  /// 线路序号/下标。
  final int line;

  /// TVBox `parse=1`：url 仍是待网页嗅探/二次解析的页面，而不是
  /// 可直接喂给 MPV/AVPlayer 的媒体地址。旧版丢弃此标记，页面 URL
  /// 进播放器后只会黑屏转圈；R42 保留并在打开播放器前明确拦截
  /// （若 url 本身已是 m3u8/mp4 等媒体直链则仍放行）。
  final bool needsWebParse;

  const PlayResult({
    required this.url,
    this.headers = const {},
    this.flag = '',
    this.line = 0,
    this.needsWebParse = false,
  });

  /// 从 TVBox play JSON 解析：
  /// {"url":"...","header":{"Referer":"...","User-Agent":"..."},"flag":"...","parse":0}
  ///
  /// R42 兼容真实蜘蛛的非标准形状，避免“明明返回了却播不出”：
  /// - `url` 为多清晰度数组 `[名称,url,名称,url]` 时取首个 URL；
  /// - `header/headers` 为 JSON 字符串或 `Key: Value` 多行文本时
  ///   仍解析出请求头（旧版整组丢弃，直链需 Referer/Cookie 时 403）。
  factory PlayResult.fromJson(Map<String, dynamic> json) {
    return PlayResult(
      url: _urlFrom(json['url']),
      headers: _headersFrom(json['header'] ?? json['headers']),
      flag: (json['flag'] ?? '').toString(),
      line: int.tryParse((json['line'] ?? '0').toString()) ?? 0,
      needsWebParse: _truthy(json['parse']),
    );
  }

  /// 统一解析 Node/PY play 响应。兼容：
  /// `{url,...}`、`{urls:[...]}`、`{list:[...]}`、顶层 List、
  /// list 内为 Map 或纯 URL 字符串。`url` 为空串时继续看 urls/list，
  /// 不再像旧版那样把空地址当成功结果返回。
  static List<PlayResult> listFromResponse(dynamic data) {
    final results = <PlayResult>[];

    void addValue(dynamic value) {
      if (value is Map) {
        final result = PlayResult.fromJson(value.cast<String, dynamic>());
        if (result.url.isNotEmpty) results.add(result);
      } else if (value is String && value.trim().isNotEmpty) {
        results.add(PlayResult(url: value.trim()));
      } else if (value is List) {
        for (final item in value) {
          addValue(item);
        }
      }
    }

    if (data is Map) {
      final map = data.cast<String, dynamic>();
      addValue(map);
      if (results.isEmpty) {
        addValue(map['urls']);
        addValue(map['list']);
      }
    } else {
      addValue(data);
    }
    return results;
  }

  static String _urlFrom(dynamic raw) {
    if (raw is List) {
      for (final item in raw) {
        final value = item?.toString().trim() ?? '';
        if (_looksLikeUrl(value)) return value;
      }
      return '';
    }
    return (raw ?? '').toString().trim();
  }

  static bool _looksLikeUrl(String value) {
    final lower = value.toLowerCase();
    return lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('rtmp://') ||
        lower.startsWith('rtsp://');
  }

  static Map<String, String> _headersFrom(dynamic raw) {
    final headers = <String, String>{};
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v != null) headers[k.toString()] = v.toString();
      });
      return headers;
    }
    if (raw is String && raw.trim().isNotEmpty) {
      final text = raw.trim();
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (v != null) headers[k.toString()] = v.toString();
          });
          return headers;
        }
      } catch (_) {
        // 不是 JSON 时按 HTTP 头文本逐行解析。
      }
      for (final line in text.split(RegExp(r'\r?\n'))) {
        final sep = line.indexOf(':');
        if (sep <= 0) continue;
        final key = line.substring(0, sep).trim();
        final value = line.substring(sep + 1).trim();
        if (key.isNotEmpty && value.isNotEmpty) headers[key] = value;
      }
    }
    return headers;
  }

  static bool _truthy(dynamic raw) {
    if (raw is bool) return raw;
    if (raw is num) return raw != 0;
    final text = (raw ?? '').toString().trim().toLowerCase();
    return text == '1' || text == 'true' || text == 'yes';
  }

  bool get isEmpty => url.isEmpty;

  /// parse=1 且 URL 不是可识别媒体直链时，需要网页嗅探，当前
  /// MPV/AVPlayer 内核不能直接播放。
  bool get isWebParseOnly {
    if (!needsWebParse) return false;
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    const mediaSuffixes = <String>[
      '.m3u8',
      '.mp4',
      '.mkv',
      '.mov',
      '.avi',
      '.flv',
      '.ts',
      '.mp3',
      '.aac',
    ];
    return !mediaSuffixes.any(path.endsWith);
  }
}
