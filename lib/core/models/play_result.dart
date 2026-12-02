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

  const PlayResult({
    required this.url,
    this.headers = const {},
    this.flag = '',
    this.line = 0,
  });

  /// 从 TVBox play JSON 解析：
  /// {"url":"...","header":{"Referer":"...","User-Agent":"..."},"flag":"...","parse":0}
  factory PlayResult.fromJson(Map<String, dynamic> json) {
    final raw = json['header'] ?? json['headers'] ?? {};
    final Map<String, String> headers = {};
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v != null) headers[k.toString()] = v.toString();
      });
    }
    return PlayResult(
      url: (json['url'] ?? '').toString(),
      headers: headers,
      flag: (json['flag'] ?? '').toString(),
      line: int.tryParse((json['line'] ?? '0').toString()) ?? 0,
    );
  }

  bool get isEmpty => url.isEmpty;
}
