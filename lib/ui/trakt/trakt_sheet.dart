import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/app_toast.dart';
import '../../services/trakt/trakt_models.dart';
import '../../services/trakt/trakt_service.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';

/// R36：Trakt 设备码登录弹层（设置 → Trakt 账号 → 登录 Trakt）。
///
/// 设备码流程：先向 Trakt 要一个 device_code + user_code，把
/// user_code 大字展示给用户，用户在浏览器里打开 trakt.tv/activate
/// 输入该码完成授权；本弹层同时轮询换 token。
///
/// 安全边界：屏幕上唯一可出现的 Trakt 值是 user_code（本来就是
/// 给用户看的）；device_code / access_token / refresh_token
/// 永不展示、永不记日志。url_launcher 不是本工程依赖，没有
/// 「打开浏览器」按钮，用户自行在浏览器打开 trakt.tv/activate。
///
/// 弹层关闭即停：倒计时 Timer 在 dispose 里取消；pollForToken 的
/// shouldStop 闭包读 [_alive] 与当前态，dispose / 弹层弹出 /
/// 授权码过期后即为 true，轮询不会在弹层关闭后继续跑。
/// 倒计时与轮询是两条独立路径：轮询是单独的 Future，绝不放在
/// 倒计时的 Timer 回调里。
Future<bool> showTraktSheet(BuildContext context) async {
  final result = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    // R46：原 darkSurface 实心 sheet 改毛玻璃；浅色保持 lightSurface
    // 实心（GlassSurface 是深色罩，浅色黑字会不可读）。
    backgroundColor: Colors.transparent,
    builder: (ctx) => Padding(
      padding:
          EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
      child: ctx.isDark
          ? const GlassSurface(
              borderRadius:
                  BorderRadius.vertical(top: Radius.circular(20)),
              tintOpacity: 0.42,
              child: _TraktSheet(),
            )
          : Container(
              decoration: BoxDecoration(
                color: ctx.surface,
                borderRadius:
                    BorderRadius.vertical(top: Radius.circular(20)),
              ),
              child: const _TraktSheet(),
            ),
    ),
  );
  return result ?? false;
}

enum _SheetState { requesting, waiting, success, failed }

class _TraktSheet extends StatefulWidget {
  const _TraktSheet();

  @override
  State<_TraktSheet> createState() => _TraktSheetState();
}

class _TraktSheetState extends State<_TraktSheet> {
  _SheetState _state = _SheetState.requesting;
  TraktDeviceCode? _code;
  String? _error;
  int _remaining = 0;
  Timer? _countdownTimer;

  /// 弹层是否还活着：dispose 置 false；pollForToken 的 shouldStop
  /// 与倒计时回调都读它，弹层关闭后轮询与计时立即停。
  bool _alive = true;

  @override
  void initState() {
    super.initState();
    _requestCode();
  }

  @override
  void dispose() {
    _alive = false;
    _countdownTimer?.cancel();
    super.dispose();
  }

  Future<void> _requestCode() async {
    if (!mounted) return;
    setState(() {
      _state = _SheetState.requesting;
      _error = null;
      _code = null;
    });
    try {
      final code = await TraktService.instance.requestDeviceCode();
      if (!mounted || !_alive) return;
      setState(() {
        _code = code;
        _remaining = code.expiresInSeconds;
        _state = _SheetState.waiting;
      });
      _startCountdown();
      _startPoll(code);
    } on TraktException catch (e) {
      if (!mounted || !_alive) return;
      setState(() {
        _error = e.message;
        _state = _SheetState.failed;
      });
    } catch (_) {
      if (!mounted || !_alive) return;
      setState(() {
        _error = TraktService.instance.lastError ?? '获取授权码失败，请检查网络后重试';
        _state = _SheetState.failed;
      });
    }
  }

