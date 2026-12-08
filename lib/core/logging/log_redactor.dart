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
///
/// R40 F2：原实现每脱敏一处就 `return _redactKeyValue(replaced, key)`
/// 递归一层，递归深度 = 单条日志串里敏感键出现次数（播放审计候选点 b，
/// 与 app_logger.dart 的副本同款）。改为迭代：同一 while 内用 from
/// 游标继续向后扫描；替换后重算 lower（串长变了）；已是 *** 的直接
/// 跳过该处（旧版“已是 *** 时继续向后找”的注释意图，现由守卫 + 游标
/// 实现，不再靠递归）。
String _redactKeyValue(String input, String key) {
  var result = input;
  var lower = result.toLowerCase();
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
        if (result.substring(i, end) == '***') {
          // 已是 ***：继续向后找，不替换、不重扫。
          from = idx + key.length;
          continue;
        }
        result = result.substring(0, i) + '***' + result.substring(end);
        lower = result.toLowerCase();
        // 从该 key 之后继续扫（同一 key 会再次命中，但值已是 ***
        // 会被上方的守卫跳过；重叠的 key 也不会漏）。
        from = idx + key.length;
        continue;
      }
    }
    from = idx + key.length;
  }
  return result;
}
