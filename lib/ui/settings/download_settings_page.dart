import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../data/download_manager.dart';
import '../../widgets/theme.dart';

/// R43 对照修正：下载设置页（数据与存储 → 下载设置，
/// 下载管理右上角滑杆图标也可达）。
///
/// 对照参考视频：后台下载说明 + 速度 + 限速与重试 + 恢复默认。
/// CatFlix 的真实边界：只支持直链文件单连接下载，HLS/DASH 不支持，
/// 没有 iOS 后台下载会话；因此参考里的「线程数 / m3u8 分片」不画
/// 假滑杆，只保留真实生效的同时下载数、全局限速、失败自动重试。
class DownloadSettingsPage extends StatefulWidget {
  const DownloadSettingsPage({super.key});

  @override
  State<DownloadSettingsPage> createState() => _DownloadSettingsPageState();
}

class _DownloadSettingsPageState extends State<DownloadSettingsPage> {
  DownloadManager get _manager => DownloadManager.instance;

  static const List<int> _rateOptions = <int>[
    0,
    512 * 1024,
    1024 * 1024,
    2 * 1024 * 1024,
    5 * 1024 * 1024,
    10 * 1024 * 1024,
  ];

  @override
  void initState() {
    super.initState();
    _manager.addListener(_onChanged);
    unawaited(_manager.load());
  }

  @override
  void dispose() {
    _manager.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  int get _rateIndex {
    final current = _manager.rateLimitBytesPerSecond;
    var best = 0;
    for (var i = 0; i < _rateOptions.length; i++) {
      if ((_rateOptions[i] - current).abs() <
          (_rateOptions[best] - current).abs()) {
        best = i;
      }
    }
    return best;
  }

  String _rateLabel(int bytes) {
    if (bytes <= 0) return '不限速';
    final mb = bytes / 1024 / 1024;
    return '${mb.toStringAsFixed(mb < 1 ? 1 : 0)} MB/s';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.pageBg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            Row(
              children: [
                IconButton(
                  icon: Icon(Icons.chevron_left,
                      color: context.text1, size: 30),
                  onPressed: () => Navigator.of(context).pop(),
                ),
                Text('下载设置',
                    style: TextStyle(
                        color: context.text1,
                        fontSize: 24,
                        fontWeight: FontWeight.bold)),
              ],
            ),
            const SizedBox(height: 18),
            _sectionTitle('后台下载'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                '当前版本只在应用打开期间下载直链文件；退出或挂起应用后任务会暂停，'
                '回来点继续即可断点续传。HLS（m3u8）/ DASH 分片流暂不支持下载，'
                '因此没有后台下载会话、线程数与 m3u8 分片设置。',
                style: TextStyle(color: context.text2, fontSize: 14, height: 1.5),
              ),
            ),
            const SizedBox(height: 24),
            _sectionTitle('速度'),
            _card([
              _sliderRow(
                label: '同时下载',
                value: _manager.maxConcurrent.toDouble(),
                min: 1,
                max: 5,
                divisions: 4,
                valueLabel: '${_manager.maxConcurrent} 个',
                onChanged: (v) =>
                    unawaited(_manager.setMaxConcurrent(v.round())),
              ),
            ]),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 10, 4, 0),
              child: Text(
                '同时下载：最多几个任务并行下载，其余排队。直链文件为单连接下载；'
                '个别服务器限制同时连接数时，调小更稳。',
                style: TextStyle(color: context.text2, fontSize: 13, height: 1.5),
              ),
            ),
            const SizedBox(height: 24),
            _sectionTitle('限速与重试'),
            _card([
              _sliderRow(
                label: '限速',
                value: _rateIndex.toDouble(),
                min: 0,
                max: (_rateOptions.length - 1).toDouble(),
                divisions: _rateOptions.length - 1,
                valueLabel: _rateLabel(_rateOptions[_rateIndex]),
                onChanged: (v) => unawaited(_manager
                    .setRateLimitBytesPerSecond(_rateOptions[v.round()])),
              ),
              const Divider(height: 1, indent: 18, endIndent: 18),
              _sliderRow(
                label: '失败重试',
                value: _manager.retryCount.toDouble(),
                min: 0,
                max: 5,
                divisions: 5,
                valueLabel: '${_manager.retryCount} 次',
                onChanged: (v) =>
                    unawaited(_manager.setRetryCount(v.round())),
              ),
            ]),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 10, 4, 0),
              child: Text(
                '限速是所有下载加在一起的速度，看视频时不想被下载占满带宽可以设一个。'
                '失败重试只对网络超时、连接中断和服务器 5xx 等临时失败自动重试，'
                '改动对正在下载的任务立即生效。',
                style: TextStyle(color: context.text2, fontSize: 13, height: 1.5),
              ),
            ),
            const SizedBox(height: 28),
            SizedBox(
              height: 56,
              child: FilledButton(
                onPressed: () async {
                  await _manager.resetSettings();
                  if (!mounted) return;
                  showAppToast(context, '下载设置已恢复默认');
                },
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.pink,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18)),
                  textStyle: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.bold),
                ),
                child: const Text('恢复默认'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
      child: Text(text,
          style: TextStyle(color: context.text2, fontSize: 15)),
    );
  }

  Widget _card(List<Widget> rows) {
    return Container(
      decoration: BoxDecoration(
        color: context.surface,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(children: rows),
    );
  }

  Widget _sliderRow({
    required String label,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String valueLabel,
    required ValueChanged<double> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 10, 12, 10),
      child: Row(
        children: [
          SizedBox(
            width: 76,
            child: Text(label,
                style: TextStyle(color: context.text1, fontSize: 17)),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                activeTrackColor: AppTheme.pink,
                inactiveTrackColor:
                    context.isDark ? Colors.grey.shade800 : context.chip,
                thumbColor: context.text1,
                overlayColor: AppTheme.pink.withValues(alpha: 0.15),
                trackHeight: 3,
              ),
              child: Slider(
                value: value,
                min: min,
                max: max,
                divisions: divisions,
                onChanged: onChanged,
              ),
            ),
          ),
          SizedBox(
            width: 64,
            child: Text(valueLabel,
                textAlign: TextAlign.right,
                style: TextStyle(color: context.text2, fontSize: 15)),
          ),
        ],
      ),
    );
  }
}
