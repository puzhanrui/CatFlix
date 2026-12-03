/// 日志脱敏纯函数。
///
/// 独立成文件供 AppLogger（本地日志）与 LogReporter（远程上报）共享，
/// 避免 `app_logger.dart` 与 `log_reporter.dart` 互相 import 形成循环依赖。
///
/// 脱敏范围：token / apikey / api_key / authorization / cookie / x-token
/// 的 `key=value` 或 `"key": "value"` 形式，以及 `Bearer xxx`。

/// 对单条日志文本脱敏；可重复调用（幂等），便于本地与上报链路各做一次。
String redactLog(String input) {
  var out = input;
  // Bearer xxx 先脱敏：若先跑 key=value，会把 "Bearer" 当成 value 截掉，
  // 反而把真正的 token 留在后面。
  final bearer = RegExp(r'Bearer\s+[A-Za-z0-9._-]+', caseSensitive: false);
  out = out.replaceAllMapped(bearer, (m) => 'Bearer ***');
  // 逐行扫描脱敏，避免正则字面量中引号/反斜杠的字符串转义歧义。
  const keys = <String>[
    'token',
    'apikey',
    'api_key',
    'authorization',
    'cookie',
    'x-token',
  ];
  for (final key in keys) {
    out = _redactKeyValue(out, key);
  }
  return out;
}

/// 将形如 key=value / "key": "value" 的 value 替换为 ***。
String _redactKeyValue(String input, String key) {
  final lower = input.toLowerCase();
  var result = input;
  var from = 0;
  while (true) {
    final idx = lower.indexOf(key, from);
    if (idx < 0) break;
    var i = idx + key.length;
    // 跳过可选引号与空白，找到分隔符 := 或 :
    while (i < result.length &&
        (result[i] == ' ' || result[i] == '"' || result[i] == "'")) {
      i++;
    }
    if (i < result.length && (result[i] == '=' || result[i] == ':')) {
      i++;
      while (i < result.length &&
          (result[i] == ' ' || result[i] == '"' || result[i] == "'")) {
        i++;
      }
      var end = i;
      while (end < result.length &&
          result[end] != ',' &&
          result[end] != ';' &&
          result[end] != '&' &&
          result[end] != ' ' &&
          result[end] != '"' &&
          result[end] != "'" &&
          result[end] != '}') {
        end++;
      }
      if (end > i) {
        final replaced = result.substring(0, i) + '***' + result.substring(end);
        if (replaced != result) {
          // 只有确实变短/变化才从头再扫；已是 *** 时继续向后找，避免死递归。
          return _redactKeyValue(replaced, key);
        }
      }
    }
    from = idx + key.length;
  }
  return result;
}
