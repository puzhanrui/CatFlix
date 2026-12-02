/// Dart 内部统一结果包装（架构 §9）：宿主控制端点 {ok/port/error}、
/// 源业务端点 TVBox JSON，进入 Dart 后统一为 Result<T>。
class Result<T> {
  final bool ok;
  final T? data;
  final String? error;

  const Result._({required this.ok, this.data, this.error});

  const Result.ok(T value) : this._(ok: true, data: value);
  const Result.fail(String message) : this._(ok: false, error: message);

  bool get isFail => !ok;

  /// 取值：失败时返回 [fallback]。
  T valueOr(T fallback) => ok && data != null ? data as T : fallback;

  /// 映射成功值，保持失败态。
  Result<R> map<R>(R Function(T value) transform) {
    return ok && data != null
        ? Result<R>.ok(transform(data as T))
        : Result<R>.fail(error ?? 'unknown error');
  }

  @override
  String toString() => ok ? 'Result.ok($data)' : 'Result.fail($error)';
}