  void _startCountdown() {
    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_alive) return;
      if (_remaining <= 1) {
        _countdownTimer?.cancel();
        setState(() {
          _remaining = 0;
          _error = '授权码已过期，请重新获取';
          _state = _SheetState.failed;
        });
        return;
      }
      setState(() => _remaining--);
    });
  }

  /// 与倒计时分开的独立轮询 Future。shouldStop 在弹层关闭
  /// （_alive=false）或离开 waiting 态（成功/失败/过期）后为 true。
  Future<void> _startPoll(TraktDeviceCode code) async {
    bool ok;
    try {
      ok = await TraktService.instance.pollForToken(
        code,
        shouldStop: () => !_alive || _state != _SheetState.waiting,
      );
    } on TraktException catch (e) {
      if (!mounted || !_alive || _state != _SheetState.waiting) return;
      setState(() {
        _error = e.message;
        _state = _SheetState.failed;
      });
      return;
    } catch (_) {
      if (!mounted || !_alive || _state != _SheetState.waiting) return;
      setState(() {
        _error = TraktService.instance.lastError ?? '授权失败';
        _state = _SheetState.failed;
      });
      return;
    }
    if (!mounted || !_alive || _state != _SheetState.waiting) return;
    if (ok) {
      setState(() => _state = _SheetState.success);
    } else {
      setState(() {
        _error = TraktService.instance.lastError ?? '授权失败';
        _state = _SheetState.failed;
      });
    }
  }

  Future<void> _copyCode() async {
    final code = _code;
    if (code == null) return;
    await Clipboard.setData(ClipboardData(text: code.userCode));
    if (!mounted) return;
    showAppToast(context, '已复制');
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: context.isDark
                      ? Colors.grey.shade600
                      : Colors.black.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            ..._buildStateBody(),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildStateBody() {
    switch (_state) {
      case _SheetState.requesting:
        return const [
          Center(
            child:
                CircularProgressIndicator(color: AppTheme.pink),
          ),
          SizedBox(height: 16),
          Center(
            child: Text('正在获取授权码…',
                style: TextStyle(fontSize: 15)),
          ),
        ];
      case _SheetState.waiting:
        final code = _code;
        if (code == null) {
          return const [
            Center(
              child: Text('授权码获取失败',
                  style: TextStyle(fontSize: 15)),
            ),
          ];
        }
        return [
          const Text(
            '在浏览器输入以下代码完成授权',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 16),
          Center(
            child: SelectableText(
              code.userCode,
              style: const TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.bold,
                letterSpacing: 4,
              ),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: _copyCode,
            style: OutlinedButton.styleFrom(
              foregroundColor: AppTheme.pink,
              side: const BorderSide(color: AppTheme.pink),
            ),
            child: const Text('复制代码'),
          ),
          const SizedBox(height: 16),
          Text(
            '在浏览器打开 trakt.tv/activate ，输入上方代码完成授权',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: context.text2),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: AppTheme.pink),
              ),
              const SizedBox(width: 10),
              Text(
                '正在等待授权…（剩余 $_remaining 秒）',
                style: TextStyle(fontSize: 14, color: context.text2),
              ),
            ],
          ),
        ];
      case _SheetState.success:
        final username = TraktService.instance.username;
        return [
          const Icon(Icons.check_circle, color: Colors.green, size: 56),
          const SizedBox(height: 12),
          const Text(
            '✓ 已连接',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          if (username != null && username.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '已登录：$username',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: context.text2),
            ),
          ],
          const SizedBox(height: 20),
          _pinkButton('关闭', () => Navigator.of(context).pop(true)),
        ];
      case _SheetState.failed:
        return [
          const Icon(Icons.error_outline, color: Colors.red, size: 48),
          const SizedBox(height: 12),
          Text(
            _error ?? '授权失败',
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 15),
          ),
          const SizedBox(height: 20),
          _pinkButton('重新获取', _requestCode),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () => Navigator.of(context).pop(false),
            style: OutlinedButton.styleFrom(
              foregroundColor: AppTheme.pink,
              side: const BorderSide(color: AppTheme.pink),
            ),
            child: const Text('关闭'),
          ),
        ];
    }
  }

  Widget _pinkButton(String label, VoidCallback onPressed) {
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: ElevatedButton(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppTheme.pink,
          foregroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: Text(label,
            style:
                const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      ),
    );
  }
}
